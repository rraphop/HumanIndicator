from __future__ import annotations

import json
import unittest
from datetime import date, datetime, timedelta
from decimal import Decimal

from collectors.base import CollectorError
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


class FakeTransport:
    """Serves recorded-shape responses so the collector can be exercised offline."""

    def __init__(self, *, universe: int = 12, today_close: dict[str, float] | None = None) -> None:
        self.universe = universe
        self.today_close = today_close or {}
        self.calls: list[str] = []

    def request(self, url, *, method="GET", form=None, json_body=None, headers=None):
        self.calls.append(url.split("?", 1)[0])
        payload = self._payload(url, form)
        return json.dumps(payload).encode("utf-8"), {"Content-Type": "application/json"}, url

    def _payload(self, url, form):
        if "/oauth2/token" in url:
            return {"access_token": "test-token", "expires_in": 3600}
        if "/market-indicators/" in url and "/candles" in url:
            return {"result": [
                {"timestamp": f"{day.isoformat()}T15:30:00+09:00", "closePrice": 6200 + index}
                for index, day in enumerate(sessions_ending(TARGET, 10))
            ]}
        if "/api/v1/stocks" in url:
            rows = []
            for index in range(self.universe):
                rows.append({
                    "symbol": f"{index:06d}",
                    "market": "KOSPI",
                    "isCommonShare": True,
                    "status": "NORMAL",
                    "listDate": "2015-01-02",
                })
            # 걸러져야 하는 것들: 우선주·타 시장·신규상장·상장폐지
            rows.append({"symbol": "900001", "market": "KOSPI", "isCommonShare": False,
                         "status": "NORMAL", "listDate": "2015-01-02"})
            rows.append({"symbol": "900002", "market": "KOSDAQ", "isCommonShare": True,
                         "status": "NORMAL", "listDate": "2015-01-02"})
            rows.append({"symbol": "900003", "market": "KOSPI", "isCommonShare": True,
                         "status": "NORMAL", "listDate": "2026-06-01"})
            rows.append({"symbol": "900004", "market": "KOSPI", "isCommonShare": True,
                         "status": "NORMAL", "listDate": "2015-01-02", "delistDate": "2026-07-01"})
            return {"result": rows}
        if "/api/v1/candles" in url:
            symbol = self._query(url, "symbol")
            days = sessions_ending(TARGET, 260)
            before = self._query(url, "before")
            if before:
                cutoff = date.fromisoformat(before[:10])
                days = [day for day in days if day < cutoff][-200:]
            else:
                days = days[-200:]
            previous_session = sessions_ending(TARGET, 2)[0]
            rows = []
            for day in days:
                if day == TARGET:
                    close = self.today_close.get(symbol, 1000.0)
                elif day == previous_session:
                    close = 1000.0
                else:
                    # 과거를 오르내리게 두어야 오늘 종가 1000이 최고도 최저도
                    # 아니게 된다. 평평한 계열에서는 모든 종목이 동시에
                    # 신고가이자 신저가가 되어 판정을 검증할 수 없다.
                    close = 1000.0 + ((day.toordinal() % 7) - 3)
                rows.append({"timestamp": f"{day.isoformat()}T15:30:00+09:00", "closePrice": close})
            return {"result": rows}
        if "/api/v1/market-indicators/prices" in url:
            return {"result": [{"symbol": "KOSPI", "lastPrice": 6258.77}]}
        raise AssertionError(f"예상하지 못한 요청: {url}")

    @staticmethod
    def _query(url, key):
        if "?" not in url:
            return None
        import urllib.parse
        return urllib.parse.parse_qs(url.split("?", 1)[1]).get(key, [None])[0]


class TossCollectorTests(unittest.TestCase):
    def build(self, **kwargs) -> tuple[TossBrokerageCollector, FakeTransport]:
        transport = FakeTransport(**kwargs)
        client = TossOpenAPIClient("id", "secret", transport=transport, retry_delay=0)
        return TossBrokerageCollector(client), transport

    def test_only_the_fields_a_brokerage_can_supply_are_produced(self) -> None:
        collector, _ = self.build()
        batch = collector.collect(TARGET, retrieved_at=datetime(2026, 8, 7, 16, 0, tzinfo=SEOUL))
        fields = {record.field for record in batch.records}

        self.assertEqual(fields, {
            "kospi_close", "eligible_kospi_count",
            "new_high_count", "new_low_count", "advances", "declines", "unchanged",
        })
        self.assertNotIn("put_option_value", fields, "토스는 옵션 자료를 제공하지 않는다.")
        self.assertNotIn("vkospi", fields)
        self.assertNotIn("ktb_total_return_index", fields)

    def test_values_are_never_marked_final(self) -> None:
        """KRX 확정값이 나중에 이 값을 대체할 수 있어야 한다."""
        collector, _ = self.build()
        batch = collector.collect(TARGET)

        self.assertTrue(all(record.status == "provisional_close" for record in batch.records))
        self.assertTrue(all(record.metadata.get("confirmed_by_exchange") is False
                            for record in batch.records))

    def test_universe_excludes_non_common_and_recently_listed_issues(self) -> None:
        collector, _ = self.build(universe=12)
        batch = collector.collect(TARGET)
        eligible = next(r for r in batch.records if r.field == "eligible_kospi_count")

        self.assertEqual(eligible.value, Decimal(12),
                         "우선주·타 시장·신규상장·상장폐지 종목은 유효 모집단에서 빠져야 한다.")

    def test_breadth_counts_follow_closing_comparisons(self) -> None:
        collector, _ = self.build(universe=10, today_close={
            "000000": 1100.0, "000001": 1100.0, "000002": 900.0,
        })
        batch = collector.collect(TARGET)
        values = {record.field: record.value for record in batch.records}

        self.assertEqual(values["advances"], Decimal(2))
        self.assertEqual(values["declines"], Decimal(1))
        self.assertEqual(values["unchanged"], Decimal(7))
        self.assertEqual(values["new_high_count"], Decimal(2), "252거래일 최고 종가는 신고가다.")
        self.assertEqual(values["new_low_count"], Decimal(1))

    def test_partial_market_coverage_refuses_to_report_breadth(self) -> None:
        collector, transport = self.build(universe=10)
        original = transport._payload

        def drop_most_candles(url, form):
            if "/api/v1/candles" in url and transport._query(url, "symbol") != "000000":
                return {"result": []}
            return original(url, form)

        transport._payload = drop_most_candles
        with self.assertRaises(CollectorError) as raised:
            collector.collect(TARGET)
        self.assertEqual(raised.exception.code, "stale_source")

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
            client.stocks()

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

    def test_unsupported_index_symbol_is_refused_locally(self) -> None:
        client = TossOpenAPIClient("id", "secret", transport=FakeTransport(), retry_delay=0)
        with self.assertRaises(CollectorError):
            client.index_candles("KOSPI200")

    def test_iso_timestamps_are_read_in_seoul_time(self) -> None:
        self.assertEqual(parse_iso_date("2026-08-07T15:30:00+09:00"), date(2026, 8, 7))
        # 23:30 UTC is already the next morning in Seoul.
        self.assertEqual(parse_iso_date("2026-08-06T23:30:00Z"), date(2026, 8, 7))
        self.assertIsNone(parse_iso_date(""))


if __name__ == "__main__":
    unittest.main()
