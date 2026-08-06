from __future__ import annotations

from datetime import date, datetime
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, decimal_value, first_value, normalized_key, now_kst, parse_source_date
from .krx_client import KRXDataClient


class KRXVKOSPICollector:
    """VKOSPI from KRX's derivative/other-index time-series dataset.

    The dataset and index identifiers are configuration points because KRX has
    changed the screen mapping before. A missing/changed mapping is fatal; no
    realised-volatility substitute is allowed.
    """

    default_dataset = "dbms/MDC/STAT/standard/MDCSTAT01201"

    def __init__(
        self,
        client: KRXDataClient | None = None,
        *,
        dataset: str | None = None,
        query_parameters: Mapping[str, str] | None = None,
    ) -> None:
        self.client = client or KRXDataClient()
        self.dataset = dataset or self.default_dataset
        self.query_parameters = dict(query_parameters or {"idxIndMidclssCd": "03", "idxIndCd": "VKOSPI"})

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        compact = target_date.strftime("%Y%m%d")
        rows, payload = self.client.fetch_rows(
            self.dataset,
            {**self.query_parameters, "strtDd": compact, "endDd": compact},
        )
        record = self.parse_rows(rows, target_date, retrieved_at or now_kst())
        return CollectionBatch([record], raw_payload=payload)

    def parse_rows(
        self,
        rows: Sequence[Mapping[str, Any]],
        target_date: date,
        retrieved_at: datetime,
    ) -> CollectorRecord:
        exact_names = {"vkospi", "코스피200변동성지수"}
        candidates = []
        for row in rows:
            row_date = first_value(row, ["TRD_DD", "BAS_DD", "거래일", "기준일자", "일자", "date"])
            name = str(first_value(row, ["IDX_NM", "지수명", "name"]) or "")
            if (
                row_date
                and parse_source_date(row_date, source="KRX") == target_date
                and normalized_key(name) in exact_names
            ):
                candidates.append(row)
        if len(candidates) != 1:
            raise CollectorError(
                "collector_schema_changed",
                "VKOSPI 대상일 행을 유일하게 식별하지 못했습니다.",
                source="KRX",
                details={"matching_rows": len(candidates)},
            )
        close = first_value(candidates[0], ["CLSPRC_IDX", "IDX_CLSPRC", "종가", "close"])
        if close is None:
            raise CollectorError("collector_schema_changed", "VKOSPI 종가 열이 없습니다.", source="KRX")
        return CollectorRecord(
            date=target_date,
            field="vkospi",
            value=decimal_value(close, source="KRX", field_name="vkospi"),
            source="KRX",
            source_url_or_dataset=self.dataset,
            retrieved_at_kst=retrieved_at,
            status="final",
            unit="index_point",
            metadata={"series_name": "VKOSPI", "series_id": "KRX_VKOSPI"},
        )
