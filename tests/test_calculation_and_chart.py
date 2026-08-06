from __future__ import annotations

import json
import tempfile
import unittest
from dataclasses import replace
from datetime import date, datetime, time
from pathlib import Path

from services.chart_refresher import ChartRefresher
from services.fgi_calculator import FGICalculationError, FGICalculator
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL
from tests.helpers import synthetic_history


FIXTURES = Path(__file__).parent / "fixtures"


class CalculationAndChartTests(unittest.TestCase):
    def setUp(self) -> None:
        self.target = date(2026, 8, 4)
        self.calculated_at = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
        self.cutoff = datetime.combine(self.target, time(15, 30), SEOUL)
        self.records = synthetic_history(self.target)

    def calculate(self):
        return FGICalculator().calculate(
            self.records,
            target_date=self.target,
            calculated_at=self.calculated_at,
            data_cutoff_at=self.cutoff,
            raw_snapshot_path="tests/fixtures/2026-08-04_synthetic_determinism.json",
        )

    def test_same_fixed_raw_produces_identical_components_and_result(self) -> None:
        fixture = json.loads((FIXTURES / "2026-08-04_synthetic_determinism.json").read_text(encoding="utf-8"))
        self.assertEqual(fixture["fixture_type"], "synthetic_determinism_only")
        first = self.calculate()
        second = self.calculate()
        self.assertEqual(first.fear_greed_score, second.fear_greed_score)
        self.assertEqual(first.components, second.components)
        self.assertEqual(float(first.fear_greed_score), fixture["expected"]["fear_greed_score"])
        for component in first.components:
            self.assertAlmostEqual(float(component.score), fixture["expected"][component.code], places=12)

    def test_observed_august_fourth_fixture_stays_blocked_when_options_missing(self) -> None:
        fixture = json.loads((FIXTURES / "2026-08-04_observed_raw.json").read_text(encoding="utf-8"))
        self.assertIsNone(fixture["fields"]["put_option_value"])
        self.assertIsNone(fixture["fields"]["call_option_value"])
        incomplete = [record for record in self.records if not (record.date == self.target and record.field in {"put_option_value", "call_option_value"})]
        with self.assertRaises(FGICalculationError):
            FGICalculator().calculate(
                incomplete,
                target_date=self.target,
                calculated_at=self.calculated_at,
                data_cutoff_at=self.cutoff,
                raw_snapshot_path=str(FIXTURES / "2026-08-04_observed_raw.json"),
            )

    def test_graph_cache_uses_latest_final_result(self) -> None:
        result = self.calculate()
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw(self.records)
            writer.upsert_result(result)
            refreshed = ChartRefresher(writer).refresh()
            self.assertEqual(refreshed, self.target)
            rows = writer._read_csv(Path(directory) / "kospi_fgi_v2_1_chart.csv")
            self.assertEqual(rows[-1]["date"], self.target.isoformat())
            self.assertEqual(rows[-1]["status"], "final")

    def test_graph_refresh_allows_raw_data_ahead_during_catch_up(self) -> None:
        result = self.calculate()
        next_day = self.target.replace(day=self.target.day + 1)
        next_records = [
            replace(record, date=next_day)
            for record in self.records
            if record.date == self.target
        ]
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw([*self.records, *next_records])
            writer.upsert_result(result)

            refreshed = ChartRefresher(writer).refresh()

            self.assertEqual(refreshed, self.target)


if __name__ == "__main__":
    unittest.main()
