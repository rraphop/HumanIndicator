from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal, ROUND_HALF_UP
from typing import Any, Mapping, Sequence

from collectors.base import CollectorRecord
from .percentile_calculator import average_rank_percentile
from .trading_calendar import SEOUL


@dataclass(frozen=True)
class FGIComponent:
    code: str
    raw_value: Decimal
    percentile: Decimal
    score: Decimal

    def as_dict(self) -> dict[str, Any]:
        return {"code": self.code, "raw_value": float(self.raw_value), "percentile": float(self.percentile), "score": float(self.score)}


@dataclass(frozen=True)
class FGIResult:
    date: date
    fear_greed_score: Decimal
    components: tuple[FGIComponent, ...]
    status: str
    calculated_at: datetime
    data_cutoff_at: datetime
    data_source: str
    raw_snapshot_path: str

    def as_dict(self) -> dict[str, Any]:
        values: dict[str, Any] = {
            "date": self.date.isoformat(),
            "fear_greed_score": float(self.fear_greed_score),
            "status": self.status,
            "calculated_at": self.calculated_at.astimezone(SEOUL).isoformat(),
            "data_cutoff_at": self.data_cutoff_at.astimezone(SEOUL).isoformat(),
            "data_source": self.data_source,
            "raw_snapshot_path": self.raw_snapshot_path,
        }
        for component in self.components:
            values[component.code] = float(component.score)
        values["components"] = [component.as_dict() for component in self.components]
        return values


class FGICalculationError(RuntimeError):
    pass


class FGICalculator:
    comparison_days = 252 * 5
    required_warmup = comparison_days + 124
    input_fields = {
        "kospi_close", "new_high_count", "new_low_count", "eligible_kospi_count",
        "advances", "declines", "put_option_value", "call_option_value", "vkospi",
        "ktb_total_return_index", "government_bond_3y_yield", "corporate_aa_3y_yield",
        "corporate_bbb_3y_yield",
    }

    def calculate(
        self,
        records: Sequence[CollectorRecord],
        *,
        target_date: date,
        calculated_at: datetime,
        data_cutoff_at: datetime,
        raw_snapshot_path: str,
    ) -> FGIResult:
        daily = self._daily_rows(records)
        ordered_dates = sorted(daily)
        if target_date not in daily:
            raise FGICalculationError("대상일 원자료가 없습니다.")
        target_index = ordered_dates.index(target_date)
        if target_index + 1 < self.required_warmup:
            raise FGICalculationError(
                f"5년 백분위와 S1 준비기간에 최소 {self.required_warmup} 거래일이 필요합니다; 현재 {target_index + 1}일"
            )
        raw_series = self._raw_component_series(ordered_dates, daily)
        components: list[FGIComponent] = []
        for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7"):
            series = raw_series[code]
            current = series[target_index]
            if current is None:
                raise FGICalculationError(f"{code} 대상일 원지표가 결측입니다.")
            window = series[target_index - self.comparison_days + 1 : target_index + 1]
            if len(window) != self.comparison_days or any(value is None for value in window):
                raise FGICalculationError(f"{code} 최근 1,260거래일 원지표가 완전하지 않습니다.")
            values = [value for value in window if value is not None]
            percentile = average_rank_percentile(current, values)
            score = Decimal(100) - percentile if code in {"S4", "S5", "S7"} else percentile
            components.append(FGIComponent(code, current, percentile, min(Decimal(100), max(Decimal(0), score))))
        unrounded = sum((component.score for component in components), Decimal(0)) / Decimal(7)
        final_score = unrounded.quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
        sources = sorted({record.source for record in records if record.date == target_date and record.field in self.input_fields})
        return FGIResult(
            date=target_date,
            fear_greed_score=final_score,
            components=tuple(components),
            status="final",
            calculated_at=calculated_at,
            data_cutoff_at=data_cutoff_at,
            data_source="|".join(sources),
            raw_snapshot_path=raw_snapshot_path,
        )

    def _daily_rows(self, records: Sequence[CollectorRecord]) -> dict[date, dict[str, Decimal]]:
        result: dict[date, dict[str, Decimal]] = {}
        for record in records:
            if record.field not in self.input_fields or record.status != "final" or record.value is None:
                continue
            result.setdefault(record.date, {})[record.field] = record.value if isinstance(record.value, Decimal) else Decimal(str(record.value))
        complete: dict[date, dict[str, Decimal]] = {}
        for day, row in result.items():
            if self.input_fields.issubset(row):
                complete[day] = row
        return complete

    @staticmethod
    def _average(values: Sequence[Decimal | None], index: int, count: int) -> Decimal | None:
        if index < count - 1:
            return None
        window = values[index - count + 1 : index + 1]
        if any(value is None for value in window):
            return None
        return sum((value for value in window if value is not None), Decimal(0)) / Decimal(count)

    def _raw_component_series(
        self, ordered_dates: Sequence[date], daily: Mapping[date, Mapping[str, Decimal]]
    ) -> dict[str, list[Decimal | None]]:
        closes = [daily[day]["kospi_close"] for day in ordered_dates]
        vkospi = [daily[day]["vkospi"] for day in ordered_dates]
        bonds = [daily[day]["ktb_total_return_index"] for day in ordered_dates]
        pcr = [daily[day]["put_option_value"] / daily[day]["call_option_value"] if daily[day]["call_option_value"] > 0 else None for day in ordered_dates]
        series = {code: [None] * len(ordered_dates) for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7")}
        for index, day in enumerate(ordered_dates):
            row = daily[day]
            ma125 = self._average(closes, index, 125)
            if ma125 not in (None, 0):
                series["S1"][index] = row["kospi_close"] / ma125
            eligible = row["eligible_kospi_count"]
            if eligible > 0:
                series["S2"][index] = (row["new_high_count"] - row["new_low_count"]) / eligible
            breadth_denominator = row["advances"] + row["declines"]
            if breadth_denominator > 0:
                series["S3"][index] = row["advances"] / breadth_denominator
            series["S4"][index] = self._average(pcr, index, 5)
            ma50 = self._average(vkospi, index, 50)
            if ma50 not in (None, 0):
                series["S5"][index] = row["vkospi"] / ma50
            if index >= 20 and closes[index - 20] != 0 and bonds[index - 20] != 0:
                series["S6"][index] = (closes[index] / closes[index - 20] - 1) - (bonds[index] / bonds[index - 20] - 1)
            government = row["government_bond_3y_yield"] * 100
            aa = row["corporate_aa_3y_yield"] * 100
            bbb = row["corporate_bbb_3y_yield"] * 100
            series["S7"][index] = Decimal("0.5") * (aa - government) + Decimal("0.5") * (bbb - aa)
        return series
