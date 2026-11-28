"""잠정치 두 단계가 파이프라인 끝까지 실제로 나오는지.

`test_provisional.py`는 계산기만 본다. 이 파일은 그 앞을 본다. 계산기가 보조
자료원 값과 장중 현재가를 받아들이도록 만들어 두고도, 검증기가 "필수 원자료가
final이 아니다"로 막고 수집 실패가 그 앞에서 또 막는 바람에 두 단계 모두
계산기에 닿지 못했다. 확정 경로는 그대로여야 하므로, 메울 것이 없는 구멍은
여전히 그날을 막는다는 것도 함께 확인한다.
"""

from __future__ import annotations

import tempfile
import unittest
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

from collectors.base import CollectionBatch, CollectorError, CollectorRecord
from services.fgi_calculator import FGICalculator
from services.pipeline import DailyFGIPipeline
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL, TradingCalendar
from tests.helpers import synthetic_history, weekday_dates_ending


TARGET = date(2026, 8, 4)
PREVIOUS = date(2026, 8, 3)
#: 증권사가 실제로 줄 수 있는 것. S1·S2·S3만 이걸로 채워진다.
BROKERAGE_FIELDS = (
    "kospi_close", "new_high_count", "new_low_count",
    "eligible_kospi_count", "advances", "declines",
)
KRX_ONLY_FIELDS = (
    "put_option_value", "call_option_value", "vkospi", "ktb_total_return_index",
    "government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield",
)


class StubCollector:
    """대상일 레코드를 주어진 status로 내놓거나, 통째로 실패한다."""

    def __init__(self, records: list[CollectorRecord] | None = None, *, error: CollectorError | None = None) -> None:
        self.records = records or []
        self.error = error

    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch:
        if self.error is not None:
            raise self.error
        return CollectionBatch(records=list(self.records), raw_payload={})


