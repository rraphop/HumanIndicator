from __future__ import annotations

import re
import time
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Any, Mapping, Sequence

from .base import (
    CollectionBatch,
    CollectorError,
    CollectorRecord,
    decimal_value,
    first_value,
    int_value,
    json_rows,
    now_kst,
    parse_source_date,
)
from .krx_client import KRXDataClient


@dataclass(frozen=True)
class StockObservation:
    code: str
    name: str
    close: Decimal
    previous_close: Decimal
    closes_252: tuple[Decimal, ...]
    suspended: bool
    administrative: bool
    product_type: str
    listed_date: date | None

    @property
    def new_high(self) -> bool:
        return len(self.closes_252) == 252 and self.close == max(self.closes_252)

    @property
    def new_low(self) -> bool:
        return len(self.closes_252) == 252 and self.close == min(self.closes_252)


class KRXStockCollector:
    master_dataset = "dbms/MDC/STAT/standard/MDCSTAT01901"
    quote_dataset = "dbms/MDC/STAT/standard/MDCSTAT01501"
    history_dataset = "dbms/MDC/STAT/standard/MDCSTAT01701"
    designation_dataset = "dbms/MDC/STAT/standard/MDCSTAT02001"
    excluded_name_patterns = (
        re.compile(r"(?:우|우B|우C|[0-9]+우)$", re.IGNORECASE),
        re.compile(r"스팩|SPAC|리츠|REIT|선박투자|인프라(?:투융자)?", re.IGNORECASE),
    )

    def __init__(self, client: KRXDataClient | None = None, *, request_interval: float = 0.0) -> None:
        self.client = client or KRXDataClient()
        self.request_interval = max(0.0, request_interval)

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved_at = retrieved_at or now_kst()
        compact = target_date.strftime("%Y%m%d")
        master_rows, master_payload = self.client.fetch_rows(
            self.master_dataset, {"mktId": "STK", "share": "1", "basDd": compact}
        )
        quote_rows, quote_payload = self.client.fetch_rows(
            self.quote_dataset, {"mktId": "STK", "trdDd": compact, "share": "1", "money": "1"}
        )
        designation_rows, designation_payload = self.client.fetch_rows(
            self.designation_dataset, {"mktId": "STK", "trdDd": compact, "basDd": compact}
        )
        masters = self.parse_master(master_rows)
        designations = self.parse_designations(designation_rows)
        excluded_codes = {code for code, master in masters.items() if self.static_exclusion_reason(master)}
        excluded_codes.update(code for code, flags in designations.items() if flags["administrative"] or flags["suspended"])
        quotes = self.parse_quotes(quote_rows, target_date, excluded_codes=excluded_codes)

        observations: list[StockObservation] = []
        excluded: dict[str, int] = {}
        history_request_count = 0
        for code, master in masters.items():
            reason = self.static_exclusion_reason(master)
            if reason:
                excluded[reason] = excluded.get(reason, 0) + 1
                continue
            flags = designations.get(code)
            if flags and (flags["administrative"] or flags["suspended"]):
                key = "administrative" if flags["administrative"] else "suspended"
                excluded[key] = excluded.get(key, 0) + 1
                continue
            quote = quotes.get(code)
            if quote is None or flags is None:
                raise CollectorError(
                    "collector_schema_changed",
                    f"{code}의 시세 또는 지정내역 행이 누락되었습니다.",
                    source="KRX",
                    details={"code": code, "quote": quote is not None, "designation": flags is not None},
                )
            if flags["administrative"] or flags["suspended"]:
                key = "administrative" if flags["administrative"] else "suspended"
                excluded[key] = excluded.get(key, 0) + 1
                continue
            history_start = (target_date - timedelta(days=420)).strftime("%Y%m%d")
            rows, _ = self.client.fetch_rows(
                self.history_dataset,
                {
                    "isuCd": master["isin"],
                    "strtDd": history_start,
                    "endDd": compact,
                    "adjStkPrc": "2",
                    "adjStkPrc_check": "Y",
                },
            )
            closes = self.parse_history(rows, target_date)
            history_request_count += 1
            if len(closes) < 252:
                excluded["history_shorter_than_252"] = excluded.get("history_shorter_than_252", 0) + 1
                continue
            observations.append(
                StockObservation(
                    code=code,
                    name=master["name"],
                    close=quote["close"],
                    previous_close=quote["previous_close"],
                    closes_252=tuple(closes[-252:]),
                    suspended=False,
                    administrative=False,
                    product_type=master["product_type"],
                    listed_date=master["listed_date"],
                )
            )
            if self.request_interval:
                time.sleep(self.request_interval)

        if not observations:
            raise CollectorError(
                "collector_schema_changed", "필터 후 유효 KOSPI 보통주가 0개입니다.", source="KRX"
            )
        records = self.aggregate_records(observations, target_date, retrieved_at, excluded)
        return CollectionBatch(
            records,
            raw_payload={
                "master": master_payload,
                "quotes": quote_payload,
                "designations": designation_payload,
                "histories": {
                    "dataset": self.history_dataset,
                    "requested_stock_count": history_request_count,
                    "included_stock_count": len(observations),
                    "lookback_trading_days": 252,
                    "requested_end": compact,
                },
            },
            diagnostics=[{"excluded_counts": excluded}],
        )

    @staticmethod
    def parse_master(rows: Sequence[Mapping[str, Any]]) -> dict[str, dict[str, Any]]:
        result: dict[str, dict[str, Any]] = {}
        for row in rows:
            market = str(first_value(row, ["MKT_TP_NM", "시장구분", "market"]) or "")
            if market and "KOSPI" not in market.upper() and "유가증권" not in market:
                continue
            code = str(first_value(row, ["ISU_SRT_CD", "종목코드", "short_code"]) or "").strip()
            name = str(first_value(row, ["ISU_ABBRV", "ISU_NM", "종목명", "한글 종목약명"]) or "").strip()
            isin = str(first_value(row, ["ISU_CD", "표준코드", "full_code"]) or "").strip()
            product_type = str(first_value(row, ["KIND_STKCERT_TP_NM", "SECUGRP_NM", "주식종류", "상품유형"]) or "").strip()
            listed_raw = first_value(row, ["LIST_DD", "상장일", "listing_date"])
            if not code or not name or not isin or not product_type:
                raise CollectorError(
                    "collector_schema_changed", "KRX 전종목 기본정보의 필수 열이 누락되었습니다.", source="KRX"
                )
            result[code] = {
                "name": name,
                "isin": isin,
                "product_type": product_type,
                "listed_date": parse_source_date(listed_raw, source="KRX") if listed_raw else None,
            }
        if not result:
            raise CollectorError("collector_schema_changed", "KOSPI 기본정보 행이 0개입니다.", source="KRX")
        return result

    @staticmethod
    def parse_quotes(rows: Sequence[Mapping[str, Any]], target_date: date, *, excluded_codes: set[str] | None = None) -> dict[str, dict[str, Decimal]]:
        result: dict[str, dict[str, Decimal]] = {}
        for row in rows:
            raw_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자"])
            if raw_date is not None and parse_source_date(raw_date, source="KRX") != target_date:
                continue
            code = str(first_value(row, ["ISU_SRT_CD", "ISU_CD", "종목코드"]) or "").strip()
            if code in (excluded_codes or set()):
                continue
            close_raw = first_value(row, ["TDD_CLSPRC", "종가", "close"])
            previous_raw = first_value(row, ["PREV_DD_CLSPRC", "전일종가", "previous_close"])
            change_raw = first_value(row, ["CMPPREVDD_PRC", "대비", "change"])
            if not code or close_raw is None:
                raise CollectorError("collector_schema_changed", "전종목 시세 필수 열이 없습니다.", source="KRX")
            close = decimal_value(close_raw, source="KRX", field_name="stock_close")
            if previous_raw is None and change_raw is None:
                raise CollectorError("collector_schema_changed", "전 거래일 종가를 계산할 열이 없습니다.", source="KRX")
            previous = (
                decimal_value(previous_raw, source="KRX", field_name="previous_close")
                if previous_raw is not None
                else close - decimal_value(change_raw, source="KRX", field_name="change")
            )
            result[code] = {"close": close, "previous_close": previous}
        if not result:
            raise CollectorError("collector_schema_changed", "대상일 KOSPI 시세 행이 0개입니다.", source="KRX")
        return result

    @staticmethod
    def parse_designations(rows: Sequence[Mapping[str, Any]]) -> dict[str, dict[str, bool]]:
        result: dict[str, dict[str, bool]] = {}
        for row in rows:
            code = str(first_value(row, ["ISU_SRT_CD", "ISU_CD", "종목코드"]) or "").strip()
            if not code:
                continue
            administrative = first_value(row, ["ADMISU_YN", "관리종목여부", "관리종목"])
            suspended = first_value(row, ["TRD_STOP_YN", "거래정지여부", "매매거래정지"])
            if administrative is None or suspended is None:
                raise CollectorError(
                    "collector_schema_changed", "전종목 지정내역의 관리/정지 여부 열이 없습니다.", source="KRX"
                )
            result[code] = {
                "administrative": str(administrative).strip().upper() in {"Y", "1", "TRUE", "예", "관리"},
                "suspended": str(suspended).strip().upper() in {"Y", "1", "TRUE", "예", "정지"},
            }
        if not result:
            raise CollectorError("collector_schema_changed", "전종목 지정내역 행이 0개입니다.", source="KRX")
        return result

    @staticmethod
    def parse_history(rows: Sequence[Mapping[str, Any]], target_date: date) -> list[Decimal]:
        parsed: list[tuple[date, Decimal]] = []
        for row in rows:
            raw_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자"])
            close = first_value(row, ["TDD_CLSPRC", "종가", "close"])
            if raw_date is None or close is None:
                raise CollectorError("collector_schema_changed", "개별종목 시세 추이 필수 열이 없습니다.", source="KRX")
            row_date = parse_source_date(raw_date, source="KRX")
            if row_date <= target_date:
                parsed.append((row_date, decimal_value(close, source="KRX", field_name="stock_close")))
        by_day = {day: close for day, close in parsed}
        ordered = sorted(by_day.items())
        if not ordered or ordered[-1][0] != target_date:
            raise CollectorError("stale_source", "종목 이력의 마지막 날짜가 대상일과 다릅니다.", source="KRX")
        return [close for _, close in ordered[-252:]]

    @classmethod
    def static_exclusion_reason(cls, master: Mapping[str, Any]) -> str | None:
        name = str(master["name"])
        product_type = str(master["product_type"])
        if not ("보통" in product_type or product_type in {"주권", "COMMON", "COMMON_STOCK"}):
            return "not_common_stock"
        for pattern in cls.excluded_name_patterns:
            if pattern.search(name):
                return "excluded_name_or_vehicle_type"
        if any(token in product_type.upper() for token in ("ETF", "ETN", "REIT", "SPAC")):
            return "excluded_product_type"
        return None

    @classmethod
    def aggregate_records(
        cls,
        observations: Sequence[StockObservation],
        target_date: date,
        retrieved_at: datetime,
        excluded: Mapping[str, int] | None = None,
    ) -> list[CollectorRecord]:
        advances = sum(item.close > item.previous_close for item in observations)
        declines = sum(item.close < item.previous_close for item in observations)
        unchanged = len(observations) - advances - declines
        values = {
            "new_high_count": sum(item.new_high for item in observations),
            "new_low_count": sum(item.new_low for item in observations),
            "advances": advances,
            "declines": declines,
            "unchanged": unchanged,
            "eligible_kospi_count": len(observations),
        }
        return [
            CollectorRecord(
                target_date,
                field,
                value,
                "KRX",
                cls.history_dataset,
                retrieved_at,
                status="final",
                unit="count",
                metadata={"excluded_counts": dict(excluded or {})},
            )
            for field, value in values.items()
        ]
