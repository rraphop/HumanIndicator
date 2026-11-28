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
    run_today_provisional,
    select_target_date,
    today_provisional_request,
)
from collectors.toss_collector import TossBrokerageCollector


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
    def test_ordinary_run_switches_brokerage_collector_to_intraday_status(self) -> None:
        """일반 실행 뒤 붙는 오늘 단계도 현재가를 장중 원자료로 기록해야 한다."""

        target = date(2026, 8, 10)
        brokerage = TossBrokerageCollector(object())

        class Pipeline:
            collectors = {"toss_brokerage": brokerage}

            def run(self, day, **kwargs):
                self.seen_intraday = brokerage.intraday
                return PipelineOutcome(day, "intraday_provisional", 1, None, (), ())

        class Writer:
            @staticmethod
            def final_result_dates():
                return set()

        pipeline = Pipeline()
        result = run_today_provisional(
            pipeline, Writer(), (target, True),
            datetime(2026, 8, 10, 13, 0, tzinfo=SEOUL),
            progress=run_module.ProgressReporter(None),
        )

        self.assertTrue(pipeline.seen_intraday)
        self.assertEqual(brokerage.status, "provisional_intraday")
        self.assertEqual(result["status"], "intraday_provisional")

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

    def _gap_validation(self, *, intraday: bool):
        """옵션 거래대금 하나가 빠진 날의 검증 결과."""

        target, previous = date(2026, 7, 31), date(2026, 7, 30)
        calendar = TradingCalendar(trading_dates={target, previous})
        now = (
            datetime(2026, 7, 31, 11, 0, tzinfo=SEOUL) if intraday
            else datetime(2026, 7, 31, 19, 0, tzinfo=SEOUL)
        )
        records = [
            record for record in synthetic_history(target)
            if record.date == target and record.field != "call_option_value"
        ]
        previous_records = [
            record for record in synthetic_history(previous) if record.date == previous
        ]
        return RawDataValidator().validate(
            records,
            target_date=target,
            now=now,
            calendar=calendar,
            previous_records=previous_records,
            intraday=intraday,
        )

    def test_intraday_gap_is_reported_as_not_yet_published(self) -> None:
        validation = self._gap_validation(intraday=True)
        issue = next(i for i in validation.issues if i.field == "call_option_value")
        self.assertEqual(
            issue.message,
            "KRX가 아직 공개하지 않은 항목입니다.",
            "장중 결측을 수집 실패처럼 적으면 정상 실행이 고장으로 읽힙니다.",
        )

    def test_gap_after_the_close_is_still_reported_as_missing_raw_data(self) -> None:
        validation = self._gap_validation(intraday=False)
        issue = next(i for i in validation.issues if i.field == "call_option_value")
        self.assertEqual(issue.message, "필수 원자료가 없습니다.")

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

    def test_catch_up_promotes_newer_today_provisional_to_top_level_result(self) -> None:
        latest_final = date(2026, 8, 7)
        today = date(2026, 8, 10)
        now = datetime(2026, 8, 10, 21, 27, tzinfo=SEOUL)

        class Writer:
            @staticmethod
            def final_result_dates():
                return {latest_final}

        class Pipeline:
            collectors = {}

            @staticmethod
            def run(day, **kwargs):
                return PipelineOutcome(day, "provisional_close", 5, None, (), ())

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={latest_final}),
                latest_final, now, provisional_today=(today, False),
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 0)
        self.assertEqual(payload["date"], today.isoformat())
        self.assertEqual(payload["status"], "provisional_close")
        self.assertEqual(payload["attempt"], 5)
        self.assertEqual(payload["previous_date"], latest_final.isoformat())
        self.assertEqual(payload["previous_status"], "already_final")

    def test_catch_up_reports_why_today_has_no_provisional_value(self) -> None:
        """오늘 잠정치가 막히면 그 이유가 최상위로 올라와야 한다.

        어제 확정값은 이미 있으므로 확정 경로는 할 일이 없다고 끝난다. 그때
        오늘 단계의 실패를 payload 안쪽에만 넣어 두면, 앱은 최상위 status만
        읽어 "어제 확정값을 그대로 씁니다"라고만 적는다 -- 자료원이 거부당해
        오늘 값이 없는 날과, 오늘 계산할 것이 없던 날이 구분되지 않는다.
        """

        latest_final = date(2026, 8, 20)
        today = date(2026, 8, 21)
        now = datetime(2026, 8, 21, 15, 9, tzinfo=SEOUL)
        rejection = {
            "code": "collector_api_authorization_required",
            "collector": "toss_brokerage",
            "message": "토스증권이 접근을 거부했습니다(HTTP 403).",
            "details": {"http_status": 403, "server_reason": "IP address not allowed"},
        }

        class Writer:
            @staticmethod
            def final_result_dates():
                return {latest_final}

        class Pipeline:
            collectors = {}

            @staticmethod
            def run(day, **kwargs):
                return PipelineOutcome(day, "calculation_blocked", 2, None, (rejection,), ())

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={latest_final}),
                latest_final, now, provisional_today=(today, True),
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 2)
        self.assertEqual(payload["date"], today.isoformat())
        self.assertEqual(payload["status"], "calculation_blocked")
        self.assertEqual(payload["result"], None)
        self.assertEqual(payload["failures"], [rejection])
        self.assertEqual(payload["previous_date"], latest_final.isoformat())
        self.assertEqual(payload["previous_status"], "already_final")

    def test_catch_up_gives_a_reason_even_when_the_stage_only_raised(self) -> None:
        """예외 한 줄로 끝난 단계도 이유 없는 상태 이름만 남기면 안 된다."""

        latest_final = date(2026, 8, 20)
        today = date(2026, 8, 21)
        now = datetime(2026, 8, 21, 15, 9, tzinfo=SEOUL)

        class Writer:
            @staticmethod
            def final_result_dates():
                return {latest_final}

        class Pipeline:
            collectors = {}

            @staticmethod
            def run(day, **kwargs):
                raise RuntimeError("작업은 이미 최대 3회 실행되었습니다.")

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={latest_final}),
                latest_final, now, provisional_today=(today, False),
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 2)
        self.assertEqual(payload["status"], "blocked")
        self.assertEqual(len(payload["failures"]), 1)
        self.assertIn("최대 3회", payload["failures"][0]["message"])

    def test_catch_up_stays_quiet_when_today_is_already_final(self) -> None:
        """오늘이 이미 확정된 날에는 잠정치를 못 만들었다고 말할 일이 없다."""

        today = date(2026, 8, 21)
        now = datetime(2026, 8, 21, 19, 0, tzinfo=SEOUL)

        class Writer:
            @staticmethod
            def final_result_dates():
                return {today}

        class Pipeline:
            collectors = {}

            @staticmethod
            def run(day, **kwargs):
                raise AssertionError("확정된 날에는 잠정치 단계를 돌리면 안 됩니다.")

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={today}),
                today, now, provisional_today=(today, False),
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 0)
        self.assertEqual(payload["status"], "already_final")
        self.assertEqual(payload["date"], today.isoformat())

    def test_unpublished_latest_session_is_a_notice_not_a_failure(self) -> None:
        """KRX가 최신 세션을 아직 안 실은 것은 고장이 아니라 일정이다.

        그 날은 이미 증권사 자료로 만든 잠정치로 서 있고, 공개되는 대로 확정치가
        된다. 이것을 수집 실패로 내보내는 바람에, 아무 문제 없는 날마다 앱에
        붉은 "수집 중단" 경고가 떴다 -- 정작 그 날 값은 이미 계산돼 있는데도.
        """

        last_final = date(2026, 8, 20)
        pending_day = date(2026, 8, 21)
        now = datetime(2026, 8, 22, 0, 58, tzinfo=SEOUL)

        class PendingResult:
            status = "provisional_close"

            @staticmethod
            def as_dict():
                return {"date": pending_day.isoformat(), "fear_greed_score": 53.7, "status": "provisional_close"}

        class Writer:
            @staticmethod
            def final_result_dates():
                return {last_final}

            @staticmethod
            def load_result(day):
                return PendingResult() if day == pending_day else None

        class IndexCollector:
            @staticmethod
            def collect(day, retrieved_at=None):
                raise CollectorError("stale_source", "KRX Open API에 아직 없습니다.", source="KRX Open API")

        class Pipeline:
            collectors = {"krx_index": IndexCollector()}

            def __init__(self):
                self.progress_callback = None

            @staticmethod
            def run(day, **kwargs):
                raise AssertionError("공개되지 않은 세션을 다시 계산하려 들면 안 됩니다.")

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={last_final}),
                pending_day, now,
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 0, "기다림은 실패가 아니므로 실패 종료코드를 내면 안 됩니다.")
        self.assertEqual(payload["status"], "awaiting_krx_publication")
        self.assertEqual(payload["date"], pending_day.isoformat())
        self.assertEqual(payload["failures"], [])
        self.assertEqual(payload["pending_status"], "provisional_close")
        self.assertEqual(payload["result"]["fear_greed_score"], 53.7)

    def test_a_real_frontier_failure_still_blocks(self) -> None:
        """미공개가 아닌 이유로 막히면 그대로 실패로 알린다."""

        last_final = date(2026, 8, 20)
        target = date(2026, 8, 21)
        now = datetime(2026, 8, 22, 0, 58, tzinfo=SEOUL)

        class Writer:
            @staticmethod
            def final_result_dates():
                return {last_final}

        class IndexCollector:
            @staticmethod
            def collect(day, retrieved_at=None):
                raise CollectorError("collector_network_error", "연결 실패", source="KRX Open API")

        class Pipeline:
            collectors = {"krx_index": IndexCollector()}

            def __init__(self):
                self.progress_callback = None

        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = run_catch_up(
                Pipeline(), Writer(), TradingCalendar(trading_dates={last_final}),
                target, now,
            )

        payload = json.loads(output.getvalue())
        self.assertEqual(exit_code, 2)
        self.assertEqual(payload["status"], "catchup_blocked")
        self.assertEqual(payload["failures"][0]["code"], "collector_network_error")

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
            from services.fgi_calculator import FGICalculator
            records = synthetic_history(target)
            writer.upsert_raw(records)
            writer.upsert_result(FGICalculator().calculate(
                records, target_date=target, calculated_at=datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL),
                data_cutoff_at=datetime(2026, 8, 4, 15, 30, tzinfo=SEOUL), raw_snapshot_path="fixture"))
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

    def test_a_second_brokerage_failing_does_not_erase_the_first_ones_value(self) -> None:
        """값 없는 실패 자리표시자가 이미 받아 둔 잠정치를 지우면 안 된다."""

        target = date(2026, 8, 4)
        provisional = CollectorRecord(
            target, "advances", Decimal("480"), "토스증권", "dataset",
            datetime(2026, 8, 4, 15, 50, tzinfo=SEOUL), status="provisional_close",
        )
        failure = CollectorRecord(
            target, "advances", None, "나무증권", "", datetime(2026, 8, 4, 15, 51, tzinfo=SEOUL),
            status="collector_network_error",
        )
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            # 한 배치 안에서도, 배치를 나눠 써도 결과가 같아야 한다.
            writer.upsert_raw([provisional, failure])
            loaded = writer.load_raw_records()
            self.assertEqual(loaded[0].value, Decimal("480"))
            self.assertEqual(loaded[0].status, "provisional_close")

            writer.upsert_raw([failure])
            loaded = writer.load_raw_records()
            self.assertEqual(loaded[0].value, Decimal("480"))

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


