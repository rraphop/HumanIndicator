from __future__ import annotations

import json
import tempfile
import unittest
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path
from typing import Mapping
from unittest.mock import patch

from collectors.base import CollectorError
from collectors.kospi_universe import KOSPIUniverseCache
from collectors.namuh_client import NamuhPlugClient
from collectors.namuh_collector import NamuhBrokerageCollector
from services.trading_calendar import SEOUL

from tests.test_toss_collector import TARGET, write_krx_cache


class FakeTransport:
    """NAMUH PLUG 응답 모양 그대로 오프라인에서 수집기를 돌린다."""

    def __init__(self, *, prices: dict[str, float] | None = None,
                 metadata: dict[str, dict] | None = None,
                 bond_rows: list[dict] | None = None,
                 rejected: set[str] | None = None) -> None:
        self.prices = prices or {}
        self.metadata = metadata or {}
        self.rejected = rejected or set()
        self.bond_rows = bond_rows if bond_rows is not None else [
            {"iem_cd": "EN92313", "iem_nm": "국고채권(1년)", "ovrs_prpr": 3.33},
            {"iem_cd": "EN92301", "iem_nm": "국고채권(3년)", "ovrs_prpr": 3.75},
        ]
        self.calls: list[str] = []
        self.quoted: list[str] = []

    def request(self, url, *, method="GET", form=None, json_body=None, headers=None):
        path = url.split(":8443", 1)[-1]
        self.calls.append(path)
        return json.dumps(self._payload(path, form, json_body)).encode("utf-8"), {}, url

    def _payload(self, path, form, json_body):
        if path == NamuhPlugClient.token_path:
            assert form["grant_type"] == "client_credentials"
            assert form["scope"] == "oob"
            return {"access_token": "test-token", "token_type": "Bearer", "expires_in": 86400}
        inputs = (json_body or {}).get("Input_0", {})
        if path == NamuhPlugClient.bond_yield_trend_path:
            return {"Output_0": list(self.bond_rows), "rsp_cd": "00000", "rsp_msg": "조회가 완료되었습니다."}
        if path == NamuhPlugClient.current_price_path:
            symbol = inputs["iem_cd"]
            self.quoted.append(symbol)
            if symbol in self.rejected:
                return {"rsp_cd": "40010", "rsp_msg": "조회할 수 없는 종목입니다."}
            meta = self.metadata.get(symbol, {})
            row = {
                "iem_cd": symbol,
                "iem_nm": meta.get("name", symbol),
                "mrkt_div_isnm": meta.get("market", "코스피"),
                "scrt_grp_isnm": meta.get("group", "코스피"),
                "sltr_yn": meta.get("sltr_yn", ""),
            }
            if symbol in self.prices:
                row["stck_prpr"] = self.prices[symbol]
            return {"Output_0": row, "Output_1": [], "rsp_cd": "00000", "rsp_msg": "조회가 완료되었습니다."}
        raise AssertionError(f"예상하지 못한 요청: {path}")


