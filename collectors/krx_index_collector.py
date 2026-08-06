from __future__ import annotations

from datetime import date, datetime
from typing import Any, Mapping, Sequence

from .base import (
    CollectionBatch,
    CollectorError,
    CollectorRecord,
    decimal_value,
    first_value,
    json_rows,
    normalized_key,
    now_kst,
    parse_source_date,
)
from .krx_client import KRXDataClient


class KRXIndexCollector:
    dataset = "dbms/MDC/STAT/standard/MDCSTAT00301"
    series = {
        "kospi_close": {"indIdx": "1", "indIdx2": "001", "name": "KOSPI"},
        "kospi200_close": {"indIdx": "1", "indIdx2": "028", "name": "KOSPI 200"},
    }

    def __init__(self, client: KRXDataClient | None = None) -> None:
        self.client = client or KRXDataClient()

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved_at = retrieved_at or now_kst()
        records: list[CollectorRecord] = []
        raw: dict[str, Any] = {}
        compact = target_date.strftime("%Y%m%d")
        for field, definition in self.series.items():
            rows, payload = self.client.fetch_rows(
                self.dataset,
                {
                    "indIdx": definition["indIdx"],
                    "indIdx2": definition["indIdx2"],
                    "strtDd": compact,
                    "endDd": compact,
                },
            )
            record = self.parse_rows(
                rows,
                target_date=target_date,
                field=field,
                series_name=definition["name"],
                retrieved_at=retrieved_at,
            )
            records.append(record)
            raw[field] = payload
        return CollectionBatch(records=records, raw_payload=raw)

    @classmethod
    def parse_rows(
        cls,
        rows: Sequence[Mapping[str, Any]],
        *,
        target_date: date,
        field: str,
        series_name: str,
        retrieved_at: datetime,
    ) -> CollectorRecord:
        matching: list[Mapping[str, Any]] = []
        for row in rows:
            raw_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자", "date"])
            if raw_date is not None and parse_source_date(raw_date, source="KRX") == target_date:
                matching.append(row)
        aliases = {
            "kospi_close": {normalized_key("KOSPI"), normalized_key("코스피")},
            "kospi200_close": {normalized_key("KOSPI 200"), normalized_key("코스피 200")},
        }.get(field, {normalized_key(series_name)})
        named = [
            row for row in matching
            if normalized_key(str(first_value(row, ["IDX_NM", "지수명", "name"]) or "")) in aliases
        ]
        if named:
            matching = named
        if len(matching) != 1:
            raise CollectorError(
                "collector_schema_changed",
                f"{series_name}의 대상일 행이 정확히 1개가 아닙니다.",
                source="KRX",
                details={"target_date": target_date.isoformat(), "matching_rows": len(matching)},
            )
        close = first_value(matching[0], ["CLSPRC_IDX", "종가", "close", "IDX_CLSPRC"])
        if close is None:
            raise CollectorError(
                "collector_schema_changed", f"{series_name} 종가 열이 없습니다.", source="KRX"
            )
        return CollectorRecord(
            date=target_date,
            field=field,
            value=decimal_value(close, source="KRX", field_name=field),
            source="KRX",
            source_url_or_dataset=cls.dataset,
            retrieved_at_kst=retrieved_at,
            status="final",
            unit="index_point",
            metadata={"series_name": series_name},
        )
