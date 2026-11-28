from __future__ import annotations

import csv
import gzip
import io
import json
import re
import socket
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any, Callable, Iterable, Mapping
from zoneinfo import ZoneInfo


SEOUL = ZoneInfo("Asia/Seoul")


class CollectorError(RuntimeError):
    """A typed failure that must never be converted into an estimated value."""

    def __init__(
        self,
        code: str,
        message: str,
        *,
        source: str,
        retryable: bool = True,
        details: Mapping[str, Any] | None = None,
    ) -> None:
        super().__init__(message)
        self.code = code
        self.source = source
        self.retryable = retryable
        self.details = dict(details or {})

    def as_dict(self) -> dict[str, Any]:
        return {
            "code": self.code,
            "message": str(self),
            "source": self.source,
            "retryable": self.retryable,
            "details": self.details,
        }


@dataclass(frozen=True)
class CollectorRecord:
    date: date
    field: str
    value: int | float | Decimal | None
    source: str
    source_url_or_dataset: str
    retrieved_at_kst: datetime
    status: str = "final"
    unit: str | None = None
    metadata: Mapping[str, Any] = field(default_factory=dict)

    def as_dict(self) -> dict[str, Any]:
        value: int | float | None
        if isinstance(self.value, Decimal):
            value = float(self.value)
        else:
            value = self.value
        return {
            "date": self.date.isoformat(),
            "field": self.field,
            "value": value,
            "source": self.source,
            "source_url_or_dataset": self.source_url_or_dataset,
            "retrieved_at_kst": self.retrieved_at_kst.astimezone(SEOUL).isoformat(),
            "status": self.status,
            "unit": self.unit,
            "metadata": dict(self.metadata),
        }


@dataclass
class CollectionBatch:
    records: list[CollectorRecord]
    raw_payload: Mapping[str, Any] | list[Any] | None = None
    diagnostics: list[Mapping[str, Any]] = field(default_factory=list)


def now_kst() -> datetime:
    return datetime.now(SEOUL)


def normalized_key(value: str) -> str:
    return re.sub(r"[^0-9a-z가-힣]", "", value.casefold())


def first_value(row: Mapping[str, Any], aliases: Iterable[str]) -> Any:
    by_key = {normalized_key(str(key)): value for key, value in row.items()}
    for alias in aliases:
        key = normalized_key(alias)
        if key in by_key and by_key[key] not in (None, "", "-"):
            return by_key[key]
    return None


def decimal_value(value: Any, *, source: str, field_name: str) -> Decimal:
    if isinstance(value, Decimal):
        result = value
    else:
        text = str(value).strip().replace(",", "").replace("%", "")
        try:
            result = Decimal(text)
        except (InvalidOperation, ValueError) as error:
            raise CollectorError(
                "collector_schema_changed",
                f"{field_name} 값을 숫자로 해석할 수 없습니다: {value!r}",
                source=source,
                details={"field": field_name, "value": str(value)},
            ) from error
    if not result.is_finite():
        raise CollectorError(
            "collector_schema_changed",
            f"{field_name} 값이 유한수가 아닙니다.",
            source=source,
            details={"field": field_name, "value": str(value)},
        )
    return result


def int_value(value: Any, *, source: str, field_name: str) -> int:
    return int(decimal_value(value, source=source, field_name=field_name))


def parse_source_date(value: Any, *, source: str) -> date:
    text = re.sub(r"[^0-9]", "", str(value))
    if len(text) != 8:
        raise CollectorError(
            "collector_schema_changed",
            f"자료일 형식을 해석할 수 없습니다: {value!r}",
            source=source,
            details={"value": str(value)},
        )
    try:
        return datetime.strptime(text, "%Y%m%d").date()
    except ValueError as error:
        raise CollectorError(
            "collector_schema_changed",
            f"유효하지 않은 자료일입니다: {value!r}",
            source=source,
        ) from error


def json_rows(payload: Mapping[str, Any], *, source: str) -> list[Mapping[str, Any]]:
    for key in ("OutBlock_1", "output", "block1", "rows", "data"):
        value = payload.get(key)
        if isinstance(value, list) and all(isinstance(row, Mapping) for row in value):
            if not value:
                raise CollectorError(
                    "collector_schema_changed", "응답 행 수가 0입니다.", source=source
                )
            return list(value)
    raise CollectorError(
        "collector_schema_changed",
        "예상한 구조화 행 배열이 응답에 없습니다.",
        source=source,
        details={"top_level_keys": list(payload)[:20]},
    )


def csv_rows(payload: bytes, *, source: str) -> list[dict[str, str]]:
    text: str | None = None
    for encoding in ("utf-8-sig", "cp949", "euc-kr"):
        try:
            text = payload.decode(encoding)
            break
        except UnicodeDecodeError:
            continue
    if text is None:
        raise CollectorError(
            "collector_schema_changed", "CSV 문자 인코딩이 변경되었습니다.", source=source
        )
    rows = list(csv.DictReader(io.StringIO(text)))
    if not rows or not rows[0]:
        raise CollectorError(
            "collector_schema_changed", "CSV 응답 행 수가 0입니다.", source=source
        )
    return rows


