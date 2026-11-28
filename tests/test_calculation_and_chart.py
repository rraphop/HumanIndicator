from __future__ import annotations

import json
import sqlite3
import tempfile
import unittest
from contextlib import closing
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
            rows = writer.read_csv(Path(directory) / "kospi_fgi_v2_1_chart.csv")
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

    def test_app_database_keeps_each_components_actual_source_date(self) -> None:
        """전일 승계일을 대상일로 덮으면 앱의 완성도가 100%로 거짓 표시된다."""

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            database = root / "app.sqlite3"
            with closing(sqlite3.connect(database)) as connection:
                connection.execute(
                    """CREATE TABLE market_snapshots (
                    day_key TEXT PRIMARY KEY NOT NULL, timestamp REAL NOT NULL,
                    fear_greed_score REAL, fear_greed_status TEXT,
                    calculated_at REAL, data_cutoff_at REAL,
                    post_count INTEGER NOT NULL DEFAULT 0, data_source TEXT NOT NULL,
                    imported_at REAL NOT NULL, keyword_metrics BLOB NOT NULL,
                    source_metrics BLOB NOT NULL, hourly_metrics BLOB NOT NULL,
                    component_metrics BLOB NOT NULL
                    )"""
                )
            components = [
                {
                    "code": "S1", "score": 60, "raw_value": 1.1,
                    "percentile": 60, "source_date": "2026-08-10",
                },
                {
                    "code": "S4", "score": 40, "raw_value": 0.9,
                    "percentile": 60, "source_date": "2026-08-07",
                },
            ]
            row = {
                "date": "2026-08-10", "fear_greed_score": "50.0",
                "status": "intraday_provisional",
                "calculated_at": "2026-08-10T15:05:00+09:00",
                "data_cutoff_at": "2026-08-10T15:05:00+09:00",
                "data_source": "KRX|토스증권",
                "components_json": json.dumps(components),
            }

            ChartRefresher(ResultWriter(root), app_database_path=database)._upsert_app_database(row)

            with closing(sqlite3.connect(database)) as connection:
                encoded = connection.execute(
                    "SELECT CAST(component_metrics AS TEXT) FROM market_snapshots WHERE day_key = ?",
                    ("2026-08-10",),
                ).fetchone()[0]
            stored = json.loads(encoded)
            self.assertEqual([item["sourceDate"] for item in stored], ["2026-08-10", "2026-08-07"])

    def test_app_database_preserves_last_intraday_until_next_intraday_run(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            database = root / "app.sqlite3"
            with closing(sqlite3.connect(database)) as connection:
                connection.execute(
                    """CREATE TABLE market_snapshots (
                    day_key TEXT PRIMARY KEY NOT NULL, timestamp REAL NOT NULL,
                    fear_greed_score REAL, fear_greed_status TEXT,
                    calculated_at REAL, data_cutoff_at REAL,
                    post_count INTEGER NOT NULL DEFAULT 0, data_source TEXT NOT NULL,
                    imported_at REAL NOT NULL, keyword_metrics BLOB NOT NULL,
                    source_metrics BLOB NOT NULL, hourly_metrics BLOB NOT NULL,
                    component_metrics BLOB NOT NULL
                    )"""
                )
            refresher = ChartRefresher(ResultWriter(root), app_database_path=database)

            def row(day: str, status: str, score: float, calculated: str) -> dict[str, str]:
                return {
                    "date": day,
                    "fear_greed_score": str(score),
                    "status": status,
                    "calculated_at": calculated,
                    "data_cutoff_at": calculated if status == "intraday_provisional" else f"{day}T15:30:00+09:00",
                    "data_source": "KRX|토스증권",
                    "components_json": json.dumps([]),
                }

            refresher._upsert_app_database(row(
                "2026-08-10", "intraday_provisional", 47.2,
                "2026-08-10T14:58:12+09:00",
            ))
            refresher._upsert_app_database(row(
                "2026-08-10", "provisional_close", 50.9,
                "2026-08-10T21:05:54+09:00",
            ))

            with closing(sqlite3.connect(database)) as connection:
                stages = dict(connection.execute(
                    "SELECT stage,fear_greed_score FROM fear_greed_stage_snapshots"
                ).fetchall())
                current = connection.execute(
                    "SELECT fear_greed_score,fear_greed_status FROM market_snapshots WHERE day_key='2026-08-10'"
                ).fetchone()
            self.assertEqual(stages, {"intraday": 47.2, "close": 50.9})
            self.assertEqual(current, (50.9, "provisional_close"))

            # 같은 산출시각의 정정도 일별 값과 단계별 값에 함께 반영한다.
            refresher._upsert_app_database(row(
                "2026-08-10", "provisional_close", 51.3,
                "2026-08-10T21:05:54+09:00",
            ))
            with closing(sqlite3.connect(database)) as connection:
                stage_score = connection.execute(
                    "SELECT fear_greed_score FROM fear_greed_stage_snapshots WHERE stage='close'"
                ).fetchone()[0]
                daily_score = connection.execute(
                    "SELECT fear_greed_score FROM market_snapshots WHERE day_key='2026-08-10'"
                ).fetchone()[0]
            self.assertEqual((stage_score, daily_score), (51.3, 51.3))

            # 다음 날 장 종료 후 계산은 전날 장중 칸을 지우지 않는다.
            refresher._upsert_app_database(row(
                "2026-08-11", "provisional_close", 52.0,
                "2026-08-11T18:40:00+09:00",
            ))
            with closing(sqlite3.connect(database)) as connection:
                intraday = connection.execute(
                    "SELECT day_key,fear_greed_score FROM fear_greed_stage_snapshots WHERE stage='intraday'"
                ).fetchone()
            self.assertEqual(intraday, ("2026-08-10", 47.2))

            # 다음 거래일 장중 계산이 들어왔을 때만 장중 칸이 교체된다.
            refresher._upsert_app_database(row(
                "2026-08-11", "intraday_provisional", 49.1,
                "2026-08-11T10:15:03+09:00",
            ))
            with closing(sqlite3.connect(database)) as connection:
                intraday = connection.execute(
                    "SELECT day_key,fear_greed_score,data_cutoff_at FROM fear_greed_stage_snapshots WHERE stage='intraday'"
                ).fetchone()
            self.assertEqual(intraday[:2], ("2026-08-11", 49.1))
            self.assertEqual(
                intraday[2],
                datetime.fromisoformat("2026-08-11T10:15:03+09:00").timestamp(),
            )

    def test_unchanged_final_does_not_rewrite_fixed_history_row(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            database = root / "app.sqlite3"
            with closing(sqlite3.connect(database)) as connection:
                connection.execute(
                    """CREATE TABLE market_snapshots (
                    day_key TEXT PRIMARY KEY NOT NULL, timestamp REAL NOT NULL,
                    fear_greed_score REAL, fear_greed_status TEXT,
                    calculated_at REAL, data_cutoff_at REAL,
                    post_count INTEGER NOT NULL DEFAULT 0, data_source TEXT NOT NULL,
                    imported_at REAL NOT NULL, keyword_metrics BLOB NOT NULL,
                    source_metrics BLOB NOT NULL, hourly_metrics BLOB NOT NULL,
                    component_metrics BLOB NOT NULL
                    )"""
                )
            row = {
                "date": "2026-08-07", "fear_greed_score": "48.4",
                "status": "final", "calculated_at": "2026-08-10T04:55:34+09:00",
                "data_cutoff_at": "2026-08-07T15:30:00+09:00",
                "data_source": "ECOS|KRX", "components_json": "[]",
            }
            refresher = ChartRefresher(ResultWriter(root), app_database_path=database)
            refresher._upsert_app_database(row)
            with closing(sqlite3.connect(database)) as connection:
                first_imported_at = connection.execute(
                    "SELECT imported_at FROM market_snapshots WHERE day_key='2026-08-07'"
                ).fetchone()[0]
            refresher._upsert_app_database(row)
            with closing(sqlite3.connect(database)) as connection:
                second_imported_at = connection.execute(
                    "SELECT imported_at FROM market_snapshots WHERE day_key='2026-08-07'"
                ).fetchone()[0]
            self.assertEqual(first_imported_at, second_imported_at)


if __name__ == "__main__":
    unittest.main()
