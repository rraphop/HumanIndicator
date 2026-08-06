from __future__ import annotations

import json
import os
import gzip
import tempfile
import time
import urllib.parse
from collections import OrderedDict, deque
from datetime import date, timedelta
from pathlib import Path
from typing import Any, Mapping

from .base import BrowserFallback, CollectorError, HTTPTransport, csv_rows, json_rows


class KRXDataClient:
    base_url = "https://data.krx.co.kr"
    json_endpoint = base_url + "/comm/bldAttendant/getJsonData.cmd"
    otp_endpoint = base_url + "/comm/fileDn/GenerateOTP/generate.cmd"
    csv_endpoint = base_url + "/comm/fileDn/download_csv/download.cmd"
    referer = base_url + "/contents/MDC/MAIN/main/index.cmd"
    open_api_base_url = "https://data-dbg.krx.co.kr/svc/apis"
    open_api_endpoints = {
        "dbms/MDC/STAT/standard/MDCSTAT00301": "idx/kospi_dd_trd",
        "dbms/MDC/STAT/standard/MDCSTAT01901": "sto/stk_isu_base_info",
        "dbms/MDC/STAT/standard/MDCSTAT01501": "sto/stk_bydd_trd",
        "dbms/MDC/STAT/standard/MDCSTAT12501": "drv/opt_bydd_trd",
        "dbms/MDC/STAT/standard/MDCSTAT01201": "idx/drvprod_dd_trd",
        "dbms/MDC/STAT/standard/MDCSTAT00801": "idx/bon_dd_trd",
    }
    open_api_services = (
        ("idx/kospi_dd_trd", "KOSPI 시리즈 일별시세정보 (KRX 시리즈 아님)"),
        ("sto/stk_isu_base_info", "유가증권 종목기본정보"),
        ("sto/stk_bydd_trd", "유가증권 일별매매정보"),
        ("drv/opt_bydd_trd", "옵션 일별매매정보 (주식옵션外)"),
        ("idx/drvprod_dd_trd", "파생상품지수 시세정보"),
        ("idx/bon_dd_trd", "채권지수 시세정보"),
    )
    stock_designation_dataset = "dbms/MDC/STAT/standard/MDCSTAT02001"
    stock_history_dataset = "dbms/MDC/STAT/standard/MDCSTAT01701"

    def __init__(
        self,
        transport: HTTPTransport | None = None,
        browser_fallback: BrowserFallback | None = None,
        open_api_auth_key: str | None = None,
        cache_directory: Path | None = None,
        retry_attempts: int = 3,
        retry_delay: float = 0.5,
    ) -> None:
        self.transport = transport or HTTPTransport()
        self.browser_fallback = browser_fallback
        self.open_api_auth_key = (open_api_auth_key or os.environ.get("KRX_OPEN_API_AUTH_KEY", "")).strip()
        self.cache_directory = Path(cache_directory) if cache_directory is not None else None
        self.retry_attempts = max(1, retry_attempts)
        self.retry_delay = max(0.0, retry_delay)
        self._memory_cache_limit = 32
        self._stock_index_cache_limit = 430
        self._empty_disk_cache_ttl_seconds = 10 * 60
        self._open_api_cache: OrderedDict[
            tuple[str, str], tuple[list[Mapping[str, Any]], Mapping[str, Any]]
        ] = OrderedDict()
        self._open_api_stock_index: OrderedDict[str, dict[str, Mapping[str, Any]]] = OrderedDict()
        self._open_api_stock_history: dict[str, deque[tuple[date, Mapping[str, Any]]]] = {}
        self._open_api_stock_history_start: date | None = None
        self._open_api_stock_history_end: date | None = None
        self._isin_to_short_code: dict[str, str] = {}

    @property
    def uses_open_api(self) -> bool:
        return bool(self.open_api_auth_key)

    @property
    def headers(self) -> dict[str, str]:
        headers = {"Referer": self.referer, "Origin": self.base_url}
        cookie = os.environ.get("KRX_COOKIE", "").strip()
        if cookie:
            headers["Cookie"] = cookie
        return headers

    def fetch_json(self, dataset: str, params: Mapping[str, Any]) -> Mapping[str, Any]:
        payload = {"bld": dataset, "locale": "ko_KR", "csvxls_isNo": "false", **params}
        body, headers, final_url = self.transport.request(
            self.json_endpoint, method="POST", form=payload, headers=self.headers
        )
        self._detect_block(body, headers, final_url)
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError as error:
            raise CollectorError(
                "collector_schema_changed",
                "KRX 내부 조회가 JSON이 아닌 형식으로 변경되었습니다.",
                source="KRX",
                details={"dataset": dataset, "content_type": headers.get("Content-Type", "")},
            ) from error
        if not isinstance(parsed, Mapping):
            raise CollectorError(
                "collector_schema_changed", "KRX JSON 최상위 형식이 변경되었습니다.", source="KRX"
            )
        return parsed

    def download_csv(self, dataset: str, params: Mapping[str, Any]) -> list[dict[str, str]]:
        payload = {
            "locale": "ko_KR",
            "name": "fileDown",
            "url": dataset,
            "csvxls_isNo": "false",
            **params,
        }
        try:
            otp, headers, final_url = self.transport.request(
                self.otp_endpoint, method="POST", form=payload, headers=self.headers
            )
            self._detect_block(otp, headers, final_url)
            code = otp.decode("utf-8").strip()
            if not code or code.startswith("<"):
                raise CollectorError(
                    "collector_schema_changed", "KRX CSV OTP 형식이 변경되었습니다.", source="KRX"
                )
            body, download_headers, download_url = self.transport.request(
                self.csv_endpoint,
                method="POST",
                form={"code": code},
                headers=self.headers,
            )
            self._detect_block(body, download_headers, download_url)
            return csv_rows(body, source="KRX")
        except CollectorError as error:
            if error.code not in {"collector_auth_required", "collector_access_blocked"}:
                raise
            if self.browser_fallback is None:
                raise
            return csv_rows(self.browser_fallback(dataset, params), source="KRX")

    def fetch_rows(
        self, dataset: str, params: Mapping[str, Any]
    ) -> tuple[list[Mapping[str, Any]], Mapping[str, Any]]:
        """Use KRX's download route first, then its structured JSON route.

        The second return value is retained in the daily source snapshot.  If
        both official routes fail, the final error includes both failures and
        no caller receives a substitute value.
        """

        if self.uses_open_api:
            return self._fetch_open_api_rows(dataset, params)

        csv_failure: CollectorError | None = None
        try:
            rows = self.download_csv(dataset, params)
            return rows, {"method": "csv_download", "dataset": dataset, "rows": rows}
        except CollectorError as error:
            csv_failure = error
        try:
            payload = self.fetch_json(dataset, params)
            rows = json_rows(payload, source="KRX")
            return rows, {"method": "internal_json_post", "dataset": dataset, "response": payload}
        except CollectorError as json_failure:
            primary_failure = json_failure
            if (
                csv_failure is not None
                and csv_failure.code in {"collector_auth_required", "collector_access_blocked"}
                and json_failure.code == "collector_network_error"
            ):
                primary_failure = csv_failure
            details = dict(primary_failure.details)
            details["csv_failure"] = csv_failure.as_dict() if csv_failure else None
            details["json_failure"] = json_failure.as_dict()
            raise CollectorError(
                primary_failure.code,
                str(primary_failure),
                source="KRX",
                retryable=(csv_failure.retryable or json_failure.retryable) if csv_failure else json_failure.retryable,
                details=details,
            ) from json_failure

    def _fetch_open_api_rows(
        self, dataset: str, params: Mapping[str, Any]
    ) -> tuple[list[Mapping[str, Any]], Mapping[str, Any]]:
        if dataset == self.stock_history_dataset:
            return self._fetch_open_api_stock_history(params)

        compact = self._compact_date(
            params.get("basDd") or params.get("trdDd") or params.get("endDd") or params.get("strtDd")
        )
        if dataset == self.stock_designation_dataset:
            rows, _ = self._request_open_api("sto/stk_bydd_trd", compact)
            designations = []
            for row in rows:
                code = str(self._first_present(row, "ISU_CD", "ISU_SRT_CD") or "").strip()
                if not code:
                    continue
                section = str(self._first_present(row, "SECT_TP_NM") or "")
                close = self._first_present(row, "TDD_CLSPRC")
                designations.append({
                    "ISU_SRT_CD": code,
                    "ADMISU_YN": "Y" if "관리" in section else "N",
                    "TRD_STOP_YN": "Y" if close in (None, "", "-") else "N",
                })
            return designations, {
                "method": "krx_open_api_derived",
                "endpoint": "sto/stk_bydd_trd",
                "row_count": len(designations),
                "note": "Open API 소속부와 종가 유무로 관리·정지 여부를 판별",
            }

        endpoint = self.open_api_endpoints.get(dataset)
        if endpoint is None:
            raise CollectorError(
                "collector_schema_changed",
                f"KRX Open API 연결 정보가 없는 원자료입니다: {dataset}",
                source="KRX Open API",
                retryable=False,
            )
        rows, payload = self._request_open_api(endpoint, compact)
        if dataset.endswith("MDCSTAT01901"):
            for row in rows:
                isin = str(self._first_present(row, "ISU_CD") or "").strip()
                short_code = str(self._first_present(row, "ISU_SRT_CD") or "").strip()
                if isin and short_code:
                    self._isin_to_short_code[isin] = short_code
        return rows, payload

    def _request_open_api(
        self,
        endpoint: str,
        compact: str,
        *,
        allow_empty: bool = False,
        bypass_cache: bool = False,
    ) -> tuple[list[Mapping[str, Any]], Mapping[str, Any]]:
        cache_key = (endpoint, compact)
        cached = None
        if not bypass_cache:
            cached = self._open_api_cache.get(cache_key)
            if cached is not None:
                self._open_api_cache.move_to_end(cache_key)
            else:
                cached = self._load_open_api_disk_cache(endpoint, compact)
        if cached is None:
            url = f"{self.open_api_base_url}/{endpoint}?{urllib.parse.urlencode({'basDd': compact})}"
            for attempt in range(1, self.retry_attempts + 1):
                try:
                    body, response_headers, final_url = self.transport.request(
                        url,
                        headers={"AUTH_KEY": self.open_api_auth_key, "Accept": "application/json"},
                    )
                    break
                except CollectorError as error:
                    status = error.details.get("http_status")
                    if status in {400, 401, 403}:
                        message = {
                            400: "KRX Open API가 요청을 처리하지 못했습니다(HTTP 400). 대상일, API 종류, 요청 규격을 확인하세요.",
                            401: "KRX Open API가 인증키를 인정하지 않았습니다(HTTP 401). 저장된 인증키를 다시 확인하세요.",
                            403: "KRX Open API가 접근을 거부했습니다(HTTP 403). 승인이 완료됐다면 인증키가 승인 계정에서 발급된 키인지 확인하세요.",
                        }[status]
                        raise CollectorError(
                            "collector_api_authorization_required",
                            message,
                            source="KRX Open API",
                            retryable=False,
                            details={"endpoint": endpoint, "http_status": status},
                        ) from error
                    retryable_status = status is None or status in {408, 429} or (isinstance(status, int) and status >= 500)
                    if error.code != "collector_network_error" or not retryable_status or attempt >= self.retry_attempts:
                        raise
                    if self.retry_delay:
                        time.sleep(self.retry_delay * (2 ** (attempt - 1)))
            try:
                parsed = json.loads(body)
            except json.JSONDecodeError as error:
                raise CollectorError(
                    "collector_schema_changed",
                    "KRX Open API가 JSON이 아닌 응답을 반환했습니다.",
                    source="KRX Open API",
                    details={"endpoint": endpoint, "content_type": response_headers.get("Content-Type", "")},
                ) from error
            if not isinstance(parsed, Mapping):
                raise CollectorError(
                    "collector_schema_changed",
                    "KRX Open API 응답 최상위 형식이 변경되었습니다.",
                    source="KRX Open API",
                    details={"endpoint": endpoint},
                )
            raw_rows = parsed.get("OutBlock_1")
            if not isinstance(raw_rows, list) or not all(isinstance(row, Mapping) for row in raw_rows):
                message = str(parsed.get("message") or parsed.get("msg") or parsed.get("error") or "")
                code = "collector_api_authorization_required" if any(token in message.casefold() for token in ("인증", "auth", "승인", "key")) else "collector_schema_changed"
                raise CollectorError(
                    code,
                    message or "KRX Open API 응답에 OutBlock_1 행 배열이 없습니다.",
                    source="KRX Open API",
                    retryable=code != "collector_api_authorization_required",
                    details={"endpoint": endpoint, "top_level_keys": list(parsed)[:20]},
                )
            rows = list(raw_rows)
            payload = {
                "method": "krx_open_api",
                "endpoint": final_url.split("?", 1)[0],
                "date": compact,
                "row_count": len(rows),
            }
            cached = (rows, payload)
            if not bypass_cache:
                self._remember_open_api_rows(cache_key, cached)
                self._write_open_api_disk_cache(endpoint, compact, rows)
        rows, payload = cached
        if not rows and not allow_empty:
            raise CollectorError(
                "stale_source",
                f"KRX Open API에 {compact} 원자료가 아직 없습니다. Open API는 일반적으로 기준일 다음 날 자료를 제공합니다.",
                source="KRX Open API",
                details={"endpoint": endpoint, "date": compact},
            )
        return list(rows), payload

    def check_open_api_services(self, target_date: date) -> Mapping[str, Any]:
        """Call all approved Open API services without accepting cached data."""

        compact = target_date.strftime("%Y%m%d")
        services: list[Mapping[str, Any]] = []
        if not self.uses_open_api:
            for endpoint, name in self.open_api_services:
                services.append({
                    "id": endpoint,
                    "name": name,
                    "status": "failed",
                    "row_count": 0,
                    "message": "저장된 KRX Open API 인증키가 없습니다.",
                })
            return {
                "date": target_date.isoformat(),
                "status": "missing_key",
                "services": services,
            }

        for endpoint, name in self.open_api_services:
            try:
                rows, _ = self._request_open_api(
                    endpoint,
                    compact,
                    allow_empty=True,
                    bypass_cache=True,
                )
            except CollectorError as error:
                details = dict(error.details)
                services.append({
                    "id": endpoint,
                    "name": name,
                    "status": "failed",
                    "row_count": 0,
                    "message": str(error),
                    "code": error.code,
                    "http_status": details.get("http_status"),
                })
            else:
                row_count = len(rows)
                message = "연결됨" if row_count == 0 else f"연결됨 · {row_count:,}행 응답"
                services.append({
                    "id": endpoint,
                    "name": name,
                    "status": "connected",
                    "row_count": row_count,
                    "message": message,
                })

        connected = sum(service["status"] == "connected" for service in services)
        return {
            "date": target_date.isoformat(),
            "status": "connected" if connected == len(services) else "partial",
            "connected_count": connected,
            "services": services,
        }

    def _fetch_open_api_stock_history(
        self, params: Mapping[str, Any]
    ) -> tuple[list[Mapping[str, Any]], Mapping[str, Any]]:
        start = date.fromisoformat(self._compact_date(params.get("strtDd"), iso=True))
        end = date.fromisoformat(self._compact_date(params.get("endDd"), iso=True))
        self._prepare_open_api_stock_history(start, end)
        requested_code = str(params.get("isuCd") or "").strip()
        short_code = self._isin_to_short_code.get(requested_code, requested_code)
        if len(short_code) > 6 and short_code.startswith("KR"):
            short_code = short_code[3:9]
        matches = [
            row for row_date, row in self._open_api_stock_history.get(short_code, ())
            if start <= row_date <= end
        ]
        return matches, {
            "method": "krx_open_api_history",
            "endpoint": f"{self.open_api_base_url}/sto/stk_bydd_trd",
            "requested_start": start.isoformat(),
            "requested_end": end.isoformat(),
            "requested_calendar_days": (end - start).days + 1,
            "matching_rows": len(matches),
        }

    def _prepare_open_api_stock_history(self, start: date, end: date) -> None:
        """Build one rolling all-stock window instead of rescanning it per stock.

        KRX exposes stock history as one all-stock file per day. A daily
        calculation asks for the same 420-calendar-day window roughly 800
        times, once per listed stock. Keeping the shared window turns that
        repeated 800 x 420 scan into one scan plus constant-time stock lookups.
        """

        cached_start = self._open_api_stock_history_start
        cached_end = self._open_api_stock_history_end
        must_rebuild = (
            cached_start is None
            or cached_end is None
            or start < cached_start
            or end < cached_end
            or start > cached_end + timedelta(days=1)
        )
        if must_rebuild:
            self._open_api_stock_history.clear()
            current = start
        else:
            current = max(start, cached_end + timedelta(days=1))

        while current <= end:
            index = self._open_api_stock_day_index(current)
            for code, row in index.items():
                self._open_api_stock_history.setdefault(code, deque()).append((current, row))
            current += timedelta(days=1)

        if cached_start != start or must_rebuild:
            for code, history in list(self._open_api_stock_history.items()):
                while history and history[0][0] < start:
                    history.popleft()
                if not history:
                    del self._open_api_stock_history[code]

        self._open_api_stock_history_start = start
        self._open_api_stock_history_end = end

    def _open_api_stock_day_index(self, day: date) -> dict[str, Mapping[str, Any]]:
        compact = day.strftime("%Y%m%d")
        index = self._open_api_stock_index.get(compact)
        if index is not None:
            self._open_api_stock_index.move_to_end(compact)
            return index

        rows, _ = self._request_open_api("sto/stk_bydd_trd", compact, allow_empty=True)
        index = {}
        for row in rows:
            code = str(self._first_present(row, "ISU_CD", "ISU_SRT_CD") or "").strip()
            if code:
                index[code] = {
                    "BAS_DD": self._first_present(row, "BAS_DD", "TRD_DD"),
                    "ISU_CD": code,
                    "TDD_CLSPRC": self._first_present(row, "TDD_CLSPRC"),
                    "CMPPREVDD_PRC": self._first_present(row, "CMPPREVDD_PRC"),
                }
        self._open_api_cache.pop(("sto/stk_bydd_trd", compact), None)
        self._open_api_stock_index[compact] = index
        self._open_api_stock_index.move_to_end(compact)
        while len(self._open_api_stock_index) > self._stock_index_cache_limit:
            self._open_api_stock_index.popitem(last=False)
        return index

    def _remember_open_api_rows(
        self,
        key: tuple[str, str],
        value: tuple[list[Mapping[str, Any]], Mapping[str, Any]],
    ) -> None:
        self._open_api_cache[key] = value
        self._open_api_cache.move_to_end(key)
        while len(self._open_api_cache) > self._memory_cache_limit:
            self._open_api_cache.popitem(last=False)

    def _disk_cache_path(self, endpoint: str, compact: str) -> Path | None:
        disk_cached_endpoints = {"sto/stk_bydd_trd", "idx/kospi_dd_trd"}
        if self.cache_directory is None or endpoint not in disk_cached_endpoints:
            return None
        return self.cache_directory / endpoint.replace("/", "__") / f"{compact}.json.gz"

    def _load_open_api_disk_cache(
        self, endpoint: str, compact: str
    ) -> tuple[list[Mapping[str, Any]], Mapping[str, Any]] | None:
        path = self._disk_cache_path(endpoint, compact)
        if path is None or not path.exists():
            return None
        try:
            with gzip.open(path, "rt", encoding="utf-8") as handle:
                value = json.load(handle)
            rows = value.get("rows") if isinstance(value, Mapping) else None
            if not isinstance(rows, list) or not all(isinstance(row, Mapping) for row in rows):
                return None
            if not rows:
                age = max(0.0, time.time() - path.stat().st_mtime)
                if age >= self._empty_disk_cache_ttl_seconds:
                    path.unlink(missing_ok=True)
                    return None
        except (OSError, json.JSONDecodeError):
            return None
        payload = {
            "method": "krx_open_api_disk_cache",
            "endpoint": f"{self.open_api_base_url}/{endpoint}",
            "date": compact,
            "row_count": len(rows),
        }
        cached = (list(rows), payload)
        self._remember_open_api_rows((endpoint, compact), cached)
        return cached

    def _write_open_api_disk_cache(
        self, endpoint: str, compact: str, rows: list[Mapping[str, Any]]
    ) -> None:
        path = self._disk_cache_path(endpoint, compact)
        if path is None:
            return
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary_path: Path | None = None
        try:
            with tempfile.NamedTemporaryFile(
                dir=path.parent,
                prefix=f".{compact}.",
                suffix=".tmp",
                delete=False,
            ) as temporary:
                temporary_path = Path(temporary.name)
            with gzip.open(temporary_path, "wt", encoding="utf-8") as handle:
                json.dump({"rows": rows}, handle, ensure_ascii=False, separators=(",", ":"))
            os.chmod(temporary_path, 0o600)
            os.replace(temporary_path, path)
        except OSError:
            if temporary_path is not None:
                temporary_path.unlink(missing_ok=True)

    @staticmethod
    def _compact_date(value: Any, *, iso: bool = False) -> str:
        digits = "".join(character for character in str(value or "") if character.isdigit())
        if len(digits) != 8:
            raise CollectorError(
                "collector_schema_changed", f"KRX Open API 기준일자를 확인할 수 없습니다: {value!r}", source="KRX Open API"
            )
        return f"{digits[:4]}-{digits[4:6]}-{digits[6:]}" if iso else digits

    @staticmethod
    def _first_present(row: Mapping[str, Any], *keys: str) -> Any:
        for key in keys:
            value = row.get(key)
            if value not in (None, "", "-"):
                return value
        return None

    @staticmethod
    def _detect_block(body: bytes, headers: Mapping[str, str], final_url: str) -> None:
        prefix = body[:20_000].decode("utf-8", errors="ignore").casefold()
        lowered_url = final_url.casefold()
        if "logout" in prefix or "mdccoms001" in lowered_url or "로그인" in prefix:
            raise CollectorError(
                "collector_auth_required",
                "KRX가 로그인을 요구합니다. 로그인된 Playwright 세션이 없으면 수집하지 않습니다.",
                source="KRX",
            )
        if "captcha" in prefix or "캡차" in prefix or "접근이 차단" in prefix:
            raise CollectorError(
                "collector_access_blocked",
                "KRX 캡차 또는 접근 차단이 감지되었습니다.",
                source="KRX",
                retryable=False,
            )
        content_type = headers.get("Content-Type", "").casefold()
        if "text/html" in content_type and ("<html" in prefix or "<!doctype" in prefix):
            raise CollectorError(
                "collector_schema_changed",
                "KRX 구조화 요청이 HTML 페이지로 변경되었습니다.",
                source="KRX",
                details={"final_url": final_url},
            )
