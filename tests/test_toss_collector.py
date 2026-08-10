from __future__ import annotations

import gzip
import json
import tempfile
import unittest
import urllib.parse
from datetime import date, datetime, timedelta
from decimal import Decimal
from pathlib import Path
from unittest.mock import patch

from collectors.base import CollectorError
from collectors.kospi_universe import KOSPIUniverseCache
from collectors.toss_client import TossOpenAPIClient, parse_iso_date
from collectors.toss_collector import TossBrokerageCollector
from services.trading_calendar import SEOUL


TARGET = date(2026, 8, 7)


def sessions_ending(target: date, count: int) -> list[date]:
    days: list[date] = []
    cursor = target
    while len(days) < count:
        if cursor.weekday() < 5:
            days.append(cursor)
        cursor -= timedelta(days=1)
    return list(reversed(days))


def write_krx_cache(directory: Path, *, symbols: dict[str, dict], sessions: int = 251,
                    last_session: date = date(2026, 8, 6)) -> None:
    """확정 종가 캐시를 만든다. 실제 KRX Open API 응답과 같은 모양이다.

    `symbols`는 심볼 → {"name": ..., "closes": [과거…, 전일]} 이며, 종가가 모자란
    종목은 그대로 두어 상장 기간 미달 처분을 확인할 수 있게 한다.
    """

    root = directory / "sto__stk_bydd_trd"
    root.mkdir(parents=True, exist_ok=True)
    days = sessions_ending(last_session, sessions)
    for index, day in enumerate(days):
        rows = []
        for symbol, item in symbols.items():
            closes = item["closes"]
            # 뒤에서부터 채워, 종가가 모자란 종목은 최근 구간에만 나타난다.
            offset = index - (len(days) - len(closes))
            if offset < 0:
                continue
            rows.append({
                "BAS_DD": day.strftime("%Y%m%d"),
                "ISU_CD": symbol,
                "ISU_NM": item["name"],
                "MKT_NM": "KOSPI",
                "TDD_CLSPRC": str(closes[offset]),
            })
        path = root / f"{day.strftime('%Y%m%d')}.json.gz"
        with gzip.open(path, "wt", encoding="utf-8") as handle:
            json.dump({"rows": rows}, handle)
    # 휴장일 응답도 파일로 남는다. 거래일 수를 파일 수로 세면 안 된다는 것을
    # 이 빈 파일들이 붙잡는다.
    for weekend in (last_session + timedelta(days=1), last_session + timedelta(days=2)):
        with gzip.open(root / f"{weekend.strftime('%Y%m%d')}.json.gz", "wt", encoding="utf-8") as handle:
            json.dump({"rows": []}, handle)


