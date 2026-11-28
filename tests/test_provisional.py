from __future__ import annotations

import unittest
from datetime import date, datetime
from decimal import Decimal

from services.fgi_calculator import FGICalculationError, FGICalculator
from services.trading_calendar import SEOUL
from tests.helpers import synthetic_history


TARGET = date(2026, 8, 4)
PREVIOUS = date(2026, 8, 3)
NOW = datetime(2026, 8, 4, 19, 0, tzinfo=SEOUL)


class ProvisionalCalculationTests(unittest.TestCase):
    """v2.1 잠정치는 산식이 아니라 원자료의 확정 수준만 다르다."""

    def setUp(self) -> None:
        # One extra day so the previous trading day also clears the warm-up.
        self.history = synthetic_history(TARGET, count=FGICalculator.required_warmup + 1)
        self.calculator = FGICalculator()
        self.final = self.calculator.calculate(
            self.history, target_date=TARGET, calculated_at=NOW,
            data_cutoff_at=NOW, raw_snapshot_path="fixture",
        )
        self.previous = self.calculator.calculate(
            [record for record in self.history if record.date <= PREVIOUS],
            target_date=PREVIOUS, calculated_at=NOW,
            data_cutoff_at=NOW, raw_snapshot_path="fixture",
        )

    def provisional(self, missing_fields: set[str], *, previous=None):
        records = [
            record for record in self.history
            if not (record.date == TARGET and record.field in missing_fields)
        ]
        return self.calculator.calculate_provisional(
            records, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
            raw_snapshot_path="fixture", previous_result=previous or self.previous,
        )

    def test_complete_day_matches_the_final_calculation_exactly(self) -> None:
        result = self.provisional(set())

        self.assertEqual(result.fear_greed_score, self.final.fear_greed_score,
                         "결측 처리는 산식을 바꾸지 않으므로 완전한 날에는 확정값과 같아야 합니다.")
        self.assertEqual(result.status, "final")
        self.assertEqual(result.coverage, Decimal("100.0"))
        self.assertEqual(result.coverage_grade, "HIGH")
        self.assertEqual(result.carried_forward_codes, ())
        self.assertTrue(all(component.source_date == TARGET for component in result.components))

    def test_one_non_core_gap_still_produces_the_days_index(self) -> None:
        """12항: 1개 결측은 전일 점수를 유지하되 당일 지수를 정상 산출한다."""
        result = self.provisional({"corporate_aa_3y_yield"})
        carried = next(component for component in result.components if component.code == "S7")
        expected = next(component for component in self.previous.components if component.code == "S7")

        self.assertEqual(result.status, "final")
        self.assertEqual(result.carried_forward_codes, ("S7",))
        self.assertEqual(result.coverage, Decimal("85.7"))
        self.assertEqual(result.coverage_grade, "MEDIUM")
        self.assertEqual(carried.score, expected.score)
        self.assertEqual(carried.source_date, PREVIOUS, "승계한 구성요소의 출처 날짜를 기록해야 합니다.")
        self.assertTrue(carried.is_fallback)

    def test_two_gaps_downgrade_the_day_to_provisional(self) -> None:
        result = self.provisional({"put_option_value", "corporate_aa_3y_yield"})

        self.assertEqual(result.status, "provisional_close")
        self.assertEqual(result.carried_forward_codes, ("S4", "S7"))
        self.assertEqual(result.coverage, Decimal("71.4"))
        self.assertEqual(result.coverage_grade, "LOW")

    def test_single_core_gap_downgrades_the_day_to_provisional(self) -> None:
        """12항: S1 또는 S3가 결측이면 하나만 빠져도 잠정치다."""
        result = self.provisional({"advances"})

        self.assertEqual(result.carried_forward_codes, ("S3",))
        self.assertEqual(result.status, "provisional_close")

    def test_three_gaps_hold_the_previous_trading_day_index(self) -> None:
        """12항: 3개 이상 결측이면 신규 산출하지 않고 전 거래일 지수를 유지한다."""
        result = self.provisional({"put_option_value", "new_high_count", "corporate_aa_3y_yield"})

        self.assertEqual(result.status, "carried_forward")
        self.assertEqual(result.date, TARGET)
        self.assertEqual(result.fear_greed_score, self.previous.fear_greed_score)
        self.assertEqual(result.coverage, Decimal(0))

    def test_three_gaps_without_a_previous_index_produce_nothing(self) -> None:
        records = [
            record for record in self.history
            if not (record.date == TARGET
                    and record.field in {"put_option_value", "new_high_count", "corporate_aa_3y_yield"})
        ]
        with self.assertRaises(FGICalculationError):
            self.calculator.calculate_provisional(
                records, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
                raw_snapshot_path="fixture", previous_result=None,
            )

    def test_two_missing_core_components_stop_the_calculation(self) -> None:
        result = self.provisional({"advances", "vkospi", "kospi200_close"})
        self.assertEqual(result.status, "carried_forward")
        self.assertEqual(result.fear_greed_score, self.previous.fear_greed_score)

    def test_denominator_is_always_seven(self) -> None:
        result = self.provisional({"corporate_aa_3y_yield"})
        expected = sum((component.score for component in result.components), Decimal(0)) / Decimal(7)

        self.assertEqual(len(result.components), 7)
        self.assertEqual(
            result.fear_greed_score,
            expected.quantize(Decimal("0.1")),
            "확보된 구성요소만 평균해 분모를 바꾸면 안 됩니다.",
        )

    def test_missing_component_without_any_previous_score_is_refused(self) -> None:
        empty = self.calculator.calculate_provisional
        with self.assertRaises(FGICalculationError):
            records = [
                record for record in self.history
                if not (record.date == TARGET and record.field in {"vkospi", "kospi200_close"})
            ]
            empty(records, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
                  raw_snapshot_path="fixture", previous_result=None)

    def test_intraday_records_are_never_used_as_closing_values(self) -> None:
        records = []
        for record in self.history:
            if record.date == TARGET and record.field == "kospi_close":
                records.append(type(record)(
                    record.date, record.field, record.value, record.source,
                    record.source_url_or_dataset, record.retrieved_at_kst,
                    status="provisional_intraday", unit=record.unit, metadata=record.metadata,
                ))
            else:
                records.append(record)

        result = self.calculator.calculate_provisional(
            records, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
            raw_snapshot_path="fixture", previous_result=self.previous,
        )

        # S1 and S6 both read the close, so both must fall back rather than
        # quietly treating an intraday quote as the day's closing value.
        self.assertEqual(result.carried_forward_codes, ("S1", "S6"))
        self.assertEqual(result.status, "provisional_close")


