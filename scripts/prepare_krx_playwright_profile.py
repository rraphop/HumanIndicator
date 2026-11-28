#!/usr/bin/env python3
from __future__ import annotations

import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True


def main() -> int:
    try:
        from playwright.sync_api import sync_playwright
    except ImportError:
        print("Playwright가 설치되어 있지 않습니다: python3 -m pip install playwright && playwright install chromium")
        return 2
    profile = Path(os.environ.get("KOSPI_FGI_PLAYWRIGHT_PROFILE", Path.home() / "Library" / "Application Support" / "HumanIndicator" / "KOSPIFGI" / "playwright_profile")).resolve()
    profile.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as playwright:
        context = playwright.chromium.launch_persistent_context(str(profile), headless=False)
        page = context.pages[0] if context.pages else context.new_page()
        page.goto("https://data.krx.co.kr/contents/MDC/MAIN/main/index.cmd", wait_until="domcontentloaded")
        print("열린 KRX 창에서 사용자가 직접 로그인한 뒤 이 터미널에서 Enter를 누르세요.")
        input()
        page.reload(wait_until="domcontentloaded")
        if "MDCCOMS001" in page.url or "로그인" in page.content():
            print("로그인 상태를 확인하지 못했습니다. 프로필은 사용하지 않습니다.")
            context.close()
            return 2
        context.close()
    print(f"KRX 전용 Playwright 프로필 준비 완료: {profile}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
