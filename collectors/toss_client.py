from __future__ import annotations

import json
import time
from datetime import date, datetime, timedelta
from typing import Any, Mapping, Sequence

from .base import CollectorError, HTTPTransport, SEOUL


class TossOpenAPIClient:
    """Toss Securities Open API, used only as a same-day supplementary source.

    KRX publishes the confirmed figures a session later, so everything this
    client returns is provisional by construction. It never produces a value the
    exchange has already confirmed, and it cannot supply option turnover, VKOSPI
    or the treasury total-return index at all -- those endpoints do not exist.
    """

    base_url = "https://openapi.tossinvest.com"
    token_path = "/oauth2/token"
    #: The market-indicator group accepts only these eight symbols; anything else
    #: is rejected by the service with `unsupported-symbol`. Bond symbols carry a
    #: yield in percent, and support daily candles only.
    index_symbols = ("KOSPI", "KOSDAQ")
    bond_symbols = ("KR_BOND_2Y", "KR_BOND_3Y", "KR_BOND_5Y", "KR_BOND_10Y", "KR_BOND_20Y", "KR_BOND_30Y")
    indicator_symbols = index_symbols + bond_symbols
    #: 조회 계열 엔드포인트가 한 번에 받는 심볼 수 상한.
    symbols_per_request = 200

    def __init__(
        self,
        client_id: str,
        client_secret: str,
        transport: HTTPTransport | None = None,
        *,
        retry_attempts: int = 3,
        retry_delay: float = 0.5,
    ) -> None:
        self.client_id = (client_id or "").strip()
        self.client_secret = (client_secret or "").strip()
        self.transport = transport or HTTPTransport()
        self.retry_attempts = max(1, retry_attempts)
        self.retry_delay = max(0.0, retry_delay)
        self._token: str | None = None
        self._token_expires_at: datetime | None = None

    @property
    def is_configured(self) -> bool:
        return bool(self.client_id and self.client_secret)

    def access_token(self) -> str:
        if self._token and self._token_expires_at and datetime.now(SEOUL) < self._token_expires_at:
            return self._token
        if not self.is_configured:
            raise CollectorError(
                "collector_api_authorization_required",
                "토스증권 자격증명이 저장되어 있지 않습니다.",
                source="토스증권",
                retryable=False,
            )
        body, _, _ = self._request(
            self.base_url + self.token_path,
            method="POST",
            form={
                "grant_type": "client_credentials",
                "client_id": self.client_id,
                "client_secret": self.client_secret,
            },
            authorize=False,
        )
        payload = self._decode(body, endpoint=self.token_path)
        token = payload.get("access_token")
        if not isinstance(token, str) or not token:
            raise CollectorError(
                "collector_api_authorization_required",
                "토스증권이 접근 토큰을 발급하지 않았습니다.",
                source="토스증권",
                retryable=False,
                details={"top_level_keys": list(payload)[:20]},
            )
        # Renew a minute early so a request never starts on an expiring token.
        lifetime = payload.get("expires_in")
        seconds = int(lifetime) if isinstance(lifetime, (int, float, str)) and str(lifetime).isdigit() else 1800
        self._token = token
        self._token_expires_at = datetime.now(SEOUL) + timedelta(seconds=max(60, seconds - 60))
        return token

    def get(self, path: str, params: Mapping[str, Any] | None = None) -> Mapping[str, Any]:
        query = ""
        if params:
            import urllib.parse

            query = "?" + urllib.parse.urlencode(
                {key: value for key, value in params.items() if value is not None}
            )
        body, _, _ = self._request(self.base_url + path + query)
        return self._decode(body, endpoint=path)

    def index_candles(self, symbol: str, *, count: int = 200, before: str | None = None) -> list[Mapping[str, Any]]:
        if symbol not in self.index_symbols:
            raise CollectorError(
                "collector_schema_changed",
                f"토스증권 지수 조회가 지원하지 않는 심볼입니다: {symbol}",
                source="토스증권",
                retryable=False,
            )
        payload = self.get(
            f"/api/v1/market-indicators/{symbol}/candles",
            {"interval": "1d", "count": count, "before": before},
        )
        return self._rows(payload, endpoint="market-indicators/candles")

    def index_price(self, symbol: str) -> Mapping[str, Any]:
        if symbol not in self.indicator_symbols:
            raise CollectorError(
                "collector_schema_changed",
                f"토스증권 시장지표가 지원하지 않는 심볼입니다: {symbol}",
                source="토스증권",
                retryable=False,
            )
        payload = self.get("/api/v1/market-indicators/prices", {"symbols": symbol})
        rows = self._rows(payload, endpoint="market-indicators/prices")
        match = next((row for row in rows if str(row.get("symbol", "")).upper() == symbol), None)
        if match is None:
            raise CollectorError(
                "stale_source",
                f"토스증권이 {symbol} 현재 값을 반환하지 않았습니다.",
                source="토스증권",
            )
        return match

    def stocks(self, symbols: Sequence[str]) -> list[Mapping[str, Any]]:
        """종목 기본 정보. 심볼을 받는 조회이지 전 종목 열거가 아니다.

        전 종목을 돌려주는 창구는 이 API에 없다. 파라미터 없이 부르면 400
        `invalid-request`가 오며, 예전에는 그것을 전 종목 목록으로 기대해
        증권사 경로 전체가 첫 요청에서 무너졌다.
        """

        return self._chunked("/api/v1/stocks", symbols, endpoint="stocks")

    def _chunked(self, path: str, symbols: Sequence[str], *, endpoint: str) -> list[Mapping[str, Any]]:
        collected: list[Mapping[str, Any]] = []
        for start in range(0, len(symbols), self.symbols_per_request):
            chunk = symbols[start:start + self.symbols_per_request]
            if not chunk:
                continue
            collected.extend(self._rows(self.get(path, {"symbols": ",".join(chunk)}), endpoint=endpoint))
        return collected

    def candles(self, symbol: str, *, count: int = 200, before: str | None = None) -> list[Mapping[str, Any]]:
        payload = self.get(
            "/api/v1/candles",
            {"symbol": symbol, "interval": "1d", "count": count, "before": before, "adjusted": "true"},
        )
        return self._rows(payload, endpoint="candles")

    def prices(self, symbols: Sequence[str]) -> list[Mapping[str, Any]]:
        """Latest price for up to 200 symbols per call, as the service allows."""

        return self._chunked("/api/v1/prices", symbols, endpoint="prices")

    def _request(
        self,
        url: str,
        *,
        method: str = "GET",
        form: Mapping[str, Any] | None = None,
        authorize: bool = True,
    ) -> tuple[bytes, Mapping[str, str], str]:
        headers = {"Accept": "application/json"}
        if authorize:
            headers["Authorization"] = f"Bearer {self.access_token()}"
        for attempt in range(1, self.retry_attempts + 1):
            try:
                return self.transport.request(url, method=method, form=form, headers=headers)
            except CollectorError as error:
                status = error.details.get("http_status")
                if status in {400, 401, 403}:
                    message = {
                        400: "토스증권이 요청을 처리하지 못했습니다(HTTP 400). 대상일과 요청 규격을 확인하세요.",
                        401: "토스증권이 자격증명을 인정하지 않았습니다(HTTP 401). 저장된 값을 다시 확인하세요.",
                        403: "토스증권이 접근을 거부했습니다(HTTP 403).",
                    }[status]
                    # 서버가 사유를 적어 보냈으면 그것이 우리 추측보다 언제나 낫다.
                    # `IP address not allowed`가 미리 적어 둔 "승인 상태를 확인하세요"에
                    # 덮이는 바람에, 실제로는 허용 IP 미등록이던 것을 승인 문제로
                    # 오래 오해했다.
                    reason = self._server_reason(error)
                    if reason:
                        message = f"{message} 사유: {reason}"
                    elif status == 403:
                        message = f"{message} 허용 IP 등록과 API 사용 승인 상태를 확인하세요."
                    # A rejected token must not be reused on the next call.
                    self._token = None
                    raise CollectorError(
                        "collector_api_authorization_required",
                        message,
                        source="토스증권",
                        retryable=False,
                        details={
                            "http_status": status,
                            "url": url.split("?", 1)[0],
                            "server_reason": reason,
                        },
                    ) from error
                retryable = status is None or status in {408, 429} or (isinstance(status, int) and status >= 500)
                if error.code != "collector_network_error" or not retryable or attempt >= self.retry_attempts:
                    raise
                if self.retry_delay:
                    time.sleep(self.retry_delay * (2 ** (attempt - 1)))
        raise CollectorError("collector_network_error", "토스증권 요청을 반복 실패했습니다.", source="토스증권")

    @staticmethod
    def _server_reason(error: CollectorError) -> str:
        """오류 응답에 담긴 토스의 설명. 읽어낼 것이 없으면 빈 문자열.

        토스는 OAuth2 표준 형식(`error` / `error_description`)으로 사유를 적어
        보낸다. 진단에 쓰는 값이므로 형식이 달라져도 예외로 번지지 않게 한다.
        """

        body = str(error.details.get("response_body") or "").strip()
        if not body:
            return ""
        try:
            payload = json.loads(body)
        except json.JSONDecodeError:
            return body[:200]
        if not isinstance(payload, Mapping):
            return body[:200]
        # 표준 OAuth2 응답과 BFF 공통 envelope 두 가지를 모두 본다.
        nested = payload.get("error")
        if isinstance(nested, Mapping):
            payload = nested
        parts = [
            str(payload.get(key, "")).strip()
            for key in ("error_description", "message", "error", "code")
        ]
        unique = [part for index, part in enumerate(parts) if part and part not in parts[:index]]
        return " / ".join(unique)[:200]

    @staticmethod
    def _decode(body: bytes, *, endpoint: str) -> Mapping[str, Any]:
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError as error:
            raise CollectorError(
                "collector_schema_changed",
                "토스증권이 JSON이 아닌 응답을 반환했습니다.",
                source="토스증권",
                details={"endpoint": endpoint},
            ) from error
        if not isinstance(parsed, Mapping):
            raise CollectorError(
                "collector_schema_changed",
                "토스증권 응답 최상위 형식이 변경되었습니다.",
                source="토스증권",
                details={"endpoint": endpoint},
            )
        return parsed

    @staticmethod
    def _rows(payload: Mapping[str, Any], *, endpoint: str) -> list[Mapping[str, Any]]:
        for key in ("result", "data", "items", "candles", "prices", "stocks"):
            value = payload.get(key)
            if isinstance(value, list):
                return [row for row in value if isinstance(row, Mapping)]
            if isinstance(value, Mapping):
                for nested in ("items", "candles", "prices", "stocks", "list"):
                    inner = value.get(nested)
                    if isinstance(inner, list):
                        return [row for row in inner if isinstance(row, Mapping)]
        raise CollectorError(
            "collector_schema_changed",
            "토스증권 응답에서 행 배열을 찾지 못했습니다.",
            source="토스증권",
            details={"endpoint": endpoint, "top_level_keys": list(payload)[:20]},
        )


def parse_iso_date(value: Any) -> date | None:
    text = str(value or "").strip()
    if not text:
        return None
    try:
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        if "T" in text:
            return datetime.fromisoformat(text).astimezone(SEOUL).date()
        return date.fromisoformat(text[:10])
    except ValueError:
        return None
