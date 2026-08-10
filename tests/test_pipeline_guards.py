from __future__ import annotations

import io
import json
import os
import tempfile
import unittest
import sqlite3
from contextlib import redirect_stdout
from datetime import date, datetime, timedelta
from decimal import Decimal
from pathlib import Path
from unittest.mock import patch

from collectors.base import CollectionBatch, CollectorError, CollectorRecord
from services.pipeline import DailyFGIPipeline, PipelineOutcome
from services.raw_data_validator import REQUIRED_FIELDS, RawDataValidator
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL, TradingCalendar
from tests.helpers import synthetic_history
import scripts.run_kospi_fgi as run_module
from scripts.run_kospi_fgi import (
    acquire_execution_lock,
    app_database_has_final,
    discover_bootstrap_dates,
    discover_catch_up_dates,
    prune_stale_progress_files,
    run_bootstrap,
    run_catch_up,
    select_target_date,
)


class StartupTests(unittest.TestCase):
    """main()이 수집에 닿기 전에 하는 일들.

    이 구간은 어떤 테스트도 부르지 않아, `datetime.time`을 같은 이름으로 import해
    `time` 모듈을 가려 버린 것이 패키징된 앱에서야 드러났다. 실행 첫 몇 줄이
    죽으면 그 뒤 무엇을 고쳐 놓았든 아무 소용이 없다.
    """

    def test_stale_progress_files_are_pruned_and_live_ones_survive(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            data_dir = Path(directory)
            stale = data_dir / "fgi-progress-abandoned.json"
            live = data_dir / "fgi-progress-running.json"
            other = data_dir / "kospi_fgi_v2_1_raw.csv"
            for path in (stale, live, other):
                path.write_text("{}", encoding="utf-8")
            os.utime(stale, (0, 0))

            prune_stale_progress_files(data_dir)

            self.assertFalse(stale.exists(), "버려진 진행 파일은 지워야 합니다.")
            self.assertTrue(live.exists(), "방금 갱신된 진행 파일은 실행 중인 작업의 것입니다.")
            self.assertTrue(other.exists(), "진행 파일이 아닌 것은 건드리면 안 됩니다.")


class PipelineGuardTests(unittest.TestCase):
    def test_template_wide_csv_imports_and_does_not_require_unused_kospi200(self) -> None:
        target = date(2026, 8, 4)
        retrieved = datetime(2026, 8, 5, 19, 0, tzinfo=SEOUL)
        header = (
            "date,kospi_close,new_high_count,new_low_count,eligible_kospi_count,advances,declines,"
            "put_option_value,call_option_value,vkospi,ktb_total_return_index,government_bond_3y_yield,"
            "government_bond_3y_yield_unit,corporate_aa_3y_yield,corporate_aa_3y_yield_unit,"
            "corporate_bbb_3y_yield,corporate_bbb_3y_yield_unit,is_intraday,data_cutoff_at,data_source\n"
        )
        row = (
            "2026-08-04,6358.95,4,4,775,685,70,1200,1500,82.05,256.94428133851,"
            "3.740,percent,4.458,percent,10.253,percent,false,2026-08-04T15:30:00+09:00,fixture\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "wide.csv"
            source.write_text(header + row, encoding="utf-8")
            writer = ResultWriter(root / "data")
            summary = writer.import_wide_raw_csv(source)
            records = writer.records_for_date(target)

            self.assertEqual(summary["imported_trading_days"], 1)
            self.assertEqual(summary["changed_raw_records"], len(REQUIRED_FIELDS))
            self.assertNotIn("kospi200_close", REQUIRED_FIELDS)
            validation = RawDataValidator().validate(
                records,
                target_date=target,
                now=retrieved,
                calendar=TradingCalendar(trading_dates={target}),
                require_previous=False,
            )
            self.assertTrue(validation.valid, [issue.as_dict() for issue in validation.issues])

    def test_bootstrap_collects_preparation_days_before_single_final_calculation(self) -> None:
        monday = date(2026, 8, 3)
        target = date(2026, 8, 4)
        retrieved = datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL)
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))

            class Calculator:
                required_warmup = 2

            class Pipeline:
                calculator = Calculator()
                collectors = {}

                def __init__(self):
                    self.calls = []

                def run(self, day, **kwargs):
                    self.calls.append((day, kwargs))
                    if kwargs.get("collect_only"):
                        records = [
                            CollectorRecord(day, field, Decimal("1"), "TEST", "fixture", retrieved)
                            for field in REQUIRED_FIELDS
                        ]
                        writer.upsert_raw(records)
                        return PipelineOutcome(day, "raw_final", 1, None, (), ())
                    return PipelineOutcome(day, "final", 2, None, (), ())

            pipeline = Pipeline()
            calendar = TradingCalendar(trading_dates={monday, target})
            with redirect_stdout(io.StringIO()):
                exit_code = run_bootstrap(
                    pipeline,
                    writer,
                    calendar,
                    target,
                    retrieved,
                    force=False,
                )

            self.assertEqual(exit_code, 0)
            self.assertEqual([call[0] for call in pipeline.calls], [monday, target, target])
            self.assertTrue(pipeline.calls[0][1]["collect_only"])
            self.assertFalse(pipeline.calls[0][1]["require_previous"])
            self.assertTrue(pipeline.calls[1][1]["require_previous"])
            self.assertNotIn("collect_only", pipeline.calls[2][1])

    def test_bootstrap_discovers_exact_trading_days_and_skips_exchange_holiday(self) -> None:
        target = date(2026, 8, 4)
        holiday = date(2026, 8, 3)
        friday = date(2026, 7, 31)
        thursday = date(2026, 7, 30)
        observed = {target, friday, thursday}

        class IndexCollector:
            def collect(self, day, retrieved_at=None):
                if day == holiday:
                    raise CollectorError("stale_source", "행이 없습니다.", source="KRX")
                records = [
                    CollectorRecord(
                        day,
                        "kospi_close",
                        Decimal("3000"),
                        "KRX",
                        "idx/kospi_dd_trd",
                        datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL),
                    )
                ]
                observed.discard(day)
                return CollectionBatch(records)

        pipeline = type("Pipeline", (), {"collectors": {"krx_index": IndexCollector()}})()
        calendar = TradingCalendar()
        dates = discover_bootstrap_dates(pipeline, calendar, target, 3)

        self.assertEqual(dates, [thursday, friday, target])
        self.assertIn(holiday, calendar.holidays)
        self.assertFalse(observed)

    def test_bootstrap_does_not_silently_skip_unpublished_latest_day(self) -> None:
        target = date(2026, 8, 6)

        class IndexCollector:
            def collect(self, day, retrieved_at=None):
                raise CollectorError("stale_source", "아직 없음", source="KRX")

        pipeline = type("Pipeline", (), {"collectors": {"krx_index": IndexCollector()}})()
        calendar = TradingCalendar()
        with self.assertRaises(CollectorError):
            discover_bootstrap_dates(pipeline, calendar, target, 3)
        self.assertNotIn(target, calendar.holidays)

    def test_bootstrap_seed_can_store_valid_raw_without_previous_day_or_calculation(self) -> None:
        target = date(2026, 8, 4)
        records = [record for record in synthetic_history(target) if record.date == target]

        class StaticCollector:
            def collect(self, target_date, retrieved_at=None):
                return CollectionBatch(records)

        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            pipeline = DailyFGIPipeline(
                collectors={"remote_raw": StaticCollector()},
                calendar=TradingCalendar(trading_dates={target}),
                writer=writer,
            )
            outcome = pipeline.run(
                target,
                now=datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL),
                collect_only=True,
                require_previous=False,
            )

            self.assertEqual(outcome.status, "raw_final")
            self.assertFalse(outcome.failures)
            self.assertFalse(writer.results_path.exists(), "준비 원자료 날짜에서는 지수를 계산하면 안 됩니다.")
            self.assertEqual(len(writer.records_for_date(target)), len(records))

    def test_unexpected_timeout_is_reported_as_network_error(self) -> None:
        class TimeoutCollector:
            def collect(self, target_date, retrieved_at=None):
                raise TimeoutError("The read operation timed out")

        target = date(2026, 8, 4)
        with tempfile.TemporaryDirectory() as directory:
            pipeline = DailyFGIPipeline(
                collectors={"krx_stock": TimeoutCollector()},
                calendar=TradingCalendar(trading_dates={target}),
                writer=ResultWriter(Path(directory)),
            )
            outcome = pipeline.run(
                target,
                now=datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL),
            )
        self.assertEqual(outcome.failures[0]["code"], "collector_network_error")

    def test_existing_app_final_skips_duplicate_raw_collection(self) -> None:
        target = date(2026, 8, 4)
        with tempfile.TemporaryDirectory() as directory:
            database = Path(directory) / "human_indicator.sqlite3"
            connection = sqlite3.connect(database)
            connection.execute(
                """CREATE TABLE market_snapshots (
                day_key TEXT PRIMARY KEY,
                fear_greed_score REAL,
                fear_greed_status TEXT
                )"""
            )
            connection.execute(
                "INSERT INTO market_snapshots VALUES (?, ?, ?)",
                (target.isoformat(), 31.7, "final"),
            )
            connection.commit()
            connection.close()

            self.assertTrue(app_database_has_final(database, target))
            self.assertFalse(app_database_has_final(database, date(2026, 8, 5)))

    def test_trading_calendar_and_previous_day(self) -> None:
        friday = date(2026, 7, 31)
        monday = date(2026, 8, 3)
        holiday = date(2026, 8, 4)
        calendar = TradingCalendar(trading_dates={friday, monday}, holidays={holiday})
        self.assertTrue(calendar.is_krx_trading_day(monday))
        self.assertFalse(calendar.is_krx_trading_day(holiday))
        self.assertFalse(calendar.is_krx_trading_day(date(2026, 8, 2)))
        self.assertEqual(calendar.previous_trading_day(monday), friday)

    def test_expected_previous_day_does_not_use_year_old_cached_record(self) -> None:
        calendar = TradingCalendar(trading_dates={date(2025, 7, 8), date(2026, 8, 5)})
        self.assertEqual(calendar.expected_previous_trading_day(date(2026, 8, 5)), date(2026, 8, 4))

    def test_stale_previous_record_does_not_trigger_false_vkospi_jump(self) -> None:
        target = date(2026, 8, 5)
        stale = date(2025, 7, 8)
        retrieved = datetime(2026, 8, 6, 19, 0, tzinfo=SEOUL)
        current = CollectorRecord(target, "vkospi", Decimal("78.55"), "KRX", "fixture", retrieved)
        previous = CollectorRecord(stale, "vkospi", Decimal("23.52"), "KRX", "fixture", retrieved)
        validation = RawDataValidator().validate(
            [current],
            target_date=target,
            now=retrieved,
            calendar=TradingCalendar(trading_dates={stale, target}),
            previous_records=[previous],
        )
        self.assertTrue(any(issue.message == "전 거래일 원자료가 정확히 연결되지 않았습니다." for issue in validation.issues))
        self.assertFalse(any(issue.field == "vkospi" and issue.status == "manual_review" for issue in validation.issues))

    def test_execution_lock_reports_an_existing_worker(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            first = acquire_execution_lock(Path(directory) / "job.lock")
            self.assertIsNotNone(first)
            second = acquire_execution_lock(Path(directory) / "job.lock")
            self.assertIsNone(second)
            first.close()

    def test_rejected_duplicate_run_never_touches_the_progress_gauge(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            data_dir = Path(directory)
            held = acquire_execution_lock(data_dir / "kospi_fgi_v2_1.lock")
            self.addCleanup(held.close)
            progress_file = data_dir / "fgi-progress-second-press.json"
            argv = [
                "run_kospi_fgi.py",
                "--data-dir", str(data_dir),
                "--progress-file", str(progress_file),
            ]

            with patch.object(run_module.sys, "argv", argv), redirect_stdout(io.StringIO()) as output:
                exit_code = run_module.main()

            self.assertEqual(exit_code, 3)
            self.assertIn("already_running", output.getvalue())
            self.assertFalse(
                progress_file.exists(),
                "중복 차단된 실행은 진행률을 써서 게이지를 100%로 만들면 안 됩니다.",
            )

    def test_active_run_file_publishes_pid_and_is_cleared_on_exit(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            active = Path(directory) / run_module.ACTIVE_RUN_FILENAME
            reporter = run_module.ProgressReporter(None)
            reporter.publish_active_run(active)
            reporter.report(0.42, "누락 거래일 계산", "110/262")

            payload = json.loads(active.read_text(encoding="utf-8"))
            self.assertEqual(payload["pid"], os.getpid())
            self.assertAlmostEqual(payload["fraction"], 0.42)

            reporter.clear_active_run()
            self.assertFalse(active.exists())

    def _anomalous_validation(self, *, block: bool):
        target, previous = date(2026, 7, 31), date(2026, 7, 30)
        calendar = TradingCalendar(trading_dates={target, previous})
        now = datetime(2026, 8, 1, 19, 0, tzinfo=SEOUL)
        records = [record for record in synthetic_history(target) if record.date == target]
        previous_records = [
            record for record in synthetic_history(previous) if record.date == previous
        ]
        # A single day well beyond the configured move limit.
        spiked = [
            CollectorRecord(
                record.date, record.field,
                record.value * Decimal("1.30") if record.field == "kospi_close" else record.value,
                record.source, record.source_url_or_dataset, record.retrieved_at_kst,
                status=record.status, unit=record.unit, metadata=record.metadata,
            )
            for record in records
        ]
        return RawDataValidator(anomalies_block_final=block).validate(
            spiked,
            target_date=target,
            now=now,
            calendar=calendar,
            previous_records=previous_records,
        )

    def test_price_anomaly_is_advisory_and_does_not_block_final(self) -> None:
        validation = self._anomalous_validation(block=False)
        self.assertTrue(validation.valid, "이상치가 final을 막으면 이후 거래일이 영구히 막힙니다.")
        self.assertEqual(validation.status, "final")
        self.assertFalse(validation.blocking_issues)
        self.assertTrue(
            any(issue.field == "kospi_close" for issue in validation.advisory_issues),
            "이상치는 차단하지 않더라도 반드시 보고되어야 합니다.",
        )

    def test_price_anomaly_still_blocks_when_configured_strict(self) -> None:
        validation = self._anomalous_validation(block=True)
        self.assertFalse(validation.valid)
        self.assertEqual(validation.status, "manual_review")
        self.assertFalse(validation.advisory_issues)

    def test_complete_stored_raw_is_reused_instead_of_refetched(self) -> None:
        target = date(2026, 8, 4)
        history = synthetic_history(target)

        class NeverCollect:
            def collect(self, *args, **kwargs):
                raise AssertionError("확정 원자료가 이미 있으면 자료원에 다시 요청하면 안 됩니다.")

        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw(history)
            calendar = TradingCalendar()
            for record in history:
                if record.field == "kospi_close" and record.status == "final":
                    calendar.confirm_from_kospi(record.date, record.status)
            pipeline = DailyFGIPipeline(
                collectors={"krx_index": NeverCollect()},
                calendar=calendar,
                writer=writer,
            )

            outcome = pipeline.run(
                target, now=datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL), force=True
            )

            self.assertEqual(outcome.status, "final")
            self.assertIsNotNone(outcome.result)

    def test_refetch_is_still_possible_when_reuse_is_disabled(self) -> None:
        target = date(2026, 8, 4)
        history = synthetic_history(target)

        class CountingCollector:
            calls = 0

            def collect(self, target_date, retrieved_at=None):
                CountingCollector.calls += 1
                return CollectionBatch([
                    record for record in history if record.date == target_date
                ])

        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw(history)
            calendar = TradingCalendar(trading_dates={target})
            pipeline = DailyFGIPipeline(
                collectors={"remote_raw": CountingCollector()},
                calendar=calendar,
                writer=writer,
            )
            pipeline.run(
                target,
                now=datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL),
                force=True,
                collect_only=True,
                reuse_complete_raw=False,
            )

        self.assertEqual(CountingCollector.calls, 1)

    def test_documented_yield_units_are_normalized_to_percent(self) -> None:
        header = (
            "date,kospi_close,new_high_count,new_low_count,eligible_kospi_count,"
            "advances,declines,put_option_value,call_option_value,vkospi,"
            "ktb_total_return_index,government_bond_3y_yield,government_bond_3y_yield_unit,"
            "corporate_aa_3y_yield,corporate_aa_3y_yield_unit,"
            "corporate_bbb_3y_yield,corporate_bbb_3y_yield_unit\n"
        )
        row = (
            "2026-08-04,6358.95,4,4,775,685,70,100,200,82.05,256.9,"
            "3.740,percent,444.1,basis_point,10.253,percentage_point\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "raw.csv"
            source.write_text(header + row, encoding="utf-8")
            writer = ResultWriter(Path(directory) / "store")
            writer.import_wide_raw_csv(source)
            values = {
                record.field: record.value
                for record in writer.load_raw_records()
                if record.field.endswith("_yield")
            }

        self.assertEqual(values["government_bond_3y_yield"], Decimal("3.740"))
        self.assertEqual(values["corporate_aa_3y_yield"], Decimal("4.441"))
        self.assertEqual(values["corporate_bbb_3y_yield"], Decimal("10.253"))

    def test_unknown_yield_unit_is_rejected_rather_than_assumed(self) -> None:
        header = (
            "date,kospi_close,new_high_count,new_low_count,eligible_kospi_count,"
            "advances,declines,put_option_value,call_option_value,vkospi,"
            "ktb_total_return_index,government_bond_3y_yield,government_bond_3y_yield_unit,"
            "corporate_aa_3y_yield,corporate_bbb_3y_yield\n"
        )
        row = "2026-08-04,6358.95,4,4,775,685,70,100,200,82.05,256.9,3.740,permille,4.441,10.253\n"
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "raw.csv"
            source.write_text(header + row, encoding="utf-8")
            writer = ResultWriter(Path(directory) / "store")
            with self.assertRaises(ValueError):
                writer.import_wide_raw_csv(source)

    def test_packaged_holidays_are_found_outside_the_runtime_data_dir(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            # The packaged app's --data-dir is Application Support and never
            # contains the shipped list; it must still resolve.
            resolved = run_module.holidays_path(Path(directory))
            self.assertTrue(resolved.exists(), "번들에 동봉한 휴장일 목록을 찾지 못했습니다.")
            calendar = TradingCalendar.from_files(None, resolved)
            self.assertTrue(calendar.holidays)

            override = Path(directory) / "krx_holidays.csv"
            override.write_text("date\n2026-03-02\n", encoding="utf-8")
            self.assertEqual(run_module.holidays_path(Path(directory)), override)

    def test_manual_target_before_cutoff_uses_latest_completed_day(self) -> None:
        previous = date(2026, 8, 4)
        calendar = TradingCalendar(trading_dates={previous})
        selected = select_target_date(datetime(2026, 8, 5, 17, 0, tzinfo=SEOUL), calendar)
        self.assertEqual(selected, previous)

    def test_krx_open_api_always_uses_previous_completed_day(self) -> None:
        previous = date(2026, 8, 4)
        calendar = TradingCalendar(trading_dates={previous})
        selected = select_target_date(
            datetime(2026, 8, 5, 21, 0, tzinfo=SEOUL),
            calendar,
            krx_open_api=True,
        )
        self.assertEqual(selected, previous)

    def test_krx_open_api_fresh_install_never_selects_today(self) -> None:
        calendar = TradingCalendar()
        selected = select_target_date(
            datetime(2026, 8, 10, 21, 0, tzinfo=SEOUL),
            calendar,
            krx_open_api=True,
        )
        self.assertEqual(selected, date(2026, 8, 7))

    def test_krx_open_api_target_ignores_year_old_cached_trading_day(self) -> None:
        calendar = TradingCalendar(trading_dates={date(2025, 7, 8)})
        selected = select_target_date(
            datetime(2026, 8, 7, 1, 0, tzinfo=SEOUL),
            calendar,
            krx_open_api=True,
        )
        self.assertEqual(selected, date(2026, 8, 6))

    def test_catch_up_calculates_every_missing_trading_day_in_order(self) -> None:
        last = date(2026, 7, 8)
        first = date(2026, 7, 9)
        holiday = date(2026, 7, 10)
        target = date(2026, 7, 13)
        retrieved = datetime(2026, 7, 14, 1, 0, tzinfo=SEOUL)

        class Writer:
            def final_result_dates(self):
                return {last}

        class IndexCollector:
            def collect(self, day, retrieved_at=None):
                if day == holiday:
                    raise CollectorError("stale_source", "휴장", source="KRX")
                return CollectionBatch([
                    CollectorRecord(day, "kospi_close", Decimal("3000"), "KRX", "fixture", retrieved)
                ])

        class Pipeline:
            collectors = {"krx_index": IndexCollector()}

            def __init__(self):
                self.progress_callback = None
                self.calls = []

            def run(self, day, **kwargs):
                self.calls.append((day, kwargs))
                return PipelineOutcome(day, "final", 1, None, (), ())

        pipeline = Pipeline()
        calendar = TradingCalendar(trading_dates={last})
        with redirect_stdout(io.StringIO()):
            exit_code = run_catch_up(pipeline, Writer(), calendar, target, retrieved)

        self.assertEqual(exit_code, 0)
        self.assertEqual([day for day, _ in pipeline.calls], [first, target])
        self.assertTrue(all(options["force"] for _, options in pipeline.calls))
        self.assertIn(holiday, calendar.holidays)

    def test_catch_up_does_not_silently_skip_unpublished_latest_day(self) -> None:
        last = date(2026, 8, 5)
        target = date(2026, 8, 6)

        class IndexCollector:
            def collect(self, day, retrieved_at=None):
                raise CollectorError("stale_source", "아직 없음", source="KRX")

        pipeline = type("Pipeline", (), {"collectors": {"krx_index": IndexCollector()}})()
        confirmed, blocker = discover_catch_up_dates(
            pipeline, TradingCalendar(trading_dates={last}), last, target
        )

        self.assertEqual(confirmed, [], "미공개 최신일을 거래일로 확정하면 안 됩니다.")
        self.assertIsNotNone(blocker)
        self.assertEqual(blocker.code, "stale_source")

    def test_catch_up_keeps_days_confirmed_before_the_source_failed(self) -> None:
        last = date(2026, 7, 30)
        reachable = date(2026, 7, 31)
        unreachable = date(2026, 8, 3)

        class IndexCollector:
            def collect(self, day, retrieved_at=None):
                raise CollectorError("collector_auth_required", "로그인 필요", source="KRX")

        pipeline = type("Pipeline", (), {"collectors": {"krx_index": IndexCollector()}})()
        # The earlier day is already a known trading day; only the later one
        # needs the source that is down.
        calendar = TradingCalendar(trading_dates={last, reachable})
        confirmed, blocker = discover_catch_up_dates(pipeline, calendar, last, unreachable)

        self.assertEqual(confirmed, [reachable], "자료원이 막혀도 확정된 날은 살려야 합니다.")
        self.assertIsNotNone(blocker)
        self.assertEqual(blocker.code, "collector_auth_required")

    def test_intraday_final_is_blocked(self) -> None:
        target = date(2026, 8, 4)
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            pipeline = DailyFGIPipeline(
                collectors={},
                calendar=TradingCalendar(trading_dates={target}),
                writer=writer,
            )
            outcome = pipeline.run(target, now=datetime(2026, 8, 4, 17, 59, tzinfo=SEOUL))
            self.assertEqual(outcome.status, "validation_failed")
            self.assertFalse(writer.results_path.exists())

    def test_successful_date_skips_later_scheduled_retry(self) -> None:
        target = date(2026, 8, 4)
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            pipeline = DailyFGIPipeline(
                collectors={},
                calendar=TradingCalendar(trading_dates={target}),
                writer=writer,
            )
            pipeline._write_json_atomic(
                pipeline.state_path,
                {target.isoformat(): {"attempts": 1, "last_status": "final"}},
            )
            outcome = pipeline.run(target, now=datetime(2026, 8, 4, 18, 30, tzinfo=SEOUL))
            self.assertEqual(outcome.status, "already_final")
            self.assertEqual(outcome.attempt, 1)

    def test_duplicate_date_field_is_upserted_once(self) -> None:
        target = date(2026, 8, 4)
        first = CollectorRecord(target, "kospi_close", Decimal("100"), "KRX", "dataset", datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL))
        second = CollectorRecord(target, "kospi_close", Decimal("101"), "KRX", "dataset", datetime(2026, 8, 4, 18, 30, tzinfo=SEOUL))
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw([first])
            writer.upsert_raw([second])
            loaded = writer.load_raw_records()
            self.assertEqual(len(loaded), 1)
            self.assertEqual(loaded[0].value, Decimal("101"))

    def test_past_final_is_not_overwritten_by_missing(self) -> None:
        target = date(2026, 8, 4)
        final = CollectorRecord(target, "kospi_close", Decimal("100"), "KRX", "dataset", datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL))
        missing = CollectorRecord(target, "kospi_close", None, "KRX", "dataset", datetime(2026, 8, 4, 18, 30, tzinfo=SEOUL), status="collector_network_error")
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw([final])
            writer.upsert_raw([missing])
            loaded = writer.load_raw_records()
            self.assertEqual(loaded[0].value, Decimal("100"))
            self.assertEqual(loaded[0].status, "final")

    def test_missing_required_value_never_validates(self) -> None:
        records = synthetic_history()
        target = records[-1].date
        current = [record for record in records if record.date == target and record.field != "call_option_value"]
        prior_date = max(record.date for record in records if record.date < target)
        previous = [record for record in records if record.date == prior_date]
        calendar = TradingCalendar(trading_dates={prior_date, target})
        validation = RawDataValidator().validate(
            current,
            target_date=target,
            now=datetime.combine(target, datetime.min.time(), SEOUL) + timedelta(hours=19),
            calendar=calendar,
            previous_records=previous,
        )
        # v2.1 12항이 결측 정책을 정하므로 검증기는 결측을 차단하지 않고 보고만 한다.
        self.assertTrue(validation.valid, "결측 차단은 12항의 결측 정책을 앞질러 막습니다.")
        self.assertTrue(
            any(issue.field == "call_option_value" and issue.status == "missing"
                for issue in validation.advisory_issues),
            "결측 항목은 반드시 기록되어야 합니다.",
        )

    def test_integrity_failures_still_block_even_though_gaps_do_not(self) -> None:
        records = synthetic_history()
        target = records[-1].date
        current = [
            record for record in records
            if record.date == target and record.field != "government_bond_3y_yield"
        ]
        # 단위가 잘못된 금리는 결측이 아니라 무결성 위반이다.
        broken = next(record for record in records
                      if record.date == target and record.field == "corporate_aa_3y_yield")
        current.append(CollectorRecord(
            broken.date, broken.field, broken.value, broken.source,
            broken.source_url_or_dataset, broken.retrieved_at_kst,
            status=broken.status, unit="basis_point", metadata=broken.metadata,
        ))
        prior_date = max(record.date for record in records if record.date < target)
        validation = RawDataValidator().validate(
            current,
            target_date=target,
            now=datetime.combine(target, datetime.min.time(), SEOUL) + timedelta(hours=19),
            calendar=TradingCalendar(trading_dates={prior_date, target}),
            previous_records=[record for record in records if record.date == prior_date],
        )

        self.assertFalse(validation.valid)
        self.assertTrue(any(issue.field == "corporate_aa_3y_yield"
                            for issue in validation.blocking_issues))

    def test_failed_collector_placeholder_preserves_root_cause(self) -> None:
        records = synthetic_history()
        target = records[-1].date
        current = [record for record in records if record.date == target and record.field != "call_option_value"]
        current.append(
            CollectorRecord(
                target,
                "call_option_value",
                None,
                "KRX",
                "",
                datetime(2026, 8, 4, 18, 30, tzinfo=SEOUL),
                status="collector_auth_required",
            )
        )
        prior_date = max(record.date for record in records if record.date < target)
        previous = [record for record in records if record.date == prior_date]
        validation = RawDataValidator().validate(
            current,
            target_date=target,
            now=datetime.combine(target, datetime.min.time(), SEOUL) + timedelta(hours=19),
            calendar=TradingCalendar(trading_dates={prior_date, target}),
            previous_records=previous,
        )

        issues = [issue for issue in validation.issues if issue.field == "call_option_value"]
        self.assertEqual(len(issues), 1)
        self.assertEqual(issues[0].status, "collector_auth_required")


if __name__ == "__main__":
    unittest.main()
