"""Regression tests for the 2026-11-28 app review.

None of these touch the S1~S7 formula. They cover how a run is scheduled,
reported, and recovered when something around the calculation goes wrong.
"""

from __future__ import annotations

import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import date, datetime
from pathlib import Path
from unittest.mock import patch

import scripts.run_kospi_fgi as run_module
from scripts.run_kospi_fgi import run_catch_up
from services.chart_refresher import ChartRefreshError
from services.fgi_calculator import FGICalculator
from services.pipeline import DailyFGIPipeline, PipelineOutcome
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL, TradingCalendar
from tests.helpers import synthetic_history


FIRST_FINAL = date(2026, 7, 31)
OLD_GAP = date(2026, 8, 3)
LAST_FINAL = date(2026, 8, 5)
TARGET = date(2026, 8, 6)
NOW = datetime(2026, 8, 6, 19, 0, tzinfo=SEOUL)


class _Writer:
    @staticmethod
    def final_result_dates():
        return {FIRST_FINAL, LAST_FINAL}


class _Pipeline:
    collectors: dict = {}

    def __init__(self, statuses):
        self.statuses = statuses
        self.progress_callback = None
        self.calls: list[date] = []

    def run(self, day, **kwargs):
        self.calls.append(day)
        status = self.statuses.get(day, "final")
        failures = () if status == "final" else ({"code": status, "message": "자료원이 그날을 더는 제공하지 않습니다."},)
        return PipelineOutcome(day, status, 1, None, failures, ())


class CatchUpGapTests(unittest.TestCase):
    def _run(self, statuses):
        pipeline = _Pipeline(statuses)
        calendar = TradingCalendar(trading_dates={FIRST_FINAL, OLD_GAP, LAST_FINAL})
        output = io.StringIO()
        with redirect_stdout(output):
            code = run_catch_up(pipeline, _Writer(), calendar, TARGET, NOW)
        return code, json.loads(output.getvalue()), pipeline

    def test_failing_historical_gap_does_not_block_the_latest_day(self) -> None:
        """과거 미완료일 하나가 계속 실패해도 최신 거래일은 계산되어야 한다."""

        code, payload, pipeline = self._run({OLD_GAP: "validation_failed"})

        self.assertEqual(pipeline.calls, [OLD_GAP, TARGET])
        self.assertEqual(payload["calculated_dates"], [TARGET.isoformat()])
        self.assertEqual(payload["status"], "catchup_partial")
        self.assertEqual(code, 2)
        self.assertTrue(any(OLD_GAP.isoformat() in item["message"] for item in payload["failures"]))

    def test_failure_on_the_latest_day_still_stops_the_run(self) -> None:
        code, payload, _ = self._run({TARGET: "validation_failed"})

        self.assertEqual(code, 2)
        self.assertEqual(payload["status"], "catchup_blocked")
        self.assertEqual(payload["date"], TARGET.isoformat())

    def test_all_days_succeeding_reports_the_last_status(self) -> None:
        code, payload, _ = self._run({})

        self.assertEqual(code, 0)
        self.assertEqual(payload["status"], "final")
        self.assertEqual(payload["calculated_dates"], [OLD_GAP.isoformat(), TARGET.isoformat()])


class ProcessBoundaryTests(unittest.TestCase):
    def test_unexpected_exception_becomes_a_json_answer_for_the_app(self) -> None:
        output, errors = io.StringIO(), io.StringIO()
        with patch.object(run_module, "main", side_effect=ValueError("bad value")):
            with redirect_stdout(output), redirect_stderr(errors):
                code = run_module.run_main()

        payload = json.loads(output.getvalue())
        self.assertEqual(code, 2)
        self.assertEqual(payload["status"], "worker_failed")
        self.assertIn("ValueError: bad value", payload["message"])
        self.assertIn("Traceback", errors.getvalue())


class AlreadyFinalResyncTests(unittest.TestCase):
    def test_failed_graph_resync_of_an_existing_final_is_reported_not_raised(self) -> None:
        target = date(2026, 8, 4)
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            records = synthetic_history(target)
            writer.upsert_raw(records)
            writer.upsert_result(FGICalculator().calculate(
                records, target_date=target,
                calculated_at=datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL),
                data_cutoff_at=datetime(2026, 8, 4, 15, 30, tzinfo=SEOUL),
                raw_snapshot_path="fixture",
            ))
            pipeline = DailyFGIPipeline(
                collectors={}, calendar=TradingCalendar(trading_dates={target}), writer=writer,
            )
            pipeline._write_json_atomic(
                pipeline.state_path, {target.isoformat(): {"attempts": 1, "last_status": "final"}},
            )
            with patch.object(pipeline.chart_refresher, "refresh", side_effect=ChartRefreshError("앱 SQLite 잠김")):
                outcome = pipeline.run(target, now=datetime(2026, 8, 4, 18, 30, tzinfo=SEOUL))

            self.assertEqual(outcome.status, "chart_refresh_failed")
            self.assertIsNotNone(outcome.result)
            self.assertEqual(outcome.result.status, "final")
            self.assertEqual(outcome.failures[0]["code"], "chart_refresh_failed")


class HolidayListTests(unittest.TestCase):
    def test_year_end_closure_and_new_year_are_listed(self) -> None:
        calendar = TradingCalendar.from_files(None, Path(__file__).resolve().parents[1] / "Data" / "krx_holidays.csv")
        self.assertFalse(calendar.is_krx_trading_day(date(2026, 12, 31), allow_unconfirmed_weekday=True))
        self.assertFalse(calendar.is_krx_trading_day(date(2027, 1, 1), allow_unconfirmed_weekday=True))
        self.assertEqual(calendar.expected_previous_trading_day(date(2027, 1, 4)), date(2026, 12, 30))


if __name__ == "__main__":
    unittest.main()
