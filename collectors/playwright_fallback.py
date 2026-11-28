from __future__ import annotations

import os
from pathlib import Path
from typing import Any, Mapping

from .base import CollectorError


class KRXPlaywrightDownloadFallback:
    """CSV-request fallback using an already authenticated persistent profile.

    BrowserContext.request shares the profile's cookie jar, so this repeats the
    official OTP/CSV requests without fragile DOM selectors.  It never enters
    credentials or handles CAPTCHA.
    """

    def __init__(self, screen_config: Mapping[str, Mapping[str, Any]]) -> None:
        self.screen_config = {key: dict(value) for key, value in screen_config.items()}
        default_profile = Path.home() / "Library" / "Application Support" / "HumanIndicator" / "KOSPIFGI" / "playwright_profile"
        self.profile = Path(os.environ.get("KOSPI_FGI_PLAYWRIGHT_PROFILE", default_profile)).resolve()

    def __call__(self, dataset: str, params: Mapping[str, Any]) -> bytes:
        try:
            from playwright.sync_api import sync_playwright
        except ImportError as error:
            raise CollectorError(
                "collector_browser_unavailable",
                "Playwright가 설치되지 않아 KRX 브라우저 다운로드를 실행할 수 없습니다.",
                source="KRX",
                retryable=False,
            ) from error
        try:
            with sync_playwright() as playwright:
                context = playwright.chromium.launch_persistent_context(str(self.profile), headless=True, accept_downloads=True)
                page = context.pages[0] if context.pages else context.new_page()
                page.goto("https://data.krx.co.kr/contents/MDC/MAIN/main/index.cmd", wait_until="domcontentloaded")
                content = page.content().casefold()
                if "MDCCOMS001" in page.url or "로그인" in content:
                    raise CollectorError(
                        "collector_auth_required",
                        "Playwright 프로필에 KRX 로그인 상태가 없습니다.",
                        source="KRX",
                    )
                otp_payload = {
                    "locale": "ko_KR",
                    "name": "fileDown",
                    "url": dataset,
                    "csvxls_isNo": "false",
                    **{key: str(value) for key, value in params.items()},
                }
                otp_response = context.request.post(
                    "https://data.krx.co.kr/comm/fileDn/GenerateOTP/generate.cmd",
                    form=otp_payload,
                    headers={"Referer": page.url, "Origin": "https://data.krx.co.kr"},
                )
                otp = otp_response.text().strip()
                self._detect_browser_block(otp, otp_response.status)
                if not otp or otp.startswith("<"):
                    raise CollectorError("collector_schema_changed", "KRX 브라우저 OTP 형식이 변경되었습니다.", source="KRX")
                csv_response = context.request.post(
                    "https://data.krx.co.kr/comm/fileDn/download_csv/download.cmd",
                    form={"code": otp},
                    headers={"Referer": page.url, "Origin": "https://data.krx.co.kr"},
                )
                payload = csv_response.body()
                self._detect_browser_block(payload[:20_000].decode("utf-8", errors="ignore"), csv_response.status)
                if "html" in csv_response.headers.get("content-type", "").casefold():
                    raise CollectorError("collector_schema_changed", "KRX 브라우저 CSV 요청이 HTML로 변경되었습니다.", source="KRX")
                context.close()
                return payload
        except CollectorError:
            raise
        except Exception as error:
            raise CollectorError(
                "collector_schema_changed",
                f"KRX Playwright CSV 요청이 변경되었습니다: {error}",
                source="KRX",
            ) from error

    @staticmethod
    def _detect_browser_block(text: str, status: int) -> None:
        folded = text.casefold()
        if "logout" in folded or "로그인" in folded:
            raise CollectorError("collector_auth_required", "Playwright KRX 세션 인증이 만료되었습니다.", source="KRX")
        if "captcha" in folded or "캡차" in folded or "접근이 차단" in folded:
            raise CollectorError("collector_access_blocked", "KRX 캡차 또는 접근 차단이 감지되었습니다.", source="KRX", retryable=False)
        if not 200 <= status < 300:
            raise CollectorError("collector_network_error", f"KRX 브라우저 요청 HTTP {status}", source="KRX")