def read_error_body(error: urllib.error.HTTPError, *, limit: int = 400) -> str:
    """자료원이 오류 응답에 담아 보낸 설명. 읽을 수 없으면 빈 문자열.

    거절 사유를 진단하는 데 이만한 것이 없으므로, 본문을 읽다 실패했다고 해서
    원래의 HTTP 오류를 가려서는 안 된다. 무슨 일이 있어도 문자열을 돌려준다.
    """

    try:
        data = error.read()
        if (error.headers.get("Content-Encoding") or "").lower() == "gzip":
            data = gzip.decompress(data)
        return data[:limit].decode("utf-8", "replace").strip()
    except Exception:
        return ""


class SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        old, new = urllib.parse.urlsplit(request.full_url), urllib.parse.urlsplit(newurl)
        if old.scheme == "https" and new.scheme != "https":
            raise urllib.error.URLError("HTTPS 요청의 비보안 리디렉션을 거부했습니다.")
        redirected = super().redirect_request(request, fp, code, message, headers, newurl)
        if redirected is not None and (old.scheme, old.hostname, old.port) != (new.scheme, new.hostname, new.port):
            for name in list(redirected.headers):
                if any(part in name.lower() for part in ("authorization", "cookie", "token", "key", "secret")):
                    redirected.remove_header(name)
        return redirected


def redacted_url(url: str) -> tuple[str, list[str]]:
    parts = urllib.parse.urlsplit(url)
    secrets = [value for value in (parts.username, parts.password) if value]
    query = []
    for key, value in urllib.parse.parse_qsl(parts.query, keep_blank_values=True):
        if any(token in key.lower() for token in ("key", "token", "secret", "password")):
            secrets.append(value); value = "REDACTED"
        query.append((key, value))
    path = parts.path.split("/")
    if parts.hostname == "ecos.bok.or.kr" and len(path) > 3 and path[1] == "api":
        secrets.append(path[3]); path[3] = "REDACTED"
    netloc = parts.netloc.rsplit("@", 1)[-1]
    return urllib.parse.urlunsplit((parts.scheme, netloc, "/".join(path), urllib.parse.urlencode(query), "")), secrets


class HTTPTransport:
    def __init__(self, timeout: float = 30.0, user_agent: str = "HumanIndicator-KOSPI-FGI/2.1"):
        self.timeout = timeout
        self.user_agent = user_agent
        self.opener = urllib.request.build_opener(SafeRedirectHandler())

    def request(
        self,
        url: str,
        *,
        method: str = "GET",
        form: Mapping[str, Any] | None = None,
        json_body: Mapping[str, Any] | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> tuple[bytes, Mapping[str, str], str]:
        body: bytes | None = None
        request_headers = {"User-Agent": self.user_agent, "Accept": "*/*"}
        request_headers.update(headers or {})
        # 자료원이 Content-Type을 직접 정한 경우에는 그것을 남긴다. 게이트웨이
        # 중에는 헤더를 글자 그대로 대조해, 여기서 붙이는 charset 하나 때문에
        # 본문을 읽어 보지도 않고 거절하는 곳이 있다.
        declared = "Content-Type" in request_headers
        if form is not None:
            body = urllib.parse.urlencode({key: str(value) for key, value in form.items()}).encode()
            if not declared:
                request_headers["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"
        elif json_body is not None:
            body = json.dumps(json_body, ensure_ascii=False).encode("utf-8")
            if not declared:
                request_headers["Content-Type"] = "application/json"
        safe_url, secrets = redacted_url(url)
        secrets.extend(str(value) for key, value in request_headers.items()
                       if any(token in key.lower() for token in ("authorization", "token", "key", "secret")))
        def redact(value: str) -> str:
            for secret in secrets:
                if secret:
                    value = value.replace(secret, "REDACTED")
                    if secret.startswith("Bearer "):
                        value = value.replace(secret[7:], "REDACTED")
            return value
        request = urllib.request.Request(url, data=body, headers=request_headers, method=method)
        try:
            with self.opener.open(request, timeout=self.timeout) as response:
                return response.read(), dict(response.headers.items()), response.geturl()
        except urllib.error.HTTPError as error:
            # 자료원이 거절 사유를 본문에 적어 보내는 경우가 많다. 그것을 버리면
            # 상태 코드만 남아, 미리 적어 둔 추측성 문구가 실제 사유를 덮는다.
            # 토스의 "IP address not allowed"가 그렇게 사라져 승인 문제로 오인됐다.
            raise CollectorError(
                "collector_network_error",
                f"공개 자료 요청 실패: {redact(str(error))}",
                source=urllib.parse.urlsplit(url).netloc,
                details={"url": safe_url, "http_status": error.code, "response_body": redact(read_error_body(error))},
            ) from error
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError, socket.timeout) as error:
            raise CollectorError(
                "collector_network_error",
                f"공개 자료 요청 실패: {redact(str(error))}",
                source=urllib.parse.urlsplit(url).netloc,
                details={"url": safe_url, "exception_type": type(error).__name__},
            ) from error


BrowserFallback = Callable[[str, Mapping[str, Any]], bytes]