class ProvisionalPipelineTests(unittest.TestCase):
    def setUp(self) -> None:
        # 대상일 하루 앞까지만 확정 이력으로 깔아 둔다. 대상일은 수집기가 만든다.
        self.history = [
            record for record in synthetic_history(TARGET, count=FGICalculator.required_warmup + 1)
            if record.date < TARGET
        ]
        self.target_fixture = {
            record.field: record
            for record in synthetic_history(TARGET, count=FGICalculator.required_warmup + 1)
            if record.date == TARGET
        }
        self.trading_days = set(weekday_dates_ending(TARGET, count=FGICalculator.required_warmup + 1))

    def make(self, directory: str, collectors: dict[str, object]) -> tuple[DailyFGIPipeline, ResultWriter]:
        writer = ResultWriter(Path(directory))
        writer.upsert_raw(self.history)
        calendar = TradingCalendar(trading_dates=set(self.trading_days))
        pipeline = DailyFGIPipeline(
            collectors=collectors,
            calendar=calendar,
            writer=writer,
            # 그래프 갱신은 앱 DB 이야기라 여기서 볼 것이 없다.
            chart_refresher=type("NoRefresh", (), {"refresh": lambda self, records=None: TARGET})(),
        )
        # 대상일 직전 거래일의 확정 결과가 있어야 결측 구성요소를 이어받는다.
        previous = FGICalculator().calculate(
            self.history, target_date=PREVIOUS, calculated_at=datetime(2026, 8, 3, 18, 10, tzinfo=SEOUL),
            data_cutoff_at=datetime(2026, 8, 3, 15, 30, tzinfo=SEOUL), raw_snapshot_path="fixture",
        )
        writer.upsert_result(previous)
        return pipeline, writer

    def records(self, fields: tuple[str, ...], status: str, retrieved: datetime) -> list[CollectorRecord]:
        return [
            CollectorRecord(
                TARGET, field, self.target_fixture[field].value, "토스증권" if status != "final" else "KRX",
                "stub", retrieved, status=status, unit=self.target_fixture[field].unit,
                metadata=dict(self.target_fixture[field].metadata),
            )
            for field in fields
        ]

    def test_intraday_three_gaps_hold_previous_index(self) -> None:
        """장중: S1·S2·S3만 확보되면 결측 기준을 넘어 전일 지수를 유지한다."""

        now = datetime(2026, 8, 4, 13, 30, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                # 장중에는 거래소가 아무것도 공개하지 않는다. 정상적인 상황이다.
                "krx_derivatives": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_vkopsi": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "toss_brokerage": StubCollector(self.records(BROKERAGE_FIELDS, "provisional_intraday", now)),
            })
            outcome = pipeline.run(TARGET, now=now, intraday=True)

            self.assertEqual(outcome.status, "carried_forward")
            self.assertIsNotNone(outcome.result)
            assert outcome.result is not None
            self.assertEqual(outcome.result.status, "carried_forward")
            self.assertEqual(outcome.result.data_cutoff_at, now)
            # S1·S2·S3는 당일 값, 나머지 넷은 전 거래일 점수를 이어받는다.
            self.assertEqual(set(outcome.result.carried_forward_codes), {"S1", "S2", "S3", "S4", "S5", "S6", "S7"})
            self.assertEqual(
                [component.code for component in outcome.result.components if not component.is_fallback],
                [],
            )
            stored = writer.load_result(TARGET)
            self.assertIsNotNone(stored)
            assert stored is not None
            self.assertEqual(stored.status, "carried_forward")

    def test_intraday_three_gaps_do_not_invent_a_moving_index(self) -> None:
        """장중에도 결측 기준을 넘으면 현재가 변동과 무관하게 전일 지수를 유지한다."""

        now = datetime(2026, 8, 4, 13, 30, tzinfo=SEOUL)
        scores = []
        for bump in (Decimal("0"), Decimal("120")):
            with tempfile.TemporaryDirectory() as directory:
                live = self.records(BROKERAGE_FIELDS, "provisional_intraday", now)
                live = [
                    CollectorRecord(
                        record.date, record.field,
                        (record.value or Decimal(0)) + bump if record.field == "kospi_close" else record.value,
                        record.source, record.source_url_or_dataset, record.retrieved_at_kst,
                        status=record.status, unit=record.unit, metadata=record.metadata,
                    )
                    for record in live
                ]
                pipeline, _ = self.make(directory, {"toss_brokerage": StubCollector(live)})
                outcome = pipeline.run(TARGET, now=now, intraday=True)
                assert outcome.result is not None
                scores.append(outcome.result.fear_greed_score)

        self.assertEqual(scores[0], scores[1], "v2.1 12항은 장중에도 결측 3개 이상이면 전일 지수를 유지한다.")

    def test_post_close_brokerage_values_produce_the_close_provisional(self) -> None:
        """장 종료 후: KRX 미공개분을 증권사 종가로 메우면 잠정치가 나온다."""

        now = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                # 지수·종목 집계는 아직 안 나왔고, 나머지 KRX 자료는 나왔다.
                "krx_index": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_stock": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_derivatives": StubCollector(self.records(("put_option_value", "call_option_value"), "final", now)),
                "krx_vkopsi": StubCollector(self.records(("vkospi",), "final", now)),
                "bond_index": StubCollector(self.records(("ktb_total_return_index",), "final", now)),
                "ecos_rate": StubCollector(self.records(
                    ("government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"), "final", now,
                )),
                "toss_brokerage": StubCollector(self.records(BROKERAGE_FIELDS, "provisional_close", now)),
            })
            outcome = pipeline.run(TARGET, now=now)

            self.assertEqual(outcome.status, "provisional_close")
            assert outcome.result is not None
            self.assertEqual(outcome.result.data_cutoff_at, datetime(2026, 8, 4, 15, 30, tzinfo=SEOUL))
            # 결측이 아니라 확정 아닌 자료를 쓴 것이므로 일곱 구성요소가 다 당일 값이다.
            self.assertEqual(outcome.result.carried_forward_codes, ())
            self.assertEqual(outcome.result.coverage, Decimal("100.0"))
            self.assertEqual(writer.load_result(TARGET).status, "provisional_close")  # type: ignore[union-attr]

    def test_post_close_carries_unpublished_krx_components_but_keeps_todays_close(self) -> None:
        """당일 Open API가 비어도 종가 기반 S1~S3로 장 종료 후 잠정치를 만든다."""

        now = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                "krx_index": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_stock": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_derivatives": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_vkopsi": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "bond_index": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "toss_brokerage": StubCollector(self.records(BROKERAGE_FIELDS, "provisional_close", now)),
            })

            outcome = pipeline.run(TARGET, now=now, provisional_close=True)

            self.assertEqual(outcome.status, "carried_forward")
            self.assertIsNotNone(outcome.result)
            assert outcome.result is not None
            self.assertEqual(set(outcome.result.carried_forward_codes), {"S1", "S2", "S3", "S4", "S5", "S6", "S7"})
            self.assertEqual(outcome.result.coverage, Decimal("0"))
            self.assertEqual(writer.load_result(TARGET).status, "carried_forward")  # type: ignore[union-attr]

    def test_a_failed_source_is_missing_not_corrupt(self) -> None:
        """자료원 하나가 쉬어 가도 그날이 '자료 오염'으로 분류되면 안 된다.

        수집 실패는 값 없는 자리표시자를 남긴다. 그 자리표시자에는 단위도 계열
        식별자도 없으니, 단위·계열 무결성 검사가 그것까지 세면 결측이어야 할 날이
        차단 사유가 되어 잠정치가 나올 길이 막힌다.
        """

        now = datetime(2026, 8, 4, 13, 30, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, _ = self.make(directory, {
                # 금리와 국고채 TR을 주는 자료원이 통째로 실패한 상황.
                "ecos_rate": StubCollector(error=CollectorError("collector_source_error", "미공개", source="ECOS")),
                "bond_index": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "toss_brokerage": StubCollector(self.records(BROKERAGE_FIELDS, "provisional_intraday", now)),
            })
            outcome = pipeline.run(TARGET, now=now, intraday=True)

            corruption = [
                issue for issue in outcome.validation_issues
                if issue["status"] == "validation_failed"
            ]
            self.assertEqual(corruption, [], "값이 없는 자리표시자를 무결성 위반으로 세면 안 됩니다.")
            self.assertEqual(outcome.status, "carried_forward")

    def test_an_uncovered_failure_still_blocks_the_day(self) -> None:
        """확정 경로 불변: 아무도 메우지 못한 구멍은 그대로 그날을 막는다."""

        now = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                "krx_index": StubCollector(self.records(("kospi_close",), "final", now)),
                "krx_stock": StubCollector(self.records(
                    ("new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines"), "final", now,
                )),
                # VKOSPI는 증권사가 줄 수 없다. 이 실패는 여전히 치명적이다.
                "krx_vkopsi": StubCollector(error=CollectorError("stale_source", "미공개", source="KRX")),
                "krx_derivatives": StubCollector(self.records(("put_option_value", "call_option_value"), "final", now)),
                "bond_index": StubCollector(self.records(("ktb_total_return_index",), "final", now)),
                "ecos_rate": StubCollector(self.records(
                    ("government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"), "final", now,
                )),
            })
            outcome = pipeline.run(TARGET, now=now)

            self.assertNotIn(outcome.status, {"final", "provisional_close", "intraday_provisional"})
            self.assertIsNone(outcome.result)
            self.assertIsNone(writer.load_result(TARGET))

    def test_complete_official_raw_still_produces_a_final(self) -> None:
        """확정 경로 불변: 전부 확정 원자료면 그대로 확정치가 나온다."""

        now = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                "krx_all": StubCollector(self.records(BROKERAGE_FIELDS + KRX_ONLY_FIELDS, "final", now)),
            })
            outcome = pipeline.run(TARGET, now=now)

            self.assertEqual(outcome.status, "final")
            self.assertEqual(writer.load_result(TARGET).status, "final")  # type: ignore[union-attr]

    def test_intraday_never_replaces_a_confirmed_day(self) -> None:
        now = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            pipeline, writer = self.make(directory, {
                "krx_all": StubCollector(self.records(BROKERAGE_FIELDS + KRX_ONLY_FIELDS, "final", now)),
            })
            self.assertEqual(pipeline.run(TARGET, now=now).status, "final")
            confirmed = writer.load_result(TARGET)

            pipeline.collectors = {
                "toss_brokerage": StubCollector(self.records(BROKERAGE_FIELDS, "provisional_intraday", now)),
            }
            pipeline.run(TARGET, now=now, force=True, intraday=True)

            still = writer.load_result(TARGET)
            assert confirmed is not None and still is not None
            self.assertEqual(still.status, "final")
            self.assertEqual(still.fear_greed_score, confirmed.fear_greed_score)


if __name__ == "__main__":
    unittest.main()
