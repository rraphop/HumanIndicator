from __future__ import annotations

import gzip
import json
import re
from dataclasses import dataclass
from datetime import date
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any, Iterator, Mapping

from .base import CollectorError


#: v2.1 6항의 유효 모집단에서 빠지는 이름들. KRX 수집기와 같은 규칙을 쓴다.
EXCLUDED_NAME_PATTERNS = (
    re.compile(r"(?:우|우B|우C|[0-9]+우)$", re.IGNORECASE),
    re.compile(r"스팩|SPAC|리츠|REIT|선박투자|인프라(?:투융자)?", re.IGNORECASE),
)

#: 52주 신고가·신저가는 대상일을 포함한 252거래일로 판정한다. 따라서 확정된
#: 과거 종가는 251개가 필요하고, 나머지 한 자리를 당일 값이 채운다.
CONFIRMED_SESSIONS = 251


@dataclass(frozen=True)
class SymbolReference:
    """한 종목의 어제까지 확정된 기준선."""

    symbol: str
    name: str
    previous_close: Decimal
    highest_close: Decimal
    lowest_close: Decimal


@dataclass(frozen=True)
class SessionReference:
    """직전 거래일까지의 확정 종가로 만든 KOSPI 모집단 기준선.

    당일 값 하나만 있으면 등락·신고가·신저가가 전부 결정되도록, 바뀌지 않는
    부분을 미리 접어 둔 것이다. 종목당 현재가 하나만 더 있으면 되므로 장중에
    종목별 이력을 다시 받을 필요가 없다.
    """

    session_date: date
    symbols: Mapping[str, SymbolReference]

    def __len__(self) -> int:
        return len(self.symbols)


class KOSPIUniverseCache:
    """KRX Open API 일별 응답 캐시에서 모집단과 기준선을 만든다.

    당일 시세를 주는 증권사 API에는 KOSPI 전 종목을 열거해 주는 창구가 없다.
    종목 하나하나의 1년치 종가를 물어 모집단을 세우는 것은 800건이 넘는 요청이
    되어 장중에 쓸 수 없다. 그런데 그 이력은 이미 이 디스크 캐시에 확정된 형태로
    들어 있다 -- 매일 받아 둔 KRX 전종목 일별 시세다. 바뀌지 않는 부분을 여기서
    읽고, 증권사에는 오늘 값만 묻는다.
    """

    def __init__(self, cache_directory: Path) -> None:
        self.directory = Path(cache_directory) / "sto__stk_bydd_trd"
        self._memo: dict[date, SessionReference] = {}

    def reference_for(self, target_date: date) -> SessionReference:
        """대상일 직전까지의 확정 자료로 만든 기준선."""

        candidates = self._sessions_before(target_date)

        names: dict[str, str] = {}
        counts: dict[str, int] = {}
        highest: dict[str, Decimal] = {}
        lowest: dict[str, Decimal] = {}
        previous: dict[str, Decimal] = {}
        latest: date | None = None
        collected = 0
        # 캐시에는 휴장일 응답도 파일로 남아 있어 파일 수와 거래일 수가 다르다.
        # 최신 쪽부터 거슬러 올라가며 실제로 거래가 있었던 세션만 센다.
        for session_date, path in reversed(candidates):
            rows = list(self._kospi_closes(path))
            if not rows:
                continue
            if latest is None:
                latest = session_date
                if latest in self._memo:
                    return self._memo[latest]
            for symbol, name, close in rows:
                names[symbol] = name
                counts[symbol] = counts.get(symbol, 0) + 1
                if symbol not in highest or close > highest[symbol]:
                    highest[symbol] = close
                if symbol not in lowest or close < lowest[symbol]:
                    lowest[symbol] = close
                if session_date == latest:
                    previous[symbol] = close
            collected += 1
            if collected >= CONFIRMED_SESSIONS:
                break

        if collected < CONFIRMED_SESSIONS or latest is None:
            raise CollectorError(
                "stale_source",
                f"KOSPI 모집단을 세우려면 확정된 {CONFIRMED_SESSIONS}거래일이 필요합니다; "
                f"현재 {collected}거래일분만 있습니다.",
                source="KRX Open API 캐시",
                details={"directory": str(self.directory), "available_sessions": collected},
            )

        symbols: dict[str, SymbolReference] = {}
        for symbol, count in counts.items():
            # 상장 251거래일이 안 된 종목은 52주 판정을 할 수 없어 모집단에서 뺀다.
            # KRX 수집기의 `history_shorter_than_252`와 같은 처분이다.
            if count < CONFIRMED_SESSIONS or symbol not in previous:
                continue
            name = names[symbol]
            if any(pattern.search(name) for pattern in EXCLUDED_NAME_PATTERNS):
                continue
            symbols[symbol] = SymbolReference(
                symbol=symbol,
                name=name,
                previous_close=previous[symbol],
                highest_close=highest[symbol],
                lowest_close=lowest[symbol],
            )

        if not symbols:
            raise CollectorError(
                "stale_source",
                "확정 자료에서 유효 KOSPI 보통주를 하나도 세우지 못했습니다.",
                source="KRX Open API 캐시",
                details={"directory": str(self.directory)},
            )
        reference = SessionReference(session_date=latest, symbols=symbols)
        self._memo[latest] = reference
        return reference

    def _sessions_before(self, target_date: date) -> list[tuple[date, Path]]:
        if not self.directory.is_dir():
            raise CollectorError(
                "stale_source",
                "KRX 전종목 일별 시세 캐시가 없습니다. 지수 계산을 한 번 이상 완료해야 합니다.",
                source="KRX Open API 캐시",
                details={"directory": str(self.directory)},
            )
        sessions: list[tuple[date, Path]] = []
        for path in self.directory.glob("*.json.gz"):
            stem = path.name.split(".", 1)[0]
            if len(stem) != 8 or not stem.isdigit():
                continue
            day = date(int(stem[:4]), int(stem[4:6]), int(stem[6:]))
            # 대상일 자신은 아직 확정이 아니므로 기준선에 넣지 않는다.
            if day < target_date:
                sessions.append((day, path))
        sessions.sort()
        return sessions

    @staticmethod
    def _kospi_closes(path: Path) -> Iterator[tuple[str, str, Decimal]]:
        try:
            with gzip.open(path, "rt", encoding="utf-8") as handle:
                rows = json.load(handle).get("rows", [])
        except (OSError, json.JSONDecodeError):
            # 한 세션이 깨졌다고 모집단 전체를 포기할 이유는 없다. 그 종목의
            # 관측 수가 하나 줄 뿐이고, 모자라면 아래에서 제외된다.
            return
        for row in rows:
            if not isinstance(row, Mapping):
                continue
            if str(row.get("MKT_NM", "")).strip() not in {"KOSPI", "유가증권"}:
                continue
            symbol = str(row.get("ISU_CD", "")).strip()
            name = str(row.get("ISU_NM", "")).strip()
            close = _decimal(row.get("TDD_CLSPRC"))
            if not symbol or not name or close is None or close <= 0:
                continue
            yield symbol, name, close


def _decimal(value: Any) -> Decimal | None:
    text = str(value or "").replace(",", "").strip()
    if not text:
        return None
    try:
        return Decimal(text)
    except InvalidOperation:
        return None