class TodayProvisionalScheduleTests(unittest.TestCase):
    """오늘 잠정치는 개장해야 비로소 계산할 대상이 된다.

    자정을 넘긴 00:49에 돌린 계산이 오늘을 장중 잠정치 대상으로 잡아 개장 전
    증권사를 두드렸고, 그 연결 실패가 붉은 "자동 원자료 수집 중단"으로 올라왔다.
    """

    class Pipeline:
        collectors = {"toss_brokerage": object()}

    def test_no_request_before_session_opens(self) -> None:
        today = date(2026, 10, 2)
        calendar = TradingCalendar(trading_dates={today})
        for hour, minute in ((0, 49), (8, 59)):
            now = datetime(2026, 10, 2, hour, minute, tzinfo=SEOUL)
            self.assertIsNone(today_provisional_request(now, calendar, self.Pipeline()))

    def test_intraday_then_close_after_session_opens(self) -> None:
        today = date(2026, 10, 2)
        calendar = TradingCalendar(trading_dates={today})
        opened = datetime(2026, 10, 2, 9, 0, tzinfo=SEOUL)
        closed = datetime(2026, 10, 2, 15, 40, tzinfo=SEOUL)
        self.assertEqual(today_provisional_request(opened, calendar, self.Pipeline()), (today, True))
        self.assertEqual(today_provisional_request(closed, calendar, self.Pipeline()), (today, False))


if __name__ == "__main__":
    unittest.main()
