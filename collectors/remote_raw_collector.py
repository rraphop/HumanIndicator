from __future__ import annotations

import json
import urllib.parse
from datetime import date, datetime
from typing import Any, Mapping

from .base import (
    CollectionBatch,
    CollectorError,
    CollectorRecord,
    HTTPTransport,
    decimal_value,
    now_kst,
    parse_source_date,
    redacted_url,
)


class RemoteRawCollector:
    """Optional user-supplied raw-data API feeding the unchanged v2.1 formula.

    Accepted responses are a record array or ``{"records": [...]}``.  Every
    record must use the common date/field/value/status schema.  A calculated
    ``fear_greed_score`` alone is deliberately rejected because that would
    bypass S1~S7 calculation.
    """

    def __init__(self, endpoint: str, *, bearer_token: str | None = None, transport: HTTPTransport | None = None) -> None:
        self.endpoint = endpoint.strip()
        self.bearer_token = bearer_token
        self.transport = transport or HTTPTransport()
        if not self.endpoint:
            raise ValueError("endpoint is required")
        parts = urllib.parse.urlsplit(self.endpoint)
        if not parts.hostname or parts.username or parts.password or (parts.scheme != "https" and not (
            parts.scheme == "http" and parts.hostname in {"localhost", "127.0.0.1", "::1"}
        )):
            raise ValueError("원자료 API는 HTTPS 주소가 필요합니다(로컬 테스트 서버 제외).")

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved_at = retrieved_at or now_kst()
        url = self._url_for(target_date)
        headers = {"Accept": "application/json"}
        if self.bearer_token:
            headers["Authorization"] = f"Bearer {self.bearer_token}"
        body, response_headers, final_url = self.transport.request(url, headers=headers)
        if "html" in response_headers.get("Content-Type", "").casefold() or "login" in final_url.casefold():
            raise CollectorError("collector_schema_changed", "원자료 API가 HTML/로그인 페이지를 반환했습니다.", source="RAW_API")
        try:
            payload = json.loads(body)
        except json.JSONDecodeError as error:
            raise CollectorError("collector_schema_changed", "원자료 API 응답이 JSON이 아닙니다.", source="RAW_API") from error
        rows: Any = payload.get("records") if isinstance(payload, Mapping) else payload
        if not isinstance(rows, list) or not rows:
            raise CollectorError("collector_schema_changed", "원자료 API record 배열이 비어 있습니다.", source="RAW_API")
        records: list[CollectorRecord] = []
        for row in rows:
            if not isinstance(row, Mapping):
                raise CollectorError("collector_schema_changed", "원자료 API 행이 객체가 아닙니다.", source="RAW_API")
            field = str(row.get("field") or "").strip()
            if not field or field == "fear_greed_score":
                if field == "fear_greed_score":
                    raise CollectorError("collector_schema_changed", "계산된 지수 대신 S1~S7 원자료 필드가 필요합니다.", source="RAW_API")
                continue
            source_date = parse_source_date(row.get("date") or row.get("source_date"), source="RAW_API")
            if source_date != target_date:
                continue
            metadata = row.get("metadata") or {}
            if not isinstance(metadata, Mapping):
                raise CollectorError("collector_schema_changed", "원자료 metadata는 객체여야 합니다.", source="RAW_API")
            value = row.get("value")
            status = str(row.get("status") or "final")
            records.append(
                CollectorRecord(
                    target_date,
                    field,
                    decimal_value(value, source="RAW_API", field_name=field) if value not in (None, "") else None,
                    str(row.get("source") or "USER_RAW_API"),
                    redacted_url(str(row.get("source_url_or_dataset") or self.endpoint))[0],
                    retrieved_at,
                    status=status,
                    unit=str(row.get("unit")) if row.get("unit") else None,
                    metadata={**metadata, "api_source_date": source_date.isoformat()},
                )
            )
        if not records:
            raise CollectorError("stale_source", "원자료 API에 대상일 행이 없습니다.", source="RAW_API")
        return CollectionBatch(records, raw_payload=payload)

    def _url_for(self, target_date: date) -> str:
        if "{date}" in self.endpoint:
            return self.endpoint.replace("{date}", target_date.isoformat())
        parts = urllib.parse.urlsplit(self.endpoint)
        query = urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
        query = [(key, value) for key, value in query if key != "date"]
        query.append(("date", target_date.isoformat()))
        return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, urllib.parse.urlencode(query), parts.fragment))
