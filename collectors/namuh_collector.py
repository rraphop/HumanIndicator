from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any, Mapping, Sequence

from .base import CollectionBatch, CollectorError, CollectorRecord, now_kst
from .kospi_universe import KOSPIUniverseCache, SessionReference
from .namuh_client import NamuhPlugClient


class NamuhBrokerageCollector:
    """Same-day market breadth from NAMUH PLUG, for the fields it can actually supply.

    S2 (52-week highs and lows) and S3 (advancing and declining issues) are
    reachable, and the three-year treasury yield inside S7 comes from the bond
    yield-trend screen. Option turnover, VKOSPI, the treasury total-return index
    and the corporate yields have no endpoint here.

    Neither does the KOSPI index. Unlike the Toss client there is no
    market-indicator screen to ask: every domestic quote endpoint answers about
    one listed symbol. So this collector never emits `kospi_close`, and a
    session with NAMUH as its only supplementary source will be short S1 --
    which, together with S5, is two of the three core components and therefore
    refused by the v2.1 missing-data policy. Summing constituent market caps
    into an index of our own would fill the hole with a number the exchange
    never published, so it is left empty and named.

    Everything is emitted as `provisional_close` (or `provisional_intraday`),
    never `final`: KRX confirms these figures a session later and its values
    must be able to replace these.

    The universe is not asked of the brokerage. Its quote endpoint answers about
    the symbol you name -- one symbol per request, five requests a second -- so
    the roster and the 52-week reference levels come from the KRX daily
    responses already on disk, and only today's price is fetched per issue.
    """

    source_name = "나무증권"
    #: 오늘 값을 받지 못한 종목이 이보다 많으면 시장 폭을 보고하지 않는다.
    #: 일부만 걷힌 표본으로 낸 등락 종목수는 틀린 값이지 잠정치가 아니다.
    minimum_price_coverage = Decimal("0.90")
    #: 종목별 조회가 이만큼 연달아 거절되면 남은 종목도 같은 사유일 것으로 보고
    #: 멈춘다. 한 종목씩 거절당하며 모집단 전체를 도는 것은 낭비다.
    consecutive_rejection_limit = 20

    def __init__(
        self,
        client: NamuhPlugClient,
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

        # 국고채 3년 수익률은 채권 수익률 추이 한 번으로 받는다. ECOS가 당일치를
        # 아직 올리지 않았을 때 S7의 무위험 금리를 메운다.
        yield_value = self._government_bond_3y(target_date)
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
                "method": "namuh_plug_open_api",
                "base_url": self.client.base_url,
                "intraday": self.intraday,
                "index_available": False,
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
        # `stck_prpr`은 언제나 '지금' 값이다. 지난 날짜에 붙이면 그날의 종가인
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
        if not symbols:
            raise CollectorError(
                "stale_source",
                "KRX 캐시에서 만든 KOSPI 모집단이 0개입니다.",
                source=self.source_name,
            )

        prices, eligible, rejected = self._quotes(symbols, reference)
        if not eligible:
            raise CollectorError(
                "stale_source",
                "나무증권 현재가 확인 후 남은 유효 KOSPI 보통주가 0개입니다.",
                source=self.source_name,
                details={"requested": len(symbols), "rejected": rejected},
            )
        coverage = Decimal(len(prices)) / Decimal(len(eligible))
        if coverage < self.minimum_price_coverage:
            raise CollectorError(
                "stale_source",
                f"유효 종목 {len(eligible)}개 중 {len(prices)}개만 현재가를 받아 시장 폭을 낼 수 없습니다.",
                source=self.source_name,
                details={"eligible": len(eligible), "covered": len(prices), "rejected": rejected},
            )

        advances = declines = new_high = new_low = 0
        for symbol, price in prices.items():
            item = reference.symbols[symbol]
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

        covered = len(prices)
        values = {
            "eligible_kospi_count": Decimal(covered),
            "advances": Decimal(advances),
            "declines": Decimal(declines),
            "unchanged": Decimal(covered - advances - declines),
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
                "requested": len(symbols),
                "after_brokerage_metadata": len(eligible),
                "priced": covered,
                "rejected": rejected,
                "coverage": float(coverage),
            }
        }

    def _quotes(
        self, symbols: Sequence[str], reference: SessionReference
    ) -> tuple[dict[str, Decimal], list[str], int]:
        """종목별 현재가 조회 한 바퀴.

        한 응답이 보통주 여부와 오늘 값을 함께 실어 오므로, 걸러내기와 시세
        조회가 같은 요청 하나로 끝난다. 종목 하나가 거절당한 것은 그 종목의
        사정이지 자료원의 실패가 아니므로 건너뛰고 세어 두되, 연달아 거절이
        쌓이면 사유가 종목에 있지 않다고 보고 그 오류를 그대로 올린다.
        """

        prices: dict[str, Decimal] = {}
        eligible: list[str] = []
        rejected = 0
        consecutive = 0
        for symbol in symbols:
            try:
                row = self.client.current_price(symbol)
            except CollectorError as error:
                if error.code != "stale_source":
                    raise
                rejected += 1
                consecutive += 1
                if consecutive >= self.consecutive_rejection_limit:
                    raise CollectorError(
                        "stale_source",
                        f"나무증권이 종목 조회를 연속 {consecutive}건 거절했습니다: {error}",
                        source=self.source_name,
                        details={"rejected": rejected, "last_symbol": symbol},
                    ) from error
                continue
            consecutive = 0
            if not self._is_eligible(row, symbol, reference):
                continue
            eligible.append(symbol)
            price = self._decimal(row, "stck_prpr")
            if price is not None and price > 0:
                prices[symbol] = price
        return prices, eligible, rejected

    def _is_eligible(
        self, row: Mapping[str, Any], symbol: str, reference: SessionReference
    ) -> bool:
        """유효 모집단에 남길 종목인지.

        디스크의 KRX 일별 시세는 종목명과 종가만 남기므로 우선주 이름 규칙까지가
        한계다. 시장 구분과 정리매매 여부는 현재가 응답이 알려 준다.
        """

        if symbol not in reference.symbols:
            return False
        market = f"{row.get('mrkt_div_isnm', '')}{row.get('scrt_grp_isnm', '')}"
        if "코스피" not in market and "거래소" not in market:
            return False
        if str(row.get("sltr_yn", "")).strip().upper() == "Y":
            return False
        return True

    def _government_bond_3y(self, target_date: date) -> Decimal | None:
        """국고채 3년 수익률(%). 받지 못하면 결측으로 두고 넘어간다.

        보조 항목이라 이것 하나 때문에 시장 폭까지 잃을 이유가 없다.
        """

        try:
            rows = self.client.government_bond_yields(target_date)
        except CollectorError:
            return None
        for row in rows:
            if str(row.get("iem_nm", "")).strip() != self.client.government_bond_3y_name:
                continue
            value = self._decimal(row, "ovrs_prpr", "prdy_clpr")
            return value if value is not None and value > 0 else None
        return None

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
            metadata={"supplementary_source": "namuh", "confirmed_by_exchange": False},
        )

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