class IntradayStageTests(unittest.TestCase):
    """장중 잠정치는 현재가를 입력으로 받되 결코 확정치가 되지 않는다."""

    def setUp(self) -> None:
        self.history = synthetic_history(TARGET, count=FGICalculator.required_warmup + 1)
        self.calculator = FGICalculator()
        self.previous = self.calculator.calculate(
            [record for record in self.history if record.date <= PREVIOUS],
            target_date=PREVIOUS, calculated_at=NOW,
            data_cutoff_at=NOW, raw_snapshot_path="fixture",
        )
        self.live = [
            type(record)(
                record.date, record.field, record.value, record.source,
                record.source_url_or_dataset, record.retrieved_at_kst,
                status="provisional_intraday" if record.date == TARGET else record.status,
                unit=record.unit, metadata=record.metadata,
            )
            for record in self.history
        ]

    def test_intraday_run_consumes_live_quotes(self) -> None:
        result = self.calculator.calculate_provisional(
            self.live, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
            raw_snapshot_path="fixture", previous_result=self.previous, intraday=True,
        )

        self.assertEqual(result.status, "intraday_provisional")
        self.assertEqual(result.carried_forward_codes, (),
                         "현재가가 모두 있으면 장중에도 승계가 필요 없다.")
        self.assertEqual(result.coverage, Decimal("100.0"))

    def test_the_same_live_data_is_not_used_as_a_closing_calculation(self) -> None:
        result = self.calculator.calculate_provisional(
            self.live, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
            raw_snapshot_path="fixture", previous_result=self.previous, intraday=False,
        )
        self.assertEqual(result.status, "carried_forward")
        self.assertEqual(result.fear_greed_score, self.previous.fear_greed_score)

    def test_intraday_stays_provisional_even_when_nothing_is_missing(self) -> None:
        result = self.calculator.calculate_provisional(
            self.live, target_date=TARGET, calculated_at=NOW, data_cutoff_at=NOW,
            raw_snapshot_path="fixture", previous_result=self.previous, intraday=True,
        )
        self.assertNotEqual(result.status, "final", "장중값은 확정치가 될 수 없다.")


