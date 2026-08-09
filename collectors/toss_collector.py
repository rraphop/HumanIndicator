from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, now_kst
from .toss_client import TossOpenAPIClient, parse_iso_date


class TossBrokerageCollector:
    """Same-day values for the components a brokerage can actually supply.

    Only S1 (index), S2 (52-week highs and lows) and S3 (advancing and declining
    issues) are reachable. Option turnover, VKOSPI and the treasury total-return
    index have no endpoint here, so those fields are simply not produced and the
    v2.1 missing-data policy carries them from the previous session.

    Everything is emitted as `provisional_close` (or `provisional_intraday`),
    never `final`: KRX confirms these figures a session later and its values must
    be able to replace these without being blocked by the final-protection rule.
    """

    source_name = "토스증권"
    #: 52 weeks of sessions, per v2.1 section 6.
    history_sessions = 252

    def __init__(
        self,
        client: TossOpenAPIClient,
        *,
        intraday: bool = False,
        max_symbols: int | None = None,
    ) -> None:
        self.client = client
        self.intraday = intraday
        self.max_symbols = max_symbols

    @property
    def status(self) -> str:
        return "provisional_intraday" if self.intraday else "provisional_close"

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved = retrieved_at or now_kst()
        records: list[CollectorRecord] = []
        diagnostics: list[Mapping[str, Any]] = []

        kospi_close = self._kospi_close(target_date)
        records.append(self._record(target_date, "kospi_close", kospi_close, retrieved, "index_point"))

        universe = self._eligible_universe(target_date)
        if not universe:
            raise CollectorError(
                "stale_source",
                "토스증권에서 유효 KOSPI 보통주 목록을 얻지 못했습니다.",
                source=self.source_name,
            )
        records.append(
            self._record(target_date, "eligible_kospi_count", Decimal(len(universe)), retrieved, "count")
        )

        breadth = self._breadth_and_extremes(universe, target_date, diagnostics)
        for field, unit in (
            ("new_high_count", "count"),
            ("new_low_count", "count"),
            ("advances", "count"),
            ("declines", "count"),
            ("unchanged", "count"),
        ):
            records.append(self._record(target_date, field, Decimal(breadth[field]), retrieved, unit))

        return CollectionBatch(
            records,
            raw_payload={
                "method": "toss_open_api",
                "endpoint": self.client.base_url,
                "stage": self.status,
                "universe_size": len(universe),
                "covered_symbols": breadth["covered"],
            },
            diagnostics=diagnostics,
        )

    def _record(
        self, target_date: date, field: str, value: Decimal, retrieved: datetime, unit: str
    ) -> CollectorRecord:
        return CollectorRecord(
            target_date,
            field,
            value,
            self.source_name,
            self.client.base_url,
            retrieved,
            status=self.status,
            unit=unit,
            metadata={"supplementary_source": "toss", "confirmed_by_exchange": False},
        )

    def _kospi_close(self, target_date: date) -> Decimal:
        if self.intraday:
            row = self.client.index_price("KOSPI")
            value = self._decimal(row, "lastPrice", "closePrice", "price")
            if value is None:
                raise CollectorError(
                    "collector_schema_changed",
                    "토스증권 KOSPI 현재 지수 응답에 값이 없습니다.",
                    source=self.source_name,
                )
            return value

        for row in self.client.index_candles("KOSPI", count=10):
            if parse_iso_date(row.get("timestamp")) == target_date:
                value = self._decimal(row, "closePrice", "close")
                if value is not None:
                    return value
        raise CollectorError(
            "stale_source",
            f"토스증권에 {target_date.isoformat()} KOSPI 종가가 아직 없습니다.",
            source=self.source_name,
        )

    def _eligible_universe(self, target_date: date) -> list[str]:
        """KOSPI 보통주 중 상장 252거래일 이상인 종목만 남긴다 (v2.1 6항)."""

        symbols: list[str] = []
        for row in self.client.stocks():
            market = str(row.get("market", "")).upper()
            if "KOSPI" not in market:
                continue
            if not bool(row.get("isCommonShare")):
                continue
            status = str(row.get("status", "")).upper()
            if status and status not in {"NORMAL", "LISTED", "ACTIVE"}:
                continue
            if row.get("delistDate"):
                continue
            listed = parse_iso_date(row.get("listDate"))
            # 252거래일은 대략 366일. 상장 초기 종목은 52주 고저가 자체가 없다.
            if listed is not None and (target_date - listed).days < 366:
                continue
            symbol = str(row.get("symbol", "")).strip()
            if symbol:
                symbols.append(symbol)
        symbols.sort()
        return symbols[: self.max_symbols] if self.max_symbols else symbols

    def _breadth_and_extremes(
        self, universe: Sequence[str], target_date: date, diagnostics: list[Mapping[str, Any]]
    ) -> dict[str, int]:
        counts = {
            "new_high_count": 0, "new_low_count": 0,
            "advances": 0, "declines": 0, "unchanged": 0, "covered": 0,
        }
        skipped: list[str] = []
        for symbol in universe:
            closes = self._closing_series(symbol, target_date)
            if closes is None:
                skipped.append(symbol)
                continue
            counts["covered"] += 1
            today = closes[-1]
            previous = closes[-2]
            if today > previous:
                counts["advances"] += 1
            elif today < previous:
                counts["declines"] += 1
            else:
                counts["unchanged"] += 1
            window = closes[-self.history_sessions:]
            if len(window) < self.history_sessions:
                continue
            if today >= max(window):
                counts["new_high_count"] += 1
            if today <= min(window):
                counts["new_low_count"] += 1

        if skipped:
            diagnostics.append({
                "code": "toss_symbols_skipped",
                "count": len(skipped),
                "sample": skipped[:10],
                "message": "일봉 이력을 얻지 못해 등락·신고저 집계에서 제외한 종목",
            })
        # Breadth built from a fraction of the market is not breadth at all.
        if counts["covered"] < len(universe) * 0.9:
            raise CollectorError(
                "stale_source",
                f"토스증권에서 유효 종목의 {counts['covered']}/{len(universe)}만 조회되어 시장 폭을 만들지 않습니다.",
                source=self.source_name,
                details={"covered": counts["covered"], "universe": len(universe)},
            )
        return counts

    def _closing_series(self, symbol: str, target_date: date) -> list[Decimal] | None:
        """대상일을 마지막으로 하는 종가 계열. 대상일 자료가 없으면 None."""

        rows = self.client.candles(symbol, count=200)
        if len(rows) < self.history_sessions:
            # 200개 상한 때문에 252거래일은 두 번에 나눠 받아야 한다.
            oldest = min((parse_iso_date(row.get("timestamp")) for row in rows if row.get("timestamp")), default=None)
            if oldest is not None:
                rows = list(self.client.candles(symbol, count=200, before=oldest.isoformat())) + list(rows)

        series: list[tuple[date, Decimal]] = []
        for row in rows:
            day = parse_iso_date(row.get("timestamp"))
            value = self._decimal(row, "closePrice", "close")
            if day is not None and value is not None and day <= target_date:
                series.append((day, value))
        if not series:
            return None
        series.sort(key=lambda item: item[0])
        if series[-1][0] != target_date or len(series) < 2:
            return None
        return [value for _, value in series]

    @staticmethod
    def _decimal(row: Mapping[str, Any], *keys: str) -> Decimal | None:
        for key in keys:
            value = row.get(key)
            if value in (None, "", "-"):
                continue
            try:
                return Decimal(str(value).replace(",", ""))
            except InvalidOperation:
                continue
        return None
