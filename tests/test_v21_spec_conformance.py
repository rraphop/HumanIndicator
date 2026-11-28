"""Conformance to the user-supplied KOSPI FGI v2.1 specification.

All inputs are synthetic; temporary CLI binaries never register or install apps.
"""
from __future__ import annotations

import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from dataclasses import replace
from datetime import date, datetime, time
from decimal import Decimal
from fractions import Fraction
from pathlib import Path

from collectors.base import CollectorRecord
from services.chart_refresher import ChartRefresher
from services.fgi_calculator import FGICalculator
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL, TradingCalendar
from scripts.run_kospi_fgi import run_catch_up
from tests.helpers import synthetic_history

ROOT = Path(__file__).resolve().parents[1]
TARGET = date(2026, 8, 4)
NOW = datetime(2026, 8, 10, 19, tzinfo=SEOUL)


def calculate(records, target=TARGET, previous=None, **kwargs):
    return FGICalculator().calculate_provisional(
        records, target_date=target, calculated_at=NOW,
        data_cutoff_at=datetime.combine(target, time(15, 30), SEOUL),
        raw_snapshot_path="synthetic_conformance", previous_result=previous, **kwargs,
    )


class SpecConformanceTests(unittest.TestCase):
    def setUp(self):
        self.records = synthetic_history(TARGET, count=1436)
        self.days = sorted({r.date for r in self.records})
        self.previous = calculate(self.records, self.days[-2])

    def test_partial_history_preserves_sessions_and_unrelated_indicators(self):
        broken = [r for r in self.records if not (r.date == self.days[-10] and r.field == "corporate_aa_3y_yield")]
        engine = FGICalculator()
        self.assertEqual(len(engine._daily_rows(broken)), len(self.days))
        complete, partial = calculate(self.records), calculate(broken)
        for original, changed in zip(complete.components[:6], partial.components[:6]):
            self.assertEqual(original.raw_value, changed.raw_value)
            self.assertEqual(original.score, changed.score)

    def test_calendar_window_and_s7_match_independent_fraction_oracle(self):
        result = calculate(self.records)
        grouped = {}
        for r in self.records:
            grouped.setdefault(r.date, {})[r.field] = Fraction(r.value)
        start = date(2021, 8, 4)
        values = [(row['corporate_bbb_3y_yield'] - row['government_bond_3y_yield']) / 2
                  for day, row in sorted(grouped.items()) if start <= day <= TARGET]
        current = values[-1]
        percentile = (Fraction(sum(v < current for v in values)) + Fraction(sum(v == current for v in values), 2)) / len(values) * 100
        s7 = result.components[6]
        self.assertEqual(Fraction(s7.raw_value), current)
        self.assertAlmostEqual(float(s7.percentile), float(percentile), places=10)
        self.assertNotEqual(len(values), 1260)

    def test_vkospi_backup_and_bond_carry_are_used_by_real_calculation(self):
        for field, code in [('vkospi', 'S5'), ('ktb_total_return_index', 'S6')]:
            records = [r for r in self.records if not (r.date == TARGET and r.field == field)]
            result = calculate(records, previous=self.previous)
            component = next(c for c in result.components if c.code == code)
            self.assertTrue(component.is_fallback)
            self.assertNotEqual(component.raw_value, self.previous.components[int(code[1]) - 1].raw_value)
            self.assertTrue(component.note)
            if field == 'vkospi':
                self.assertEqual(result.status, 'provisional_close')

    def test_three_missing_components_hold_even_intraday(self):
        records = [r for r in self.records if not (r.date == TARGET and r.field in {'new_high_count','put_option_value','corporate_aa_3y_yield'})]
        result = calculate(records, previous=self.previous, intraday=True)
        self.assertEqual(result.status, 'carried_forward')
        self.assertEqual(result.fear_greed_score, self.previous.fear_greed_score)
        self.assertEqual(result.coverage, 0)
        self.assertTrue(all(c.is_fallback for c in result.components))

    def test_one_gap_final_can_refresh_chart_and_recover_sync(self):
        records = [r for r in self.records if not (r.date == TARGET and r.field == 'corporate_aa_3y_yield')]
        result = calculate(records, previous=self.previous)
        self.assertEqual(result.status, 'final')
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw(records); writer.upsert_result(result)
            self.assertEqual(ChartRefresher(writer).refresh(), TARGET)

    def test_all_missing_holds_previous_and_refreshes_without_invented_raw(self):
        records = [r for r in self.records if r.date != TARGET]
        result = calculate(records, previous=self.previous)
        self.assertEqual(result.status, 'carried_forward')
        self.assertEqual(result.fear_greed_score, self.previous.fear_greed_score)
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_raw(records)
            writer.upsert_result(result)
            self.assertEqual(ChartRefresher(writer).refresh(), TARGET)

    def test_observed_expiry_overrides_weekday_inference(self):
        records = [replace(r, metadata={**r.metadata, 'option_expiry_types':['weekly']})
                   if r.date == TARGET and r.field == 'put_option_value' else r for r in self.records]
        engine = FGICalculator()
        days = sorted(engine._daily_rows(records))
        self.assertIn(TARGET, engine._option_expiry_dates(days))
        self.assertEqual(engine._expiry_kinds[TARGET], ['weekly'])

    def test_zero_variance_expiry_outlier_is_corrected(self):
        days = self.days[-30:]
        values = [Decimal(1)] * len(days)
        expiry = max(i for i, day in enumerate(days) if day.weekday() == 3)
        values[expiry] = Decimal(9)
        adjusted, _ = FGICalculator()._expiry_adjusted_pcr(days, values)
        self.assertEqual(adjusted[expiry], 1)

    def test_catchup_does_not_skip_older_unfinished_day_or_ignore_force(self):
        from services.pipeline import PipelineOutcome
        pending = self.days[-2]
        class Pipeline:
            collectors = {}
            def __init__(self): self.calls = []
            def run(self, day, **options):
                self.calls.append((day, options)); return PipelineOutcome(day, 'provisional_close', 1, None, (), ())
        with tempfile.TemporaryDirectory() as directory:
            writer = ResultWriter(Path(directory))
            writer.upsert_result(replace(self.previous, status='provisional_close'))
            writer.upsert_result(calculate(self.records))
            pipeline = Pipeline()
            with redirect_stdout(io.StringIO()) as output:
                run_catch_up(pipeline, writer, TradingCalendar(trading_dates={pending,TARGET}), TARGET, NOW, force=True)
            self.assertEqual([day for day, _ in pipeline.calls], [pending, TARGET])
            self.assertTrue(all(not options['reuse_complete_raw'] for _, options in pipeline.calls))
            self.assertEqual(json.loads(output.getvalue())['status'], 'provisional_close')


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'Swift/macOS conformance runner')
class SwiftPythonParityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix='market-v21-parity-', suffix='.noindex')
        cls.directory = Path(cls.temp.name)
        runner = cls.directory / 'Parity.swift'
        runner.write_text(r'''import Foundation
@main struct Parity {
 static func main() throws {
  let result = try DataImporter().load(from: URL(fileURLWithPath: CommandLine.arguments[1]))
  let now = ISO8601DateFormatter().date(from: "2026-08-10T19:00:00+09:00")!
  let values = KOSPIFearGreedEngine.calculate(result.rawInputs, now: now).suffix(8)
  let rows: [[String: Any]] = values.map { value in
   ["date": DateKey.make(value.timestamp), "score": value.score as Any? ?? NSNull(),
    "status": value.status == .provisionalIntraday ? "intraday_provisional" : value.status.rawValue,
    "components": value.components.map { ["score": $0.score, "raw": $0.rawValue as Any? ?? NSNull()] }]
  }
  print(String(data: try JSONSerialization.data(withJSONObject: rows), encoding: .utf8)!)
 }
}
''')
        cls.binary = cls.directory / 'parity'
        sources = ['HumanIndicator/Models/IndicatorModels.swift'] + [f'HumanIndicator/Services/{name}.swift' for name in ['IndicatorEngine','DataImporter','SentimentAnalyzer']]
        subprocess.run(['swiftc','-parse-as-library','-module-cache-path',str(cls.directory/'cache'),*sources,str(runner),'-o',str(cls.binary)], cwd=ROOT, check=True, capture_output=True, text=True)

    @classmethod
    def tearDownClass(cls): cls.temp.cleanup()

    def compare(self, records, target=TARGET):
        rows = {}
        for r in records:
            row = rows.setdefault(r.date.isoformat(), {'date':r.date.isoformat()})
            row[r.field] = str(r.value) if r.value is not None else None
            if r.status == 'provisional_intraday': row['is_intraday'] = True
            if r.status == 'provisional_close': row['status'] = r.status
        path = self.directory/'input.json'
        path.write_text(json.dumps({'records':list(rows.values())}))
        result = json.loads(subprocess.check_output([str(self.binary),str(path)], text=True))
        swift = next(row for row in result if row['date'] == target.isoformat())
        days = sorted({r.date for r in records if r.date <= target})
        previous = None
        for day in days[-4:]:
            previous = calculate(records, day, previous=previous,
                                 intraday=any(r.date == day and r.status == 'provisional_intraday' for r in records),
                                 provisional_close=any(r.date == day and r.status == 'provisional_close' for r in records))
        self.assertEqual(swift['status'], previous.status)
        self.assertEqual(swift['score'], float(previous.fear_greed_score))
        for actual, expected in zip(swift['components'], previous.components):
            self.assertAlmostEqual(actual['score'], float(expected.score), places=8)
            self.assertAlmostEqual(actual['raw'], float(expected.raw_value), places=8)

    def test_shared_vectors(self):
        original = synthetic_history(TARGET, count=1440)
        cases = [set(), {'corporate_aa_3y_yield'}, {'advances'}, {'new_high_count','corporate_aa_3y_yield'},
                 {'new_high_count','put_option_value','corporate_aa_3y_yield'}, {'vkospi'}, {'ktb_total_return_index'}]
        for missing in cases:
            with self.subTest(missing=missing):
                self.compare([r for r in original if not (r.date == TARGET and r.field in missing)])

    def test_intraday_and_supplementary_close(self):
        original = synthetic_history(TARGET, count=1440)
        for status in ['provisional_intraday','provisional_close']:
            with self.subTest(status=status):
                self.compare([replace(r,status=status) if r.date == TARGET else r for r in original])

    def test_expiry_with_and_without_next_day(self):
        target = date(2026,8,6)
        original = synthetic_history(date(2026,8,7),count=1440)
        calls = next(r.value for r in original if r.date == target and r.field == 'call_option_value')
        modified = [replace(r,value=calls*9) if r.date == target and r.field == 'put_option_value' else r for r in original]
        self.compare(modified, target=target)
        self.compare([r for r in modified if r.date <= target], target=target)