class FakeTransport:
    """실제 응답 모양 그대로 오프라인에서 수집기를 돌린다."""

    def __init__(self, *, prices: dict[str, float] | None = None,
                 metadata: dict[str, dict] | None = None,
                 bond_yield: str | None = "3.744") -> None:
        self.prices = prices or {}
        self.metadata = metadata or {}
        self.bond_yield = bond_yield
        self.calls: list[str] = []
        self.symbol_batches: list[int] = []

    def request(self, url, *, method="GET", form=None, json_body=None, headers=None):
        self.calls.append(url.split("?", 1)[0])
        return json.dumps(self._payload(url)).encode("utf-8"), {"Content-Type": "application/json"}, url

    def _payload(self, url):
        path = url.split("?", 1)[0]
        symbols = [s for s in (self._query(url, "symbols") or "").split(",") if s]
        if "/oauth2/token" in path:
            return {"access_token": "test-token", "expires_in": 3600}
        if path.endswith("/market-indicators/prices"):
            rows = []
            for symbol in symbols:
                if symbol == "KOSPI":
                    rows.append({"symbol": "KOSPI", "timestamp": None, "lastPrice": "6280.56"})
                elif symbol == "KR_BOND_3Y":
                    if self.bond_yield is None:
                        raise CollectorError("collector_network_error", "no", source="토스증권",
                                             details={"http_status": 400})
                    rows.append({"symbol": symbol, "timestamp": None, "lastPrice": self.bond_yield})
            return {"result": rows}
        if "/market-indicators/" in path and path.endswith("/candles"):
            return {"result": [
                {"timestamp": f"{day.isoformat()}T15:30:00+09:00", "closePrice": 6200 + index}
                for index, day in enumerate(sessions_ending(TARGET, 10))
            ]}
        if path.endswith("/api/v1/stocks"):
            self.symbol_batches.append(len(symbols))
            rows = []
            for symbol in symbols:
                meta = self.metadata.get(symbol, {})
                rows.append({
                    "symbol": symbol,
                    "name": meta.get("name", symbol),
                    "market": meta.get("market", "KOSPI"),
                    "securityType": meta.get("securityType", "STOCK"),
                    "isCommonShare": meta.get("isCommonShare", True),
                    "status": meta.get("status", "ACTIVE"),
                })
            return {"result": rows}
        if path.endswith("/api/v1/prices"):
            self.symbol_batches.append(len(symbols))
            return {"result": [
                {"symbol": symbol, "timestamp": None, "lastPrice": str(self.prices[symbol])}
                for symbol in symbols if symbol in self.prices
            ]}
        raise AssertionError(f"예상하지 못한 요청: {url}")

    @staticmethod
    def _query(url, key):
        if "?" not in url:
            return None
        return urllib.parse.parse_qs(url.split("?", 1)[1]).get(key, [None])[0]


