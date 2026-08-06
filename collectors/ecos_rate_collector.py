from __future__ import annotations

import os
from datetime import date, datetime, timedelta
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, HTTPTransport, decimal_value, now_kst, parse_source_date


class ECOSRateCollector:
    """ECOS latest indicators and historical StatisticSearch are kept separate."""

    service_endpoint = "https://ecos.bok.or.kr/serviceEndpoint/httpService/request.json"
    open_api_base = "https://ecos.bok.or.kr/api/StatisticSearch"
    dataset = "817Y002"
    items = {
        "government_bond_3y_yield": ("010200000", "국고채(3년)"),
        "corporate_aa_3y_yield": ("010310000", "회사채(3년,AA-)"),
        "corporate_bbb_3y_yield": ("010320000", "회사채(3년,BBB-)"),
    }
    latest_names = {
        "government_bond_3y_yield": "국고채(3년)",
        "corporate_aa_3y_yield": "회사채(3년,AA-)",
    }

    def __init__(self, transport: HTTPTransport | None = None, *, api_key: str | None = None) -> None:
        self.transport = transport or HTTPTransport()
        self.api_key = api_key or os.environ.get("ECOS_API_KEY", "sample")

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved_at = retrieved_at or now_kst()
        latest_payload: Mapping[str, Any] | None = None
        latest_by_name: dict[str, Mapping[str, Any]] = {}
        diagnostics: list[Mapping[str, Any]] = []
        try:
            latest_payload = self.fetch_latest(retrieved_at)
            for row in self.parse_latest_rows(latest_payload):
                latest_by_name[str(row.get("cdNm", "")).replace(" ", "")] = row
        except CollectorError as error:
            diagnostics.append(error.as_dict())

        records: list[CollectorRecord] = []
        history_payloads: dict[str, Any] = {}
        for field, (item_code, item_name) in self.items.items():
            latest_name = self.latest_names.get(field)
            latest_row = latest_by_name.get(latest_name.replace(" ", "")) if latest_name else None
            if latest_row and str(latest_row.get("originalTimePeriod") or ""):
                latest_date = parse_source_date(latest_row["originalTimePeriod"], source="ECOS")
                if latest_date == target_date:
                    records.append(
                        CollectorRecord(
                            target_date,
                            field,
                            decimal_value(latest_row.get("obsValue"), source="ECOS", field_name=field),
                            "ECOS",
                            "OSUUA03R02/latest_daily_indicator",
                            retrieved_at,
                            unit="percent",
                            metadata={"dataset": self.dataset, "item_code": item_code, "latest_indicator": True},
                        )
                    )
                    continue
            history = self.fetch_historical(target_date, item_code)
            history_payloads[field] = history
            records.append(
                self.parse_historical_record(history, target_date, field, item_code, item_name, retrieved_at)
            )
        return CollectionBatch(
            records,
            raw_payload={"latest": latest_payload, "historical": history_payloads},
            diagnostics=diagnostics,
        )

    def fetch_latest(self, retrieved_at: datetime) -> Mapping[str, Any]:
        snd_dtm = retrieved_at.strftime("%Y%m%d%H%M%S%f")[:17]
        request = {
            "header": {
                "guidSeq": 1,
                "trxCd": "OSUUA03R02",
                "scrId": "IECOSPC",
                "sysCd": "03",
                "fstChnCd": "WEB",
                "langDvsnCd": "KO",
                "envDvsnCd": "D",
                "sndRspnDvsnCd": "S",
                "sndDtm": snd_dtm,
                "ipAddr": None,
                "usrId": "IECOSPC",
                "pageNum": 1,
                "pageCnt": 1000,
            },
            "data": {"pageNum": 1, "langCd": "ko"},
        }
        body, _, _ = self.transport.request(
            self.service_endpoint,
            method="POST",
            json_body=request,
            headers={"Origin": "https://ecos.bok.or.kr", "Referer": "https://ecos.bok.or.kr/"},
        )
        return self._json_mapping(body, "latest_daily_indicator")

    def fetch_historical(self, target_date: date, item_code: str) -> Mapping[str, Any]:
        # ECOS occasionally answers INFO-200 for an exact one-day request even
        # though that observation is present in a short range request.  Query a
        # bounded nine-calendar-day window and let the parser select the exact
        # target date.  The window contains at most seven weekdays, so it also
        # stays below the public sample key's ten-row limit.
        start = (target_date - timedelta(days=4)).strftime("%Y%m%d")
        end = (target_date + timedelta(days=4)).strftime("%Y%m%d")
        url = "/".join(
            [
                self.open_api_base,
                self.api_key,
                "json",
                "kr",
                "1",
                "10" if self.api_key == "sample" else "100",
                self.dataset,
                "D",
                start,
                end,
                item_code,
            ]
        )
        body, _, _ = self.transport.request(url)
        return self._json_mapping(body, f"{self.dataset}/D/{item_code}")

    @staticmethod
    def _json_mapping(body: bytes, dataset: str) -> Mapping[str, Any]:
        import json

        try:
            payload = json.loads(body)
        except json.JSONDecodeError as error:
            raise CollectorError(
                "collector_schema_changed", "ECOS 응답이 JSON이 아닙니다.", source="ECOS", details={"dataset": dataset}
            ) from error
        if not isinstance(payload, Mapping):
            raise CollectorError("collector_schema_changed", "ECOS JSON 최상위 형식이 변경되었습니다.", source="ECOS")
        if "RESULT" in payload:
            result = payload["RESULT"]
            raise CollectorError(
                "collector_source_error",
                str(result.get("MESSAGE", "ECOS 오류")) if isinstance(result, Mapping) else str(result),
                source="ECOS",
                details={"dataset": dataset, "result": result},
            )
        return payload

    @staticmethod
    def parse_latest_rows(payload: Mapping[str, Any]) -> list[Mapping[str, Any]]:
        header = payload.get("header")
        if isinstance(header, Mapping) and str(header.get("rspnDvsnCd")) != "0":
            raise CollectorError("collector_source_error", "ECOS 최신 일일지표 조회가 실패했습니다.", source="ECOS")
        data = payload.get("data")
        rows = data.get("mainIndicatorList") if isinstance(data, Mapping) else None
        if not isinstance(rows, list) or not rows:
            raise CollectorError("collector_schema_changed", "ECOS 최신 일일지표 행이 없습니다.", source="ECOS")
        return [row for row in rows if isinstance(row, Mapping)]

    @classmethod
    def parse_historical_record(
        cls,
        payload: Mapping[str, Any],
        target_date: date,
        field: str,
        item_code: str,
        expected_name: str,
        retrieved_at: datetime,
    ) -> CollectorRecord:
        search = payload.get("StatisticSearch")
        rows = search.get("row") if isinstance(search, Mapping) else None
        if not isinstance(rows, list):
            raise CollectorError(
                "collector_schema_changed",
                f"ECOS {expected_name} 조회 행 형식이 변경되었습니다.",
                source="ECOS",
                details={"rows": None},
            )
        matching_rows = [
            row
            for row in rows
            if isinstance(row, Mapping)
            and str(row.get("TIME") or "").replace("-", "").replace("/", "") == target_date.strftime("%Y%m%d")
        ]
        if len(matching_rows) != 1:
            raise CollectorError(
                "collector_source_error",
                f"ECOS {expected_name} 대상일 원자료를 찾지 못했습니다.",
                source="ECOS",
                retryable=False,
                details={"target_date": target_date.isoformat(), "rows": len(rows), "matches": len(matching_rows)},
            )
        row = matching_rows[0]
        if str(row.get("STAT_CODE")) != cls.dataset or str(row.get("ITEM_CODE1")) != item_code:
            raise CollectorError("collector_schema_changed", "ECOS 통계표/항목 코드가 변경되었습니다.", source="ECOS")
        if parse_source_date(row.get("TIME"), source="ECOS") != target_date:
            raise CollectorError("stale_source", f"ECOS {expected_name} 날짜가 대상일과 다릅니다.", source="ECOS")
        unit = str(row.get("UNIT_NAME") or "")
        if "%" not in unit and "percent" not in unit.casefold():
            raise CollectorError("validation_failed", f"ECOS {expected_name} 단위가 %가 아닙니다: {unit}", source="ECOS")
        return CollectorRecord(
            target_date,
            field,
            decimal_value(row.get("DATA_VALUE"), source="ECOS", field_name=field),
            "ECOS",
            f"StatisticSearch/{cls.dataset}/D/{item_code}",
            retrieved_at,
            unit="percent",
            metadata={"dataset": cls.dataset, "item_code": item_code, "item_name": row.get("ITEM_NAME1")},
        )
