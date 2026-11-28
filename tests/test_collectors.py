from __future__ import annotations

import json
import gzip
import os
import tempfile
import unittest
import unittest.mock
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

from collectors.base import CollectorError, HTTPTransport
from collectors.bond_index_collector import BondIndexCollector
from collectors.ecos_rate_collector import ECOSRateCollector
from collectors.krx_client import KRXDataClient
from collectors.krx_derivatives_collector import KRXDerivativesCollector
from collectors.krx_index_collector import KRXIndexCollector
from collectors.krx_stock_collector import KRXStockCollector, StockObservation
from collectors.krx_vkopsi_collector import KRXVKOSPICollector
from collectors.remote_raw_collector import RemoteRawCollector
from services.trading_calendar import SEOUL


FIXTURES = Path(__file__).parent / "fixtures"


class CollectorParsingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.target = date(2026, 8, 4)
        self.retrieved = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)

    def test_krx_index_response_parsing(self) -> None:
        record = KRXIndexCollector.parse_rows(
            [{"TRD_DD": "2026/08/04", "CLSPRC_IDX": "6,358.95"}],
            target_date=self.target,
            field="kospi_close",
            series_name="KOSPI",
            retrieved_at=self.retrieved,
        )
        self.assertEqual(record.value, Decimal("6358.95"))
        self.assertEqual(record.status, "final")

    def test_krx_open_api_uses_auth_key_header_and_official_endpoint(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.requests = []

            def request(self, url, **kwargs):
                self.requests.append((url, kwargs))
                payload = {
                    "OutBlock_1": [
                        {"BAS_DD": "20260804", "IDX_NM": "코스피", "CLSPRC_IDX": "3,210.50"},
                        {"BAS_DD": "20260804", "IDX_NM": "코스피 200", "CLSPRC_IDX": "430.25"},
                    ]
                }
                return json.dumps(payload).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        client = KRXDataClient(transport=transport, open_api_auth_key="test-auth-key")
        collector = KRXIndexCollector(client)

        records = collector.collect(self.target, self.retrieved).records

        self.assertTrue(client.uses_open_api)
        self.assertEqual([record.value for record in records], [Decimal("3210.50"), Decimal("430.25")])
        self.assertEqual(len(transport.requests), 1, "동일한 지수 API 응답은 캐시해야 합니다.")
        url, request = transport.requests[0]
        self.assertEqual(url, "https://data-dbg.krx.co.kr/svc/apis/idx/kospi_dd_trd?basDd=20260804")
        self.assertEqual(request["headers"]["AUTH_KEY"], "test-auth-key")
        self.assertNotIn("test-auth-key", json.dumps(collector.collect(self.target, self.retrieved).raw_payload))

    def test_krx_open_api_stock_history_reuses_daily_cache(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.requested_dates = []

            def request(self, url, **kwargs):
                requested = url.rsplit("=", 1)[-1]
                self.requested_dates.append(requested)
                rows = [] if requested == "20260802" else [
                    {"BAS_DD": requested, "ISU_CD": "005930", "TDD_CLSPRC": "70,000", "CMPPREVDD_PRC": "100"}
                ]
                return json.dumps({"OutBlock_1": rows}).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        client = KRXDataClient(transport=transport, open_api_auth_key="test-auth-key")
        client._isin_to_short_code["KR7005930003"] = "005930"
        rows, _ = client.fetch_rows(
            client.stock_history_dataset,
            {"isuCd": "KR7005930003", "strtDd": "20260802", "endDd": "20260804"},
        )
        self.assertEqual([row["BAS_DD"] for row in rows], ["20260803", "20260804"])

        client.fetch_rows(
            client.stock_history_dataset,
            {"isuCd": "KR7005930003", "strtDd": "20260802", "endDd": "20260804"},
        )
        self.assertEqual(transport.requested_dates, ["20260802", "20260803", "20260804"])

    def test_krx_open_api_stock_history_shares_and_slides_all_stock_window(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.requested_dates = []

            def request(self, url, **kwargs):
                requested = url.rsplit("=", 1)[-1]
                self.requested_dates.append(requested)
                rows = [
                    {"BAS_DD": requested, "ISU_CD": "005930", "TDD_CLSPRC": "70,000", "CMPPREVDD_PRC": "100"},
                    {"BAS_DD": requested, "ISU_CD": "000660", "TDD_CLSPRC": "120,000", "CMPPREVDD_PRC": "200"},
                ]
                return json.dumps({"OutBlock_1": rows}).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        client = KRXDataClient(transport=transport, open_api_auth_key="test-auth-key")

        first_rows, _ = client.fetch_rows(
            client.stock_history_dataset,
            {"isuCd": "005930", "strtDd": "20260801", "endDd": "20260803"},
        )
        second_rows, _ = client.fetch_rows(
            client.stock_history_dataset,
            {"isuCd": "000660", "strtDd": "20260801", "endDd": "20260803"},
        )
        slid_rows, _ = client.fetch_rows(
            client.stock_history_dataset,
            {"isuCd": "005930", "strtDd": "20260802", "endDd": "20260804"},
        )

        self.assertEqual(transport.requested_dates, ["20260801", "20260802", "20260803", "20260804"])
        self.assertEqual(len(first_rows), 3)
        self.assertEqual(len(second_rows), 3)
        self.assertEqual([row["BAS_DD"] for row in slid_rows], ["20260802", "20260803", "20260804"])

    def test_krx_open_api_stock_rows_resume_from_disk_cache(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.calls = 0

            def request(self, url, **kwargs):
                self.calls += 1
                rows = [{"BAS_DD": "20260804", "ISU_CD": "005930", "TDD_CLSPRC": "70,000"}]
                return json.dumps({"OutBlock_1": rows}).encode(), {"Content-Type": "application/json"}, url

        class OfflineTransport:
            def request(self, url, **kwargs):
                raise AssertionError("디스크 캐시가 있으면 네트워크를 호출하면 안 됩니다.")

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            transport = Transport()
            first = KRXDataClient(
                transport=transport,
                open_api_auth_key="secret-must-not-be-cached",
                cache_directory=cache,
            )
            first_rows, _ = first.fetch_rows(
                "dbms/MDC/STAT/standard/MDCSTAT01501",
                {"trdDd": "20260804"},
            )
            second = KRXDataClient(
                transport=OfflineTransport(),
                open_api_auth_key="another-secret",
                cache_directory=cache,
            )
            second_rows, payload = second.fetch_rows(
                "dbms/MDC/STAT/standard/MDCSTAT01501",
                {"trdDd": "20260804"},
            )

            self.assertEqual(first_rows, second_rows)
            self.assertEqual(transport.calls, 1)
            self.assertEqual(payload["method"], "krx_open_api_disk_cache")
            cache_file = next(cache.rglob("*.json.gz"))
            with gzip.open(cache_file, "rt", encoding="utf-8") as handle:
                cached_text = handle.read()
            self.assertNotIn("secret-must-not-be-cached", cached_text)

    def test_krx_open_api_expired_empty_disk_cache_is_refetched(self) -> None:
        class EmptyTransport:
            def request(self, url, **kwargs):
                return json.dumps({"OutBlock_1": []}).encode(), {"Content-Type": "application/json"}, url

        class FreshTransport:
            def __init__(self) -> None:
                self.calls = 0

            def request(self, url, **kwargs):
                self.calls += 1
                rows = [{"BAS_DD": "20260805", "IDX_NM": "코스피", "CLSPRC_IDX": "6,598.26"}]
                return json.dumps({"OutBlock_1": rows}).encode(), {"Content-Type": "application/json"}, url

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            first = KRXDataClient(transport=EmptyTransport(), open_api_auth_key="key", cache_directory=cache)
            empty, _ = first._request_open_api("idx/kospi_dd_trd", "20260805", allow_empty=True)
            self.assertEqual(empty, [])
            cache_file = next(cache.rglob("20260805.json.gz"))
            os.utime(cache_file, (1, 1))

            transport = FreshTransport()
            second = KRXDataClient(transport=transport, open_api_auth_key="key", cache_directory=cache)
            refreshed, _ = second._request_open_api("idx/kospi_dd_trd", "20260805")

            self.assertEqual(transport.calls, 1)
            self.assertEqual(refreshed[0]["BAS_DD"], "20260805")

    def test_krx_open_api_retries_transient_network_failure(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.calls = 0

            def request(self, url, **kwargs):
                self.calls += 1
                if self.calls == 1:
                    raise CollectorError(
                        "collector_network_error",
                        "timed out",
                        source="KRX Open API",
                    )
                rows = [{"BAS_DD": "20260804", "IDX_NM": "코스피", "CLSPRC_IDX": "3,210.50"}]
                return json.dumps({"OutBlock_1": rows}).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        client = KRXDataClient(
            transport=transport,
            open_api_auth_key="test-auth-key",
            retry_delay=0,
        )
        rows, _ = client.fetch_rows(
            "dbms/MDC/STAT/standard/MDCSTAT00301",
            {"basDd": "20260804"},
        )
        self.assertEqual(len(rows), 1)
        self.assertEqual(transport.calls, 2)

    def test_krx_open_api_parsers_accept_official_field_names(self) -> None:
        option_records = KRXDerivativesCollector().parse_rows(
            [
                {"BAS_DD": "20260804", "PROD_NM": "코스피200 옵션", "RGHT_TP_NM": "PUT", "ACC_TRDVAL": "1,200"},
                {"BAS_DD": "20260804", "PROD_NM": "코스피200 옵션", "RGHT_TP_NM": "CALL", "ACC_TRDVAL": "2,400"},
            ],
            self.target,
            self.retrieved,
        )
        self.assertEqual({record.field: record.value for record in option_records}["put_option_value"], Decimal("1200"))

        vkospi = KRXVKOSPICollector.parse_rows(
            KRXVKOSPICollector(),
            [{"BAS_DD": "20260804", "IDX_NM": "코스피 200 변동성지수", "CLSPRC_IDX": "31.25"}],
            self.target,
            self.retrieved,
        )
        self.assertEqual(vkospi.value, Decimal("31.25"))

        bond = BondIndexCollector().parse_rows(
            [{"BAS_DD": "20260804", "BND_IDX_GRP_NM": "KTB 지수", "TOT_EARNG_IDX": "12,345.67"}],
            self.target,
            self.retrieved,
        )
        self.assertEqual(bond.value, Decimal("12345.67"))

    def test_vkospi_selects_only_exact_kospi_200_volatility_index(self) -> None:
        rows = [
            {"BAS_DD": "20210415", "IDX_NM": "코스피 200 변동성지수", "CLSPRC_IDX": "17.60"},
            {"BAS_DD": "20210415", "IDX_NM": "코스피 200 현선물 목표변동성 24% 지수", "CLSPRC_IDX": "2124.81"},
            {"BAS_DD": "20210415", "IDX_NM": "KRX 최소변동성지수", "CLSPRC_IDX": "7501.35"},
            {"BAS_DD": "20210415", "IDX_NM": "코스피 200 가치저변동성", "CLSPRC_IDX": "5622.61"},
            {"BAS_DD": "20210415", "IDX_NM": "코스피 200 변동성매칭 양매도지수", "CLSPRC_IDX": "1163.14"},
            {"BAS_DD": "20210415", "IDX_NM": "코스피 200 변동성추세 추종 양매도지수", "CLSPRC_IDX": "1143.01"},
        ]
        record = KRXVKOSPICollector().parse_rows(
            rows,
            date(2021, 4, 15),
            self.retrieved,
        )
        self.assertEqual(record.value, Decimal("17.60"))

    def test_krx_open_api_authorization_failure_has_distinct_code(self) -> None:
        class Transport:
            def request(self, url, **kwargs):
                raise CollectorError(
                    "collector_network_error",
                    "HTTP 403",
                    source="data-dbg.krx.co.kr",
                    details={"http_status": 403},
                )

        client = KRXDataClient(transport=Transport(), open_api_auth_key="invalid")
        with self.assertRaises(CollectorError) as raised:
            client.fetch_rows(
                "dbms/MDC/STAT/standard/MDCSTAT00301",
                {"basDd": "20260804"},
            )
        self.assertEqual(raised.exception.code, "collector_api_authorization_required")
        self.assertEqual(
            str(raised.exception),
            "KRX Open API가 접근을 거부했습니다(HTTP 403). 승인이 완료됐다면 인증키가 승인 계정에서 발급된 키인지 확인하세요.",
        )

    def test_krx_open_api_service_check_calls_all_six_without_cache(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.requests = []

            def request(self, url, **kwargs):
                self.requests.append((url, kwargs))
                row = {"BAS_DD": "20260804"}
                return json.dumps({"OutBlock_1": [row]}).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        client = KRXDataClient(transport=transport, open_api_auth_key="test-auth-key")
        client._request_open_api("idx/kospi_dd_trd", "20260804")

        result = client.check_open_api_services(self.target)

        self.assertEqual(result["status"], "connected")
        self.assertEqual(result["connected_count"], 6)
        self.assertEqual(len(result["services"]), 6)
        self.assertEqual(len(transport.requests), 7, "연동 확인은 기존 캐시와 별도로 6개를 모두 호출해야 합니다.")
        self.assertTrue(all(request[1]["headers"]["AUTH_KEY"] == "test-auth-key" for request in transport.requests))

    def test_krx_open_api_service_check_keeps_each_failure_separate(self) -> None:
        class Transport:
            def request(self, url, **kwargs):
                if "/drv/opt_bydd_trd" in url:
                    raise CollectorError(
                        "collector_network_error",
                        "HTTP 403",
                        source="data-dbg.krx.co.kr",
                        details={"http_status": 403},
                    )
                return json.dumps({"OutBlock_1": []}).encode(), {"Content-Type": "application/json"}, url

        client = KRXDataClient(transport=Transport(), open_api_auth_key="test-auth-key")

        result = client.check_open_api_services(self.target)

        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["connected_count"], 5)
        failed = [service for service in result["services"] if service["status"] == "failed"]
        self.assertEqual([service["id"] for service in failed], ["drv/opt_bydd_trd"])
        self.assertEqual(failed[0]["http_status"], 403)

    def test_krx_option_parser_sums_trade_value_all_contracts(self) -> None:
        rows = [
            {"TRD_DD": "20260804", "PROD_NM": "KOSPI 200", "RGHT_TP_NM": "풋", "ACC_TRDVAL": "1,200", "EXP_DD": "20260813"},
            {"TRD_DD": "20260804", "PROD_NM": "KOSPI 200", "RGHT_TP_NM": "풋", "ACC_TRDVAL": "800", "EXP_DD": "20260910"},
            {"TRD_DD": "20260804", "PROD_NM": "KOSPI 200", "RGHT_TP_NM": "콜", "ACC_TRDVAL": "2,500", "EXP_DD": "20260813"},
        ]
        records = KRXDerivativesCollector().parse_rows(rows, self.target, self.retrieved)
        by_field = {record.field: record.value for record in records}
        self.assertEqual(by_field["put_option_value"], Decimal(2000))
        self.assertEqual(by_field["call_option_value"], Decimal(2500))

    def test_ecos_response_parsing(self) -> None:
        payload = json.loads((FIXTURES / "ecos_2026-08-04.json").read_text(encoding="utf-8"))
        record = ECOSRateCollector.parse_historical_record(
            payload,
            self.target,
            "government_bond_3y_yield",
            "010200000",
            "국고채(3년)",
            self.retrieved,
        )
        self.assertEqual(record.value, Decimal("3.740"))
        self.assertEqual(record.unit, "percent")

    def test_ecos_range_response_selects_exact_target_date(self) -> None:
        payload = json.loads((FIXTURES / "ecos_2026-08-04.json").read_text(encoding="utf-8"))
        target_row = payload["StatisticSearch"]["row"][0]
        payload["StatisticSearch"]["row"] = [
            {**target_row, "TIME": "20260801", "DATA_VALUE": "3.111"},
            target_row,
            {**target_row, "TIME": "20260805", "DATA_VALUE": "3.999"},
        ]

        record = ECOSRateCollector.parse_historical_record(
            payload,
            self.target,
            "government_bond_3y_yield",
            "010200000",
            "국고채(3년)",
            self.retrieved,
        )

        self.assertEqual(record.value, Decimal("3.740"))

    def test_ecos_historical_request_uses_short_range_not_single_day(self) -> None:
        class Transport:
            def __init__(self) -> None:
                self.url = ""

            def request(self, url, **kwargs):
                self.url = url
                payload = json.loads((FIXTURES / "ecos_2026-08-04.json").read_text(encoding="utf-8"))
                return json.dumps(payload).encode(), {"Content-Type": "application/json"}, url

        transport = Transport()
        collector = ECOSRateCollector(transport=transport)
        collector.fetch_historical(self.target, "010200000")

        self.assertIn("/20260731/20260808/010200000", transport.url)

    def test_stock_observations_produce_high_low_and_breadth_counts(self) -> None:
        observations = [
            StockObservation("000001", "상승신고가", Decimal(300), Decimal(299), tuple([Decimal(100)] * 251 + [Decimal(300)]), False, False, "보통주", None),
            StockObservation("000002", "하락신저가", Decimal(50), Decimal(51), tuple([Decimal(100)] * 251 + [Decimal(50)]), False, False, "보통주", None),
            StockObservation("000003", "보합", Decimal(100), Decimal(100), tuple([Decimal(100)] * 252), False, False, "보통주", None),
        ]
        records = KRXStockCollector.aggregate_records(observations, self.target, self.retrieved)
        by_field = {record.field: record.value for record in records}
        self.assertEqual(by_field["new_high_count"], 2)
        self.assertEqual(by_field["new_low_count"], 2)
        self.assertEqual(by_field["advances"], 1)
        self.assertEqual(by_field["declines"], 1)
        self.assertEqual(by_field["unchanged"], 1)
        self.assertEqual(by_field["eligible_kospi_count"], 3)

    def test_optional_raw_api_uses_common_records_not_calculated_score(self) -> None:
        class Transport:
            def request(self, url, **kwargs):
                payload = {
                    "records": [
                        {"date": "2026-08-04", "field": "kospi_close", "value": "6358.95", "status": "final", "source": "KRX_API", "unit": "index_point"}
                    ]
                }
                return json.dumps(payload).encode(), {"Content-Type": "application/json"}, url

        batch = RemoteRawCollector("https://example.test/raw", transport=Transport()).collect(self.target, self.retrieved)
        self.assertEqual(batch.records[0].field, "kospi_close")
        self.assertEqual(batch.records[0].value, Decimal("6358.95"))
        self.assertIn("date=2026-08-04", batch.records[0].source_url_or_dataset + "?date=2026-08-04")


class HTTPTransportHeaderTests(unittest.TestCase):
    """자료원이 정한 Content-Type은 기본값이 덮어쓰지 않는다."""

    def sent_headers(self, **kwargs) -> dict[str, str]:
        captured: dict[str, str] = {}

        class FakeResponse:
            status = 200
            headers = {}

            def read(self):
                return b"{}"

            def geturl(self):
                return "https://example.test/"

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        def fake_urlopen(request, timeout=None):
            captured.update(request.headers)
            return FakeResponse()

        with unittest.mock.patch("urllib.request.OpenerDirector.open", lambda self, request, timeout=None: fake_urlopen(request, timeout)):
            HTTPTransport().request("https://example.test/", method="POST", **kwargs)
        # urllib normalises header names to Capitalised-Form.
        return {key.lower(): value for key, value in captured.items()}

    def test_the_default_form_content_type_carries_a_charset(self) -> None:
        headers = self.sent_headers(form={"grant_type": "client_credentials"})
        self.assertEqual(headers["content-type"], "application/x-www-form-urlencoded; charset=UTF-8")

    def test_a_declared_content_type_survives(self) -> None:
        headers = self.sent_headers(
            form={"grant_type": "client_credentials"},
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
        self.assertEqual(headers["content-type"], "application/x-www-form-urlencoded")

    def test_a_declared_content_type_survives_a_json_body(self) -> None:
        headers = self.sent_headers(
            json_body={"a": 1}, headers={"Content-Type": "application/json; charset=UTF-8"}
        )
        self.assertEqual(headers["content-type"], "application/json; charset=UTF-8")


if __name__ == "__main__":
    unittest.main()