class NamuhCollectorTests(unittest.TestCase):
    """나무증권에서 실제로 받을 수 있는 것만, 받을 수 있는 방법으로."""

    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.cache_root = Path(self.directory.name) / "krx-open-api-cache"
        # 251거래일 확정 이력. 최고 1100 / 최저 900 / 전일 1000이 되도록 깐다.
        history = [1000] * 249 + [900, 1100]
        write_krx_cache(self.cache_root, symbols={
            "000001": {"name": "가나전자", "closes": history + [1000]},
            "000002": {"name": "다라화학", "closes": history + [1000]},
            "000003": {"name": "마바중공업", "closes": history + [1000]},
            "000004": {"name": "가나전자우", "closes": history + [1000]},   # 우선주
            "000005": {"name": "사아스팩1호", "closes": history + [1000]},  # 스팩
        })
        self.universe = KOSPIUniverseCache(self.cache_root)

    def build(self, *, prices=None, metadata=None, intraday=True, bond_rows=None, rejected=None):
        transport = FakeTransport(prices=prices, metadata=metadata, bond_rows=bond_rows, rejected=rejected)
        client = NamuhPlugClient("key", "secret", transport=transport, retry_delay=0, request_interval=0)
        collector = NamuhBrokerageCollector(client, intraday=intraday, universe=self.universe)
        return collector, transport

    def collect(self, collector, target=TARGET):
        # 현재가는 언제나 '지금' 값이라 당일에만 쓸 수 있다.
        with patch("collectors.namuh_collector.now_kst",
                   return_value=datetime.combine(target, datetime.min.time(), SEOUL)):
            return collector.collect(target, retrieved_at=datetime(2026, 8, 7, 13, 0, tzinfo=SEOUL))

    def test_breadth_follows_todays_prices_against_the_confirmed_reference(self) -> None:
        collector, _ = self.build(prices={"000001": 1200, "000002": 850, "000003": 1000})
        values = {r.field: r.value for r in self.collect(collector).records}

        self.assertEqual(values["advances"], Decimal(1))
        self.assertEqual(values["declines"], Decimal(1))
        self.assertEqual(values["unchanged"], Decimal(1))
        self.assertEqual(values["new_high_count"], Decimal(1), "1200은 252거래일 최고가다.")
        self.assertEqual(values["new_low_count"], Decimal(1), "850은 252거래일 최저가다.")
        self.assertEqual(values["eligible_kospi_count"], Decimal(3))

    def test_the_index_is_never_produced_because_the_api_has_no_index_screen(self) -> None:
        """지수 창구가 없다는 사실이 조용히 추정치로 메워지면 안 된다."""

        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        batch = self.collect(collector)
        fields = {r.field for r in batch.records}

        self.assertEqual(fields, {
            "government_bond_3y_yield", "eligible_kospi_count",
            "new_high_count", "new_low_count", "advances", "declines", "unchanged",
        })
        self.assertNotIn("kospi_close", fields, "나무증권에는 지수 시세가 없다.")
        self.assertIs(batch.raw_payload["index_available"], False)

    def test_universe_is_not_asked_of_the_brokerage(self) -> None:
        """모집단은 KRX 확정 자료에서 오고, 증권사에는 그 종목의 오늘 값만 묻는다."""

        collector, transport = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        self.collect(collector)

        self.assertEqual(sorted(transport.quoted), ["000001", "000002", "000003"],
                         "우선주·스팩은 조회 대상에서 이미 빠져 있어야 합니다.")

    def test_the_three_year_treasury_yield_is_matched_by_name(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})
        values = {r.field: r.value for r in self.collect(collector).records}

        self.assertEqual(values["government_bond_3y_yield"], Decimal("3.75"))

    def test_a_missing_treasury_yield_does_not_cost_the_market_breadth(self) -> None:
        collector, _ = self.build(
            prices={"000001": 1000, "000002": 1000, "000003": 1000},
            bond_rows=[{"iem_cd": "EN92313", "iem_nm": "국고채권(1년)", "ovrs_prpr": 3.33}],
        )
        fields = {r.field for r in self.collect(collector).records}

        self.assertNotIn("government_bond_3y_yield", fields)
        self.assertIn("advances", fields)

    def test_delisting_and_non_kospi_rows_leave_the_population(self) -> None:
        collector, _ = self.build(
            prices={"000001": 1200, "000002": 1200, "000003": 1200},
            metadata={
                "000002": {"sltr_yn": "Y"},              # 정리매매
                "000003": {"market": "코스닥", "group": "코스닥"},
            },
        )
        values = {r.field: r.value for r in self.collect(collector).records}

        self.assertEqual(values["eligible_kospi_count"], Decimal(1))
        self.assertEqual(values["advances"], Decimal(1))

    def test_partial_price_coverage_reports_nothing_rather_than_a_wrong_count(self) -> None:
        collector, _ = self.build(prices={"000001": 1200})

        with self.assertRaises(CollectorError) as raised:
            self.collect(collector)
        self.assertEqual(raised.exception.code, "stale_source")

    def test_a_past_date_is_refused_because_the_quote_is_always_now(self) -> None:
        collector, _ = self.build(prices={"000001": 1000, "000002": 1000, "000003": 1000})

        with self.assertRaises(CollectorError) as raised:
            self.collect(collector, target=date(2026, 8, 6))
        self.assertEqual(raised.exception.code, "stale_source")

    def test_values_are_provisional_and_never_final(self) -> None:
        for intraday, expected in ((True, "provisional_intraday"), (False, "provisional_close")):
            collector, _ = self.build(
                prices={"000001": 1000, "000002": 1000, "000003": 1000}, intraday=intraday
            )
            statuses = {r.status for r in self.collect(collector).records}
            self.assertEqual(statuses, {expected})


class NamuhClientTests(unittest.TestCase):
    def client(self, **kwargs) -> NamuhPlugClient:
        return NamuhPlugClient(
            "key", "secret", transport=FakeTransport(**kwargs), retry_delay=0, request_interval=0
        )

    def test_a_rejection_carried_in_a_200_body_becomes_an_error(self) -> None:
        """게이트웨이는 거절도 HTTP 200에 `rsp_cd`로 실어 보낸다."""

        client = self.client(rejected={"000009"})
        with self.assertRaises(CollectorError) as raised:
            client.current_price("000009")
        self.assertEqual(raised.exception.code, "stale_source")
        self.assertIn("조회할 수 없는 종목", str(raised.exception))

    def test_missing_credentials_are_named_before_any_request_goes_out(self) -> None:
        client = NamuhPlugClient("", "", transport=FakeTransport())
        with self.assertRaises(CollectorError) as raised:
            client.access_token()
        self.assertEqual(raised.exception.code, "collector_api_authorization_required")
        self.assertFalse(raised.exception.retryable)

    def test_the_token_content_type_carries_no_charset(self) -> None:
        """게이트웨이는 `; charset=UTF-8`이 붙으면 403 IGW40050으로 끊는다."""

        class Recording:
            def __init__(self) -> None:
                self.headers: list[Mapping[str, str]] = []

            def request(self, url, *, method="GET", form=None, json_body=None, headers=None):
                self.headers.append(dict(headers or {}))
                return json.dumps({"access_token": "t", "expires_in": 86400}).encode(), {}, url

        transport = Recording()
        client = NamuhPlugClient("key", "secret", transport=transport, request_interval=0)
        self.assertEqual(client.access_token(), "t")
        self.assertEqual(transport.headers[0]["Content-Type"], "application/x-www-form-urlencoded")

    def test_a_rejected_token_is_not_reused_on_the_next_call(self) -> None:
        class Rejecting:
            def request(self, url, *, method="GET", form=None, json_body=None, headers=None):
                raise CollectorError("collector_network_error", "no", source="나무증권",
                                     details={"http_status": 401, "response_body": '{"rsp_msg": "invalid key"}'})

        client = NamuhPlugClient("key", "secret", transport=Rejecting(), retry_delay=0, request_interval=0)
        with self.assertRaises(CollectorError) as raised:
            client.access_token()
        self.assertEqual(raised.exception.code, "collector_api_authorization_required")
        self.assertIn("invalid key", str(raised.exception))
        self.assertIsNone(client._token)


if __name__ == "__main__":
    unittest.main()
