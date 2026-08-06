from __future__ import annotations

import json
from datetime import date, datetime
from typing import Any, Mapping

from .base import CollectionBatch, CollectorError, CollectorRecord, HTTPTransport, decimal_value, first_value, now_kst, parse_source_date


class KOFIARateCollector:
    """Optional configured KOFIA structured endpoint; never substitutes missing ECOS fields."""

    def __init__(
        self,
        endpoint: str | None = None,
        transport: HTTPTransport | None = None,
        *,
        field_mapping: Mapping[str, str] | None = None,
    ) -> None:
        self.endpoint = endpoint
        self.transport = transport or HTTPTransport()
        self.field_mapping = dict(field_mapping or {})

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        if not self.endpoint:
            raise CollectorError(
                "collector_not_configured",
                "KOFIA 공개 구조화 요청 주소가 설정되지 않았습니다. 값은 빈값으로 유지합니다.",
                source="KOFIA",
                retryable=False,
            )
        body, headers, final_url = self.transport.request(self.endpoint)
        content_type = headers.get("Content-Type", "").casefold()
        if "html" in content_type or "login" in final_url.casefold():
            raise CollectorError("collector_schema_changed", "KOFIA 요청이 로그인/HTML 페이지로 바뀌었습니다.", source="KOFIA")
        try:
            payload = json.loads(body)
        except json.JSONDecodeError as error:
            raise CollectorError("collector_schema_changed", "KOFIA 응답이 JSON이 아닙니다.", source="KOFIA") from error
        rows = payload.get("data") if isinstance(payload, Mapping) else None
        if not isinstance(rows, list):
            raise CollectorError("collector_schema_changed", "KOFIA 구조화 행 배열이 없습니다.", source="KOFIA")
        retrieved_at = retrieved_at or now_kst()
        records: list[CollectorRecord] = []
        for field, source_name in self.field_mapping.items():
            matches = [row for row in rows if isinstance(row, Mapping) and str(first_value(row, ["name", "항목명"]) or "") == source_name]
            if len(matches) != 1:
                raise CollectorError("collector_schema_changed", f"KOFIA {source_name} 행을 유일하게 찾지 못했습니다.", source="KOFIA")
            row = matches[0]
            if parse_source_date(first_value(row, ["date", "기준일"]), source="KOFIA") != target_date:
                raise CollectorError("stale_source", f"KOFIA {source_name} 날짜가 대상일과 다릅니다.", source="KOFIA")
            unit = str(first_value(row, ["unit", "단위"]) or "")
            if "%" not in unit and "percent" not in unit.casefold():
                raise CollectorError("validation_failed", f"KOFIA {source_name} 단위가 %가 아닙니다.", source="KOFIA")
            records.append(CollectorRecord(target_date, field, decimal_value(first_value(row, ["value", "값"]), source="KOFIA", field_name=field), "KOFIA", self.endpoint, retrieved_at, unit="percent"))
        return CollectionBatch(records, raw_payload=payload)
