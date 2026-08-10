from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, now_kst
from .kospi_universe import KOSPIUniverseCache, SessionReference
from .toss_client import TossOpenAPIClient, parse_iso_date


class TossBrokerageCollector:
    """Same-day values for the components a brokerage can actually supply.

    S1 (index), S2 (52-week highs and lows), S3 (advancing and declining issues)
    and the three-year treasury yield inside S7 are reachable. Option turnover,
    VKOSPI, the treasury total-return index and the corporate yields have no
    endpoint here, so those fields are simply not produced and the v2.1
    missing-data policy carries them from the previous session.

    Everything is emitted as `provisional_close` (or `provisional_intraday`),
    never `final`: KRX confirms these figures a session later and its values must
    be able to replace these without being blocked by the final-protection rule.

    The universe is not asked of the brokerage. Its stock endpoint answers about
    symbols you name -- there is no way to enumerate the market -- and pulling a
    year of closes per issue would be eight hundred requests before the first
    number. Both the roster and the 52-week reference levels come from the KRX
    daily responses already on disk, which leaves only today's prices to fetch:
    a few hundred symbols at a time, a handful of calls.
    """

    source_name = "토스증권"
    #: 오늘 값을 받지 못한 종목이 이보다 많으면 시장 폭을 보고하지 않는다.
    #: 일부만 걷힌 표본으로 낸 등락 종목수는 틀린 값이지 잠정치가 아니다.
    minimum_price_coverage = Decimal("0.90")

    def __init__(
        self,
        client: TossOpenAPIClient,
        *,
        intraday: bool = False,
        universe: KOSPIUniverseCache | None = None,
        max_symbols: int | None = None,
    ) -> None:
        self.client = client
        self.intraday = intraday
        self.universe = universe
        self.max_symbols = max_symbols

    @property
    def status(self) -> str:
        return "provisional_intraday" if self.intraday else "provisional_close"

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        retrieved = retrieved_at or now_kst()
        records: list[CollectorRecord] = []
        diagnostics: list[Mapping[str, Any]] = []

        records.append(self._record(
            target_date, "kospi_close", self._kospi_close(target_date), retrieved, "index_point",
        ))

        # 국채 3년 수익률은 시장지표 카탈로그에 있어 토큰만으로 받을 수 있다.
        # ECOS가 당일치를 아직 올리지 않았을 때 S7의 무위험 금리를 메운다.
        # 회사채 AA-·BBB-와 국고채 총수익지수는 이 API에 없다.
        yield_value = self._government_bond_3y()
        if yield_value is not None:
            records.append(self._record(
                target_date, "government_bond_3y_yield", yield_value, retrieved, "percent",
            ))

        breadth, breadth_diagnostics = self._breadth(target_date, retrieved)
        records.extend(breadth)
        diagnostics.append(breadth_diagnostics)

        return CollectionBatch(
            records,
            raw_payload={
                "method": "toss_open_api",
                "base_url": self.client.base_url,
                "intraday": self.intraday,
            },
            diagnostics=diagnostics,
        )

    def _breadth(
        self, target_date: date, retrieved: datetime
    ) -> tuple[list[CollectorRecord], Mapping[str, Any]]:
        """오늘 현재가와 어제까지의 기준선으로 만든 시장 폭."""

        if self.universe is None:
            raise CollectorError(
                "collector_schema_changed",
                "KOSPI 모집단 기준선이 주어지지 않아 종목 집계를 만들 수 없습니다.",
                source=self.source_name,
                retryable=False,
            )
        # `lastPrice`는 언제나 '지금' 값이다. 지난 날짜에 붙이면 그날의 종가인
        # 척하는 값이 되므로, 당일이 아니면 아예 만들지 않는다.
        today = now_kst().date()
        if target_date != today:
            raise CollectorError(
                "stale_source",
                f"증권사 현재가는 당일({today.isoformat()})에만 쓸 수 있습니다; 대상일 {target_date.isoformat()}.",
                source=self.source_name,
                retryable=False,
            )

        reference = self.universe.reference_for(target_date)
        symbols = sorted(reference.symbols)
        if self.max_symbols is not None:
            symbols = symbols[:self.max_symbols]

        eligible = self._eligible_symbols(symbols, reference)
        prices = self._latest_prices(eligible)
        covered = [symbol for symbol in eligible if symbol in prices]
        if not eligible:
            raise CollectorError(
                "stale_source",
                "증권사 기본정보 확인 후 남은 유효 KOSPI 보통주가 0개입니다.",
                source=self.source_name,
            )
        coverage = Decimal(len(covered)) / Decimal(len(eligible))
        if coverage < self.minimum_price_coverage:
            raise CollectorError(
                "stale_source",
                f"유효 종목 {len(eligible)}개 중 {len(covered)}개만 현재가를 받아 시장 폭을 낼 수 없습니다.",
                source=self.source_name,
                details={"eligible": len(eligible), "covered": len(covered)},
            )

        advances = declines = new_high = new_low = 0
        for symbol in covered:
            item = reference.symbols[symbol]
            price = prices[symbol]
            if price > item.previous_close:
                advances += 1
            elif price < item.previous_close:
                declines += 1
            # 52주 판정은 대상일 종가를 포함한 252거래일 기준이다. 오늘 값이
            # 그 창의 최고(최저)와 같거나 그것을 넘으면 신고가(신저가)다.
            if price >= item.highest_close:
                new_high += 1
            if price <= item.lowest_close:
                new_low += 1

        values = {
            "eligible_kospi_count": Decimal(len(covered)),
            "advances": Decimal(advances),
            "declines": Decimal(declines),
            "unchanged": Decimal(len(covered) - advances - declines),
            "new_high_count": Decimal(new_high),
            "new_low_count": Decimal(new_low),
        }
        records = [
            self._record(target_date, field, value, retrieved, "count")
            for field, value in values.items()
        ]
        return records, {
            "universe": {
                "reference_session": reference.session_date.isoformat(),
                "reference_symbols": len(reference.symbols),
                "after_brokerage_metadata": len(eligible),
                "priced": len(covered),
                "coverage": float(coverage),
            }
        }

    def _eligible_symbols(self, symbols: Sequence[str], reference: SessionReference) -> list[str]:
        """증권사 기본정보로 보통주·거래가능 여부를 한 번 더 거른다.

        디스크의 KRX 일별 시세는 종목명과 종가만 남기므로 우선주 이름 규칙까지가
        한계다. 보통주 여부와 거래 상태는 증권사가 심볼당 한 줄로 알려 주며, 그
        조회는 200개씩 묶여 몇 번이면 끝난다.
        """

        eligible: list[str] = []
        for row in self.client.stocks(symbols):
            symbol = str(row.get("symbol", "")).strip()
            if symbol not in reference.symbols:
                continue
            if not bool(row.get("isCommonShare")):
                continue
            if "KOSPI" not in str(row.get("market", "")).upper():
                continue
            if str(row.get("securityType", "")).upper() not in {"STOCK", ""}:
                continue
            if str(row.get("status", "")).upper() not in {"ACTIVE", "NORMAL", ""}:
                continue
            eligible.append(symbol)
        return eligible

    def _latest_prices(self, symbols: Sequence[str]) -> dict[str, Decimal]:
        prices: dict[str, Decimal] = {}
        for row in self.client.prices(symbols):
            symbol = str(row.get("symbol", "")).strip()
            value = self._decimal(row, "lastPrice", "closePrice", "price")
            if symbol and value is not None and value > 0:
                prices[symbol] = value
        return prices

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

    def _government_bond_3y(self) -> Decimal | None:
        """국채 3년 수익률(%). 받지 못하면 결측으로 두고 넘어간다.

        보조 항목이라 이것 하나 때문에 지수·시장 폭까지 잃을 이유가 없다.
        """

        try:
            row = self.client.index_price("KR_BOND_3Y")
        except CollectorError:
            return None
        value = self._decimal(row, "lastPrice", "closePrice", "price")
        return value if value is not None and value > 0 else None

    @staticmethod
    def _decimal(row: Mapping[str, Any], *keys: str) -> Decimal | None:
        for key in keys:
            raw = row.get(key)
            text = str(raw if raw is not None else "").replace(",", "").strip()
            if not text:
                continue
            try:
                return Decimal(text)
            except InvalidOperation:
                continue
        return None