class SpecRuleTests(unittest.TestCase):
    """v2.1 8·9·12항의 개별 규칙."""

    def setUp(self) -> None:
        self.calculator = FGICalculator()
        # 2026-07-02 목요일부터 역산한 연속 거래일
        self.days = [date(2026, 6, 1) + __import__("datetime").timedelta(days=n) for n in range(60)]
        self.days = [d for d in self.days if d.weekday() < 5]

    def test_expiry_day_outlier_is_replaced_by_neighbouring_sessions(self) -> None:
        pcr = [Decimal("1.0")] * len(self.days)
        for index, day in enumerate(self.days):
            pcr[index] = Decimal("1.0") + Decimal(index % 3) / Decimal(100)
        thursday = next(i for i, d in enumerate(self.days) if d.weekday() == 3 and i >= 25)
        pcr[thursday] = Decimal("9.0")  # 만기일 극단치

        adjusted, provisional = self.calculator._expiry_adjusted_pcr(self.days, pcr)

        expected = (pcr[thursday - 1] + pcr[thursday + 1]) / Decimal(2)
        self.assertEqual(adjusted[thursday], expected)
        self.assertEqual(provisional, set())

    def test_outlier_on_a_non_expiry_day_is_left_alone(self) -> None:
        pcr = [Decimal("1.0") + Decimal(i % 3) / Decimal(100) for i in range(len(self.days))]
        wednesday = next(i for i, d in enumerate(self.days) if d.weekday() == 2 and i >= 25)
        pcr[wednesday] = Decimal("9.0")

        adjusted, _ = self.calculator._expiry_adjusted_pcr(self.days, pcr)

        self.assertEqual(adjusted[wednesday], Decimal("9.0"),
                         "8항 보정은 만기일에만 적용된다.")

    def test_expiry_outlier_without_a_next_session_uses_the_previous_one(self) -> None:
        pcr = [Decimal("1.0") + Decimal(i % 3) / Decimal(100) for i in range(len(self.days))]
        thursdays = [i for i, d in enumerate(self.days) if d.weekday() == 3 and i >= 25]
        last = thursdays[-1]
        days = self.days[:last + 1]
        values = pcr[:last + 1]
        values[last] = Decimal("9.0")

        adjusted, provisional = self.calculator._expiry_adjusted_pcr(days, values)

        self.assertEqual(adjusted[last], values[last - 1])
        self.assertIn(days[last], provisional, "익일값이 없으면 그날 S4는 잠정이다.")

    def test_bond_index_gap_is_bridged_only_once(self) -> None:
        days = self.days[:6]
        daily = {day: {"ktb_total_return_index": Decimal("100")} for day in days}
        del daily[days[2]]["ktb_total_return_index"]
        del daily[days[3]]["ktb_total_return_index"]

        values = self.calculator._bonds_with_single_carry(days, daily)

        self.assertEqual(values[2], Decimal("100"), "첫 결측은 전일값으로 1회 잇는다.")
        self.assertIsNone(values[3], "연속 결측까지 이어 붙이면 안 된다.")

    def test_missing_vkospi_falls_back_to_kospi200_realized_volatility(self) -> None:
        days = self.days[:25]
        daily: dict = {}
        for index, day in enumerate(days):
            daily[day] = {
                "vkospi": Decimal("20"),
                "kospi200_close": Decimal("400") + Decimal(index % 5),
            }
        del daily[days[-1]]["vkospi"]

        values = self.calculator._vkospi_with_backup(days, daily)

        self.assertIsNotNone(values[-1], "VKOSPI 결측일은 RV20으로 대체한다.")
        self.assertGreater(values[-1], 0)
        self.assertIn(days[-1], self.calculator._vkospi_backup_dates)


if __name__ == "__main__":
    unittest.main()