class TossCollectorTests(unittest.TestCase):
    """증권사에서 실제로 받을 수 있는 것만, 받을 수 있는 방법으로."""

    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.cache_root = Path(self.directory.name) / "krx-open-api-cache"
        # 251거래일 확정 이력. 최고 1100 / 최저 900 / 전일 1000이 되도록 깐다.
        history = [1000] * 249 + [900, 1100]
        self.symbols = {
            "000001": {"name": "가나전자", "closes": history + [1000]},
            "000002": {"name": "다라화학", "closes": history + [1000]},
            "000003": {"name": "마바중공업", "closes": history + [1000]},
            "000004": {"name": "가나전자우", "closes": history + [1000]},   # 우선주
            "000005": {"name": "사아스팩1호", "closes": history + [1000]},  # 스팩
            "000006": {"name": "신규상장", "closes": [1000] * 10},          # 상장 기간 미달
        }
        write_krx_cache(self.cache_root, symbols=self.symbols)
        self.universe = KOSPIUniverseCache(self.cache_root)

    def build(self, *, prices=None, metadata=None, intraday=True, bond_yield="3.744"):
        transport = FakeTransport(prices=prices, metadata=metadata, bond_yield=bond_yield)
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)
        collector = TossBrokerageCollector(client, intraday=intraday, universe=self.universe)
        return collector, transport

    def collect(self, collector, target=TARGET):
        # 현재가는 언제나 '지금' 값이라 당일에만 쓸 수 있다.
        with patch("collectors.toss_collector.now_kst",
                   return_value=datetime.combine(target, datetime.min.time(), SEOUL)):
            return collector.collect(target, retrieved_at=datetime(2026, 8, 7, 13, 0, tzinfo=SEOUL))

    def test_universe_comes_from_confirmed_krx_data_not_the_brokerage(self) -> None:
        """증권사에는 전 종목을 열거하는 창구가 없다. 모집단은 확정 자료에서 온다."""

        reference = self.universe.reference_for(TARGET)
        self.assertEqual(set(reference.symbols), {"000001", "000002", "000003"},
                         "우선주·스팩·상장기간 미달 종목은 모집단에서 빠져야 합니다.")
        self.assertEqual(reference.session_date, date(2026, 8, 6))
        self.assertEqual(reference.symbols["000001"].previous_close, Decimal(1000))
        self.assertEqual(reference.symbols["000001"].highest_close, Decimal(1100))
        self.assertEqual(reference.symbols["000001"].lowest_close, Decimal(900))

    def test_breadth_follows_todays_prices_against_the_confirmed_reference(self) -> None:
        collector, _ = self.build(prices={"000001": 1200, "000002": 850, "000003": 1000})
        values = {r.field: r.value for r in self.collect(collector).records}

        self.assertEqual(values["advances"], Decimal(1))
        self.assertEqual(values["declines"], Decimal(1))
        self.assertEqual(values["unchanged"], Decimal(1))
        self.assertEqual(values["new_high_count"], Decimal(1), "1200은 252거래일 최고가다.")
        self.assertEqual(values["new_low_count"], Decimal(1), "850은 252거래일 최저가다.")
        self.assertEqual(values["eligible_kospi_count"], Decimal(3))

    def test_only_the_fields_a_brokerage_can_supply_are_produced(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        fields = {r.field for r in self.collect(collector).records}

        self.assertEqual(fields, {
            "kospi_close", "government_bond_3y_yield", "eligible_kospi_count",
            "new_high_count", "new_low_count", "advances", "declines", "unchanged",
        })
        for absent in ("put_option_value", "call_option_value", "vkospi",
                       "ktb_total_return_index", "corporate_aa_3y_yield"):
            self.assertNotIn(absent, fields, "토스가 제공하지 않는 항목을 만들면 안 된다.")

    def test_three_year_treasury_yield_is_read_as_percent(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        record = next(r for r in self.collect(collector).records
                      if r.field == "government_bond_3y_yield")
        self.assertEqual(record.value, Decimal("3.744"))
        self.assertEqual(record.unit, "percent")

    def test_a_missing_bond_yield_does_not_cost_the_rest(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000},
                                  bond_yield=None)
        fields = {r.field for r in self.collect(collector).records}
        self.assertNotIn("government_bond_3y_yield", fields)
        self.assertIn("kospi_close", fields, "보조 항목 하나로 지수까지 잃으면 안 된다.")

    def test_values_are_never_marked_final(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        records = self.collect(collector).records
        self.assertTrue(all(r.status == "provisional_intraday" for r in records))
        self.assertTrue(all(r.metadata.get("confirmed_by_exchange") is False for r in records))

    def test_brokerage_metadata_removes_what_the_name_rules_cannot(self) -> None:
        """이름만으로는 못 거르는 보통주 여부·거래 상태는 증권사가 알려 준다."""

        collector, _ = self.build(
            prices={"000001": 1000, "000002": 1000, "000003": 1000},
            metadata={"000002": {"isCommonShare": False}, "000003": {"status": "SUSPENDED"}},
        )
        values = {r.field: r.value for r in self.collect(collector).records}
        self.assertEqual(values["eligible_kospi_count"], Decimal(1))

    def test_symbols_are_requested_in_batches_within_the_service_limit(self) -> None:
        collector, transport = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        self.collect(collector)
        self.assertTrue(transport.symbol_batches, "심볼 조회가 한 번도 일어나지 않았습니다.")
        self.assertTrue(all(size <= TossOpenAPIClient.symbols_per_request
                            for size in transport.symbol_batches))
        self.assertNotIn("/api/v1/candles", transport.calls,
                         "종목별 캔들을 부르면 장중에 쓸 수 없는 호출량이 된다.")

    def test_partial_price_coverage_refuses_to_report_breadth(self) -> None:
        collector, _ = self.build(prices={"000001": 1000})
        with self.assertRaises(CollectorError) as raised:
            self.collect(collector)
        self.assertEqual(raised.exception.code, "stale_source")

    def test_live_prices_are_refused_for_a_past_date(self) -> None:
        """`lastPrice`는 '지금' 값이다. 지난 날짜의 종가인 척하게 두면 안 된다."""

        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        with patch("collectors.toss_collector.now_kst",
                   return_value=datetime(2026, 8, 10, 13, 0, tzinfo=SEOUL)):
            with self.assertRaises(CollectorError) as raised:
                collector.collect(TARGET)
        self.assertEqual(raised.exception.code, "stale_source")


class TossClientTests(unittest.TestCase):
    def client(self, **kwargs) -> TossOpenAPIClient:
        return TossOpenAPIClient("id", "secret", transport=FakeTransport(**kwargs), retry_delay=0)

    def test_stock_lookup_requires_symbols_and_chunks_them(self) -> None:
        """전 종목 열거 API는 없다. 심볼을 나눠 묻는 조회만 있다."""

        transport = FakeTransport()
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)
        symbols = [f"{index:06d}" for index in range(450)]
        rows = client.stocks(symbols)

        self.assertEqual(len(rows), 450)
        self.assertEqual(transport.symbol_batches, [200, 200, 50])

    def test_rejected_credentials_are_not_retried_and_clear_the_token(self) -> None:
        transport = FakeTransport()
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)

        def unauthorized(url, **kwargs):
            if "/oauth2/token" in url:
                return json.dumps({"access_token": "t", "expires_in": 3600}).encode(), {}, url
            raise CollectorError("collector_network_error", "denied",
                                 source="토스증권", details={"http_status": 401})

        transport.request = unauthorized
        with self.assertRaises(CollectorError) as raised:
            client.stocks(["005930"])

        self.assertEqual(raised.exception.code, "collector_api_authorization_required")
        self.assertFalse(raised.exception.retryable)
        self.assertIsNone(client._token, "거부된 토큰은 다음 호출에 재사용하면 안 된다.")

    def test_the_servers_own_reason_reaches_the_operator(self) -> None:
        """거절 사유는 자료원이 알고 있다. 우리 추측이 그것을 덮으면 안 된다.

        토스는 허용 IP에 없는 곳에서 부르면 `IP address not allowed`라고 정확히
        알려 준다. 그 본문을 버리고 "API 사용 승인 상태를 확인하세요"라는 미리 적어
        둔 문구만 보여 주는 바람에, 등록만 하면 될 일을 승인 문제로 오해했다.
        """

        transport = FakeTransport()
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)

        def blocked(url, **kwargs):
            raise CollectorError(
                "collector_network_error", "denied", source="토스증권",
                details={
                    "http_status": 403,
                    "response_body": json.dumps({
                        "error": "access_denied",
                        "error_description": "IP address not allowed",
                    }),
                },
            )

        transport.request = blocked
        with self.assertRaises(CollectorError) as raised:
            client.access_token()

        self.assertIn("IP address not allowed", str(raised.exception))
        self.assertEqual(raised.exception.details["server_reason"],
                         "IP address not allowed / access_denied")
        self.assertNotIn("승인 상태를 확인하세요", str(raised.exception),
                         "서버가 사유를 알려 줬으면 추측성 문구를 덧붙이지 않는다.")

    def test_a_silent_rejection_still_suggests_where_to_look(self) -> None:
        transport = FakeTransport()
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)

        def blocked(url, **kwargs):
            raise CollectorError("collector_network_error", "denied", source="토스증권",
                                 details={"http_status": 403})

        transport.request = blocked
        with self.assertRaises(CollectorError) as raised:
            client.access_token()
        self.assertIn("허용 IP", str(raised.exception))

    def test_missing_credentials_fail_before_any_request(self) -> None:
        client = TossOpenAPIClient("", "", transport=FakeTransport())
        self.assertFalse(client.is_configured)
        with self.assertRaises(CollectorError):
            client.access_token()

    def test_symbols_outside_the_indicator_catalogue_are_refused_locally(self) -> None:
        client = self.client()
        with self.assertRaises(CollectorError):
            client.index_candles("KOSPI200")
        with self.assertRaises(CollectorError):
            client.index_price("005930")

    def test_iso_timestamps_are_read_in_seoul_time(self) -> None:
        self.assertEqual(parse_iso_date("2026-08-07T15:30:00+09:00"), date(2026, 8, 7))
        # 23:30 UTC is already the next morning in Seoul.
        self.assertEqual(parse_iso_date("2026-08-06T23:30:00Z"), date(2026, 8, 7))


if __name__ == "__main__":
    unittest.main()
