from __future__ import annotations

import json
import time
from datetime import date, datetime, timedelta
from typing import Any, Mapping

from .base import CollectorError, HTTPTransport, SEOUL


class NamuhPlugClient:
    """NAMUH PLUG OpenAPI, used only as a same-day supplementary source.

    NH투자증권 publishes it at `api.nhplug.com:8443`; the token is issued with
    the same client-credentials grant the Toss client uses, only under different
    parameter names (`appkey` / `appsecretkey`), and it stays valid a whole day.

    What this house needs and this API does not have: the KOSPI index itself.
    The domestic catalogue covers stocks, derivatives, bonds and gold, and every
    quote endpoint answers about one *listed symbol*; there is no index or
    sector quote anywhere in it. So a NAMUH-only session cannot produce S1, and
    the missing-data policy will refuse the provisional unless another source
    supplies the index. That is a fact about the API, not something to paper
    over with a computed number.
    """

    base_url = "https://api.nhplug.com:8443"
    token_path = "/oauth2/token"
    current_price_path = "/krstock/quote/v1/currentPrice"
    bond_yield_trend_path = "/krbond/quote/v1/yieldTrend"
    #: 국고채권 3년물이 수익률 추이 응답에 실려 오는 이름. 종목코드는 발행분에
    #: 따라 바뀌므로 이름으로 찾는다.
    government_bond_3y_name = "국고채권(3년)"
    #: 시세 계열 TR의 초당 전송 건수 상한이 5건이다. 그보다 촘촘히 보내면
    #: 게이트웨이가 막으므로 요청 간격을 여기서 지킨다.
    requests_per_second = 5

    def __init__(
        self,
        app_key: str,
        app_secret_key: str,
        transport: HTTPTransport | None = None,
        *,
        retry_attempts: int = 3,
        retry_delay: float = 0.5,
        request_interval: float | None = None,
    ) -> None:
        self.app_key = (app_key or "").strip()
        self.app_secret_key = (app_secret_key or "").strip()
        self.transport = transport or HTTPTransport()
        self.retry_attempts = max(1, retry_attempts)
        self.retry_delay = max(0.0, retry_delay)
        self.request_interval = (
            1.0 / self.requests_per_second if request_interval is None else max(0.0, request_interval)
        )
        self._token: str | None = None
        self._token_expires_at: datetime | None = None
        self._last_request_at: float | None = None

    @property
    def is_configured(self) -> bool:
        return bool(self.app_key and self.app_secret_key)

    def access_token(self) -> str:
        if self._token and self._token_expires_at and datetime.now(SEOUL) < self._token_expires_at:
            return self._token
        if not self.is_configured:
            raise CollectorError(
                "collector_api_authorization_required",
                "나무증권 자격증명이 저장되어 있지 않습니다.",
                source="나무증권",
                retryable=False,
            )
        body, _, _ = self._request(
            self.base_url + self.token_path,
            method="POST",
            form={
                "appkey": self.app_key,
                "appsecretkey": self.app_secret_key,
                "grant_type": "client_credentials",
                "scope": "oob",
            },
            authorize=False,
        )
        payload = self._decode(body, endpoint=self.token_path)
        token = payload.get("access_token")
        if not isinstance(token, str) or not token:
            raise CollectorError(
                "collector_api_authorization_required",
                "나무증권이 접근 토큰을 발급하지 않았습니다.",
                source="나무증권",
                retryable=False,
                details={"top_level_keys": list(payload)[:20]},
            )
        # 발급 토큰은 24시간짜리다. 만료 직전에 시작한 요청이 만료된 토큰으로
        # 나가지 않도록 1분 일찍 재발급 대상으로 본다.
        lifetime = payload.get("expires_in")
        seconds = int(lifetime) if isinstance(lifetime, (int, float, str)) and str(lifetime).isdigit() else 86400
        self._token = token
        self._token_expires_at = datetime.now(SEOUL) + timedelta(seconds=max(60, seconds - 60))
        return token

    def post(self, path: str, inputs: Mapping[str, Any]) -> Mapping[str, Any]:
        """`Input_0` 한 덩이를 실어 보내고 응답 본문을 돌려준다."""

        self._wait_for_slot()
        body, _, _ = self._request(
            self.base_url + path, method="POST", json_body={"Input_0": dict(inputs)}
        )
        payload = self._decode(body, endpoint=path)
        self._raise_for_response_code(payload, endpoint=path)
        return payload

    def current_price(self, symbol: str, *, market_cd: str = "KRX") -> Mapping[str, Any]:
        """종목 하나의 현재가 묶음.

        묶음 조회는 이 API에 없다. 종목마다 한 번씩 물어야 하며, 그래서
        모집단 전체를 도는 데 시간이 걸린다.
        """

        payload = self.post(
            self.current_price_path, {"market_cd": market_cd, "iem_cd": symbol}
        )
        block = payload.get("Output_0")
        if not isinstance(block, Mapping):
            raise CollectorError(
                "collector_schema_changed",
                "나무증권 현재가 응답에 Output_0 객체가 없습니다.",
                source="나무증권",
                details={"endpoint": self.current_price_path, "top_level_keys": list(payload)[:20]},
            )
        return block

    def government_bond_yields(self, target_date: date) -> list[Mapping[str, Any]]:
        """조회일자의 국고채 수익률 추이 행들."""

        payload = self.post(
            self.bond_yield_trend_path, {"bsop_date": target_date.strftime("%Y%m%d")}
        )
        block = payload.get("Output_0")
        # 가이드는 Output_0을 객체로 적어 두었지만 실제 응답은 배열이다. 둘 다 받는다.
        if isinstance(block, Mapping):
            return [block]
        if isinstance(block, list):
            return [row for row in block if isinstance(row, Mapping)]
        raise CollectorError(
            "collector_schema_changed",
            "나무증권 수익률 추이 응답에 Output_0이 없습니다.",
            source="나무증권",
            details={"endpoint": self.bond_yield_trend_path, "top_level_keys": list(payload)[:20]},
        )

    def _wait_for_slot(self) -> None:
        if not self.request_interval:
            return
        if self._last_request_at is not None:
            remaining = self.request_interval - (time.monotonic() - self._last_request_at)
            if remaining > 0:
                time.sleep(remaining)
        self._last_request_at = time.monotonic()

    def _request(
        self,
        url: str,
        *,
        method: str = "GET",
        form: Mapping[str, Any] | None = None,
        json_body: Mapping[str, Any] | None = None,
        authorize: bool = True,
    ) -> tuple[bytes, Mapping[str, str], str]:
        headers = {"Accept": "application/json"}
        # 게이트웨이는 Content-Type을 글자 그대로 대조한다. 기본값에 붙는
        # `; charset=UTF-8`이 있으면 본문을 보기도 전에 HTTP 403
        # IGW40050("Content-Type이 유효하지 않습니다")로 끊어, 자격증명이
        # 멀쩡한데도 승인 문제처럼 보였다. 파라미터 없이 보낸다.
        if form is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        if authorize:
            headers["Authorization"] = f"Bearer {self.access_token()}"
        for attempt in range(1, self.retry_attempts + 1):
            try:
                return self.transport.request(url, method=method, form=form, json_body=json_body, headers=headers)
            except CollectorError as error:
                status = error.details.get("http_status")
                if status in {400, 401, 403}:
                    message = {
                        400: "나무증권이 요청을 처리하지 못했습니다(HTTP 400). 대상일과 요청 규격을 확인하세요.",
                        401: "나무증권이 자격증명을 인정하지 않았습니다(HTTP 401). 저장된 AppKey와 AppSecretKey를 다시 확인하세요.",
                        403: "나무증권이 접근을 거부했습니다(HTTP 403).",
                    }[status]
                    reason = self._server_reason(error)
                    if reason:
                        message = f"{message} 사유: {reason}"
                    elif status == 403:
                        message = f"{message} API 사용 신청과 승인 상태를 확인하세요."
                    self._token = None
                    raise CollectorError(
                        "collector_api_authorization_required",
                        message,
                        source="나무증권",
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
        raise CollectorError("collector_network_error", "나무증권 요청을 반복 실패했습니다.", source="나무증권")

    def _raise_for_response_code(self, payload: Mapping[str, Any], *, endpoint: str) -> None:
        """게이트웨이는 거절도 HTTP 200에 `rsp_cd`로 실어 보낸다.

        본문을 읽지 않으면 실패가 '값 없음'으로 조용히 흘러가 결측이 된다.
        """

        code = str(payload.get("rsp_cd") or "").strip()
        if not code or code == "00000":
            return
        message = str(payload.get("rsp_msg") or "").strip() or "사유가 응답에 없습니다."
        raise CollectorError(
            "stale_source",
            f"나무증권이 조회를 거절했습니다({code}): {message}",
            source="나무증권",
            details={"endpoint": endpoint, "rsp_cd": code},
        )

    @staticmethod
    def _server_reason(error: CollectorError) -> str:
        """오류 응답에 담긴 나무증권의 설명. 읽어낼 것이 없으면 빈 문자열."""

        body = str(error.details.get("response_body") or "").strip()
        if not body:
            return ""
        try:
            payload = json.loads(body)
        except json.JSONDecodeError:
            return body[:200]
        if not isinstance(payload, Mapping):
            return body[:200]
        nested = payload.get("error")
        if isinstance(nested, Mapping):
            payload = nested
        parts = [
            str(payload.get(key, "")).strip()
            for key in ("error_description", "rsp_msg", "message", "error", "rsp_cd", "code")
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
                "나무증권이 JSON이 아닌 응답을 반환했습니다.",
                source="나무증권",
                details={"endpoint": endpoint},
            ) from error
        if not isinstance(parsed, Mapping):
            raise CollectorError(
                "collector_schema_changed",
                "나무증권 응답 최상위 형식이 변경되었습니다.",
                source="나무증권",
                details={"endpoint": endpoint},
            )
        return parsed
