from __future__ import annotations

from datetime import date, datetime
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, decimal_value, first_value, json_rows, now_kst, parse_source_date
from .krx_client import KRXDataClient


class BondIndexCollector:
    default_dataset = "dbms/MDC/STAT/standard/MDCSTAT00801"

    def __init__(
        self,
        client: KRXDataClient | None = None,
        *,
        dataset: str | None = None,
        query_parameters: Mapping[str, str] | None = None,
        series_id: str = "KRX_KTB_AGGREGATE_TOTAL_RETURN",
        expected_name_tokens: Sequence[str] = ("국고", "총수익"),
    ) -> None:
        self.client = client or KRXDataClient()
        self.dataset = dataset or self.default_dataset
        self.query_parameters = dict(query_parameters or {"idxId": series_id})
        self.series_id = series_id
        self.expected_name_tokens = tuple(expected_name_tokens)

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        compact = target_date.strftime("%Y%m%d")
        rows, payload = self.client.fetch_rows(
            self.dataset,
            {**self.query_parameters, "strtDd": compact, "endDd": compact},
        )
        record = self.parse_rows(rows, target_date, retrieved_at or now_kst())
        return CollectionBatch([record], raw_payload=payload)

    def parse_rows(self, rows: Sequence[Mapping[str, Any]], target_date: date, retrieved_at: datetime) -> CollectorRecord:
        matches: list[Mapping[str, Any]] = []
        open_api_rows = any(first_value(row, ["TOT_EARNG_IDX"]) is not None for row in rows)
        for row in rows:
            raw_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자"])
            name = str(first_value(row, ["IDX_NM", "BND_IDX_GRP_NM", "지수명", "name"]) or "")
            if raw_date and parse_source_date(raw_date, source="KRX") == target_date:
                if open_api_rows and name in {"KTB 지수", "KTB index"}:
                    matches.append(row)
                elif not open_api_rows and all(token in name for token in self.expected_name_tokens):
                    matches.append(row)
        if len(matches) != 1:
            raise CollectorError(
                "collector_schema_changed",
                "동일 계열 국고채 종합 총수익지수 행을 유일하게 식별하지 못했습니다.",
                source="KRX",
                details={"matching_rows": len(matches), "required_name_tokens": self.expected_name_tokens},
            )
        value = first_value(matches[0], ["TOT_EARNG_IDX", "CLSPRC_IDX", "IDX_CLSPRC", "총수익지수", "종가", "지수"])
        if value is None:
            raise CollectorError("collector_schema_changed", "채권 총수익지수 값 열이 없습니다.", source="KRX")
        return CollectorRecord(
            target_date,
            "ktb_total_return_index",
            decimal_value(value, source="KRX", field_name="ktb_total_return_index"),
            "KRX",
            self.dataset,
            retrieved_at,
            unit="index_point",
            metadata={"series_id": self.series_id, "series_name": first_value(matches[0], ["IDX_NM", "BND_IDX_GRP_NM", "지수명"])},
        )
