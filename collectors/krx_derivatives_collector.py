from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, decimal_value, first_value, json_rows, now_kst, parse_source_date
from .krx_client import KRXDataClient


class KRXDerivativesCollector:
    """All KOSPI 200 option expiries/strikes, summed by trading value."""

    dataset = "dbms/MDC/STAT/standard/MDCSTAT12501"

    def __init__(
        self,
        client: KRXDataClient | None = None,
        *,
        dataset: str | None = None,
        query_parameters: Mapping[str, str] | None = None,
    ) -> None:
        self.client = client or KRXDataClient()
        self.dataset = dataset or self.dataset
        self.query_parameters = dict(query_parameters or {"prodId": "KRDRVOPK2I"})

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        rows, payload = self.client.fetch_rows(
            self.dataset,
            {**self.query_parameters, "trdDd": target_date.strftime("%Y%m%d"), "money": "1"},
        )
        records = self.parse_rows(rows, target_date, retrieved_at or now_kst())
        return CollectionBatch(records, raw_payload=payload)

    def parse_rows(
        self,
        rows: Sequence[Mapping[str, Any]],
        target_date: date,
        retrieved_at: datetime,
    ) -> list[CollectorRecord]:
        put_value = Decimal(0)
        call_value = Decimal(0)
        put_contracts = call_contracts = 0
        expiries: set[str] = set()
        accepted_rows = 0
        expiry_types: set[str] = set()
        for row in rows:
            raw_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자"])
            if raw_date is not None and parse_source_date(raw_date, source="KRX") != target_date:
                continue
            product = str(first_value(row, ["PROD_NM", "기초자산명", "상품명", "ISU_NM"]) or "")
            if product and not ("KOSPI 200" in product.upper() or "코스피200" in product.replace(" ", "")):
                continue
            if "MINI" in product.upper() or "미니" in product:
                continue
            option_type = str(first_value(row, ["RGHT_TP_NM", "CALL_PUT_DVSN_NM", "권리유형", "콜풋구분"]) or "")
            name = str(first_value(row, ["ISU_NM", "종목명"]) or "")
            trade_value = first_value(row, ["ACC_TRDVAL", "거래대금", "TRDVAL", "trade_value"])
            expiry = str(first_value(row, ["EXP_DD", "최종거래일", "만기", "EXPIRY"]) or "")
            if not option_type:
                option_type = name
            if trade_value is None or not option_type:
                raise CollectorError(
                    "collector_schema_changed", "옵션 응답의 권리유형 또는 거래대금 열이 없습니다.", source="KRX"
                )
            value = decimal_value(trade_value, source="KRX", field_name="option_trade_value")
            folded = option_type.upper()
            if "PUT" in folded or "풋" in option_type:
                put_value += value
                put_contracts += 1
            elif "CALL" in folded or "콜" in option_type:
                call_value += value
                call_contracts += 1
            else:
                raise CollectorError(
                    "collector_schema_changed", f"옵션 권리유형을 해석할 수 없습니다: {option_type}", source="KRX"
                )
            accepted_rows += 1
            if expiry:
                expiries.add(expiry)
                compact_expiry = "".join(character for character in expiry if character.isdigit())
                if compact_expiry == target_date.strftime("%Y%m%d"):
                    weekly = "위클리" in product + name or "WEEK" in (product + name).upper()
                    expiry_types.add("weekly" if weekly else "monthly")
        if accepted_rows == 0 or put_contracts == 0 or call_contracts == 0:
            raise CollectorError(
                "collector_schema_changed",
                "KOSPI200 풋/콜 전종목 행이 모두 존재하지 않습니다.",
                source="KRX",
                details={"accepted_rows": accepted_rows, "put_rows": put_contracts, "call_rows": call_contracts},
            )
        if call_value <= 0:
            raise CollectorError("validation_failed", "콜옵션 거래대금 합계가 0입니다.", source="KRX")
        metadata = {
            "aggregation": "all_expiries_all_strikes_trade_value",
            "expiry_count": len(expiries),
            "option_expiry_types": sorted(expiry_types),
            "observed_expiry_dates": sorted(expiries),
            "put_rows": put_contracts,
            "call_rows": call_contracts,
        }
        return [
            CollectorRecord(target_date, "put_option_value", put_value, "KRX", self.dataset, retrieved_at, unit="KRW", metadata=metadata),
            CollectorRecord(target_date, "call_option_value", call_value, "KRX", self.dataset, retrieved_at, unit="KRW", metadata=metadata),
        ]
