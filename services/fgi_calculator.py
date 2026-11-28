from __future__ import annotations

from bisect import bisect_left, bisect_right
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta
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
    #: Trading day the inputs came from. Equals the target date unless this
    #: component was carried forward on a provisional run.
    source_date: date | None = None
    is_fallback: bool = False
    note: str | None = None

    def as_dict(self) -> dict[str, Any]:
        values: dict[str, Any] = {
            "code": self.code,
            "raw_value": float(self.raw_value),
            "percentile": float(self.percentile),
            "score": float(self.score),
            "is_fallback": self.is_fallback,
            "note": self.note,
        }
        if self.source_date is not None:
            values["source_date"] = self.source_date.isoformat()
        return values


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
    #: Share of the seven components computed from the target day's own data.
    coverage: Decimal = Decimal(100)

    @property
    def carried_forward_codes(self) -> tuple[str, ...]:
        return tuple(component.code for component in self.components if component.is_fallback)

    @property
    def coverage_grade(self) -> str:
        same_day = 7 - len(self.carried_forward_codes)
        if same_day >= 7:
            return "HIGH"
        return "MEDIUM" if same_day == 6 else "LOW"

    def as_dict(self) -> dict[str, Any]:
        values: dict[str, Any] = {
            "date": self.date.isoformat(),
            "fear_greed_score": float(self.fear_greed_score),
            "status": self.status,
            "coverage": float(self.coverage),
            "coverage_grade": self.coverage_grade,
            "carried_forward": list(self.carried_forward_codes),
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
    # Acquisition budget, not the percentile window: at most 1,308 weekdays
    # in five calendar years plus the 124-session S1 warm-up.
    comparison_days = 1308
    required_warmup = comparison_days + 124
    input_fields = {
        "kospi_close", "new_high_count", "new_low_count", "eligible_kospi_count",
        "advances", "declines", "put_option_value", "call_option_value", "vkospi",
        "ktb_total_return_index", "government_bond_3y_yield", "corporate_aa_3y_yield",
        "corporate_bbb_3y_yield", "kospi200_close",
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
        return self.calculate_provisional(
            records, target_date=target_date, calculated_at=calculated_at,
            data_cutoff_at=data_cutoff_at, raw_snapshot_path=raw_snapshot_path,
        )

    @staticmethod
    def comparison_start(day: date) -> date:
        try:
            return day.replace(year=day.year - 5)
        except ValueError:  # leap day
            return day.replace(year=day.year - 5, day=28)

    def calculate_provisional(
        self,
        records: Sequence[CollectorRecord],
        *,
        target_date: date,
        calculated_at: datetime,
        data_cutoff_at: datetime,
        raw_snapshot_path: str,
        previous_result: FGIResult | None = None,
        intraday: bool = False,
        provisional_close: bool = False,
    ) -> FGIResult:
        """Same v2.1 formula, run against a day whose raw data is still partial.

        Only the completeness of the inputs differs from `calculate`. A component
        the target day cannot produce carries its previous trading day's score
        forward; when too much is missing, the previous whole index is held. Nothing here substitutes 50, 0, an interpolation, or a reduced
        denominator.
        """

        daily = self._daily_rows(records)
        target_row = self._partial_row(records, target_date, intraday=intraday)
        if target_date.weekday() >= 5:
            raise FGICalculationError("휴장일에는 신규 지수를 산출하지 않습니다.")
        if not target_row and previous_result is None:
            raise FGICalculationError("대상일 원자료와 유지할 전 거래일 지수가 없습니다.")
        # Keep partial sessions on the time axis. Dropping one field must never
        # turn a 20-session return or a 125-session mean into a different period.
        daily[target_date] = target_row
        ordered_dates = sorted(daily)
        target_index = ordered_dates.index(target_date)
        start_date = self.comparison_start(target_date)
        start_index = bisect_left(ordered_dates, start_date)
        if not ordered_dates or ordered_dates[0] > start_date or start_index < 124:
            raise FGICalculationError("최근 5년 비교기간과 그 이전 S1 124거래일 준비 이력이 필요합니다.")
        if previous_result is not None and (
            target_index == 0 or previous_result.date != ordered_dates[target_index - 1]
        ):
            raise FGICalculationError("승계할 결과가 직전 거래일 결과가 아닙니다.")
        raw_series = self._raw_component_series(ordered_dates, daily)
        previous_scores = {
            component.code: component for component in (previous_result.components if previous_result else ())
        }

        components: list[FGIComponent] = []
        missing: list[str] = []
        for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7"):
            series = raw_series[code]
            current = series[target_index]
            window = series[start_index : target_index + 1]
            usable = (
                current is not None
                and bool(window)
            )
            if usable:
                values = [value for value in window if value is not None]
                percentile = average_rank_percentile(current, values)
                score = Decimal(100) - percentile if code in {"S4", "S5", "S7"} else percentile
                components.append(FGIComponent(
                    code, current, percentile,
                    min(Decimal(100), max(Decimal(0), score)),
                    source_date=(ordered_dates[target_index - 1]
                                 if code == "S6" and target_date in self._bond_carry_dates else target_date),
                    is_fallback=(code == "S5" and target_date in self._vkospi_backup_dates
                                 or code == "S6" and target_date in self._bond_carry_dates),
                    note=("KOSPI200 RV20 대체 · 잠정" if code == "S5" and target_date in self._vkospi_backup_dates
                          else "국고채 TR 전 거래일 원자료 1회 승계" if code == "S6" and target_date in self._bond_carry_dates
                          else ("다음 거래일 PCR 대기 · 잠정 보정" if target_date in self._s4_provisional_dates
                                else "옵션 만기: " + ", ".join(self._expiry_kinds.get(target_date, ()))) if code == "S4" and target_date in self._expiry_kinds
                          else None),
                ))
                continue

            missing.append(code)
            carried = previous_scores.get(code)
            if carried is None:
                raise FGICalculationError(
                    f"{code}가 결측인데 전 거래일 구성요소 점수가 없어 잠정치를 만들 수 없습니다."
                )
            components.append(FGIComponent(
                code, carried.raw_value, carried.percentile, carried.score,
                source_date=carried.source_date or (previous_result.date if previous_result else None),
                is_fallback=True, note="결측 · 전 거래일 구성요소 점수 유지",
            ))

        # Section 12 applies to every stage, including intraday. Never invent
        # a new seven-component index when the spec says to hold the prior one.
        core_missing = [code for code in missing if code in {"S1", "S3", "S5"}]
        if len(missing) >= 3 or len(core_missing) >= 2:
            if previous_result is None:
                raise FGICalculationError("신규 산출 중단: 유지할 전 거래일 지수가 없습니다.")
            held = tuple(FGIComponent(
                c.code, c.raw_value, c.percentile, c.score,
                c.source_date or previous_result.date, True, "결측 기준 초과 · 전 거래일 지수 유지",
            ) for c in previous_result.components)
            return FGIResult(
                date=target_date, fear_greed_score=previous_result.fear_greed_score,
                components=held, status="carried_forward", calculated_at=calculated_at,
                data_cutoff_at=data_cutoff_at, data_source=previous_result.data_source,
                raw_snapshot_path=raw_snapshot_path, coverage=Decimal(0),
            )

        unrounded = sum((component.score for component in components), Decimal(0)) / Decimal(7)
        final_score = unrounded.quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
        same_day = sum(not component.is_fallback for component in components)
        coverage = (Decimal(same_day) / Decimal(7) * 100).quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
        sources = sorted({
            record.source for record in records
            if record.date == target_date and record.field in self.input_fields
        })
        return FGIResult(
            date=target_date,
            fear_greed_score=final_score,
            components=tuple(components),
            status=self._provisional_status(
                missing,
                # 8항 만기 보정과 9항 VKOSPI 백업은 그날을 잠정치로 만든다.
                s4_provisional=(
                    any(day in self._s4_provisional_dates for day in ordered_dates[max(0, target_index - 4):target_index + 1])
                    or target_date in getattr(self, "_vkospi_backup_dates", set())
                    # 공식 확정값이 아닌 원자료가 하나라도 쓰였으면 잠정치다.
                    or bool(getattr(self, "_unofficial_fields", set()))
                    or provisional_close
                ),
                intraday=(intraday or calculated_at.astimezone(SEOUL)
                          < datetime.combine(target_date, time(18, 5), SEOUL)),
            ),
            calculated_at=calculated_at,
            data_cutoff_at=data_cutoff_at,
            data_source="|".join(sources),
            raw_snapshot_path=raw_snapshot_path,
            coverage=coverage,
        )

    @staticmethod
    def _provisional_status(
        missing: Sequence[str], *, s4_provisional: bool = False, intraday: bool = False
    ) -> str:
        """잠정치 기준의 3단계 상태.

        A live run is provisional by definition, whatever it managed to gather.
        After the close, one gap still produces the day normally; the spec only
        downgrades once two are missing, or when the one missing is S1 or S3,
        whose direction and breadth the index cannot do without.
        """

        if intraday:
            return "intraday_provisional"
        if any(code in {"S1", "S3"} for code in missing) or len(missing) >= 2:
            return "provisional_close"
        if s4_provisional:
            # 8항: 만기 이상치를 익일값 없이 보정하면 그날 S4는 잠정이다.
            return "provisional_close"
        return "final"

    def _partial_row(
        self, records: Sequence[CollectorRecord], target_date: date, *, intraday: bool = False
    ) -> dict[str, Decimal]:
        """Target-day inputs, however few there are.

        After the close `final` and `provisional_close` records qualify; live
        quotes cannot stand in for closing values. An intraday run is the one
        place a live quote is the intended input, so it also admits
        `provisional_intraday` records -- and it can never write a final.
        """

        # `provisional_close` is a real closing value from a supplementary source
        # such as a brokerage: usable after the close, but not yet the exchange's
        # own confirmation, so it can never leave the day marked final.
        accepted = {"final", "provisional_close"}
        if intraday:
            accepted.add("provisional_intraday")
        row: dict[str, Decimal] = {}
        self._unofficial_fields: set[str] = set()
        for record in records:
            if record.date != target_date or record.field not in self.input_fields:
                continue
            if record.status not in accepted or record.value is None:
                continue
            row[record.field] = record.value if isinstance(record.value, Decimal) else Decimal(str(record.value))
            if record.status != "final":
                self._unofficial_fields.add(record.field)
        return row

    def _daily_rows(self, records: Sequence[CollectorRecord]) -> dict[date, dict[str, Decimal]]:
        result: dict[date, dict[str, Decimal]] = {}
        self._observed_expiry_kinds: dict[date, list[str]] = {}
        for record in records:
            kinds = record.metadata.get("option_expiry_types")
            if record.field in {"put_option_value", "call_option_value"} and isinstance(kinds, list) and kinds:
                self._observed_expiry_kinds[record.date] = sorted(set(str(kind) for kind in kinds))
            if record.field not in self.input_fields or record.date.weekday() >= 5:
                continue
            result.setdefault(record.date, {})
            if record.status != "final" or record.value is None:
                continue
            result[record.date][record.field] = record.value if isinstance(record.value, Decimal) else Decimal(str(record.value))
        return result

    def _vkospi_with_backup(
        self, ordered_dates: Sequence[date], daily: Mapping[date, Mapping[str, Decimal]]
    ) -> list[Decimal | None]:
        """v2.1 9항 백업: VKOSPI 결측일은 KOSPI200 20거래일 실현변동성으로 대신한다.

        The substitute goes through the same VOL = value / its own 50-day mean
        ratio, so the component keeps its definition; only the volatility source
        changes. Days that use it are recorded and make the index provisional.
        """

        values = [daily[day].get("vkospi") for day in ordered_dates]
        kospi200 = [daily[day].get("kospi200_close") for day in ordered_dates]
        self._vkospi_backup_dates: set[date] = set()
        for index, day in enumerate(ordered_dates):
            if values[index] is not None or index < 20:
                continue
            window = kospi200[index - 20:index + 1]
            if any(value is None or value <= 0 for value in window):
                continue
            returns = [
                window[step] / window[step - 1] - 1 for step in range(1, len(window))
            ]
            average = sum(returns, Decimal(0)) / Decimal(len(returns))
            variance = sum(((value - average) ** 2 for value in returns), Decimal(0)) / Decimal(len(returns) - 1)
            values[index] = variance.sqrt() * Decimal(252).sqrt() * 100
            self._vkospi_backup_dates.add(day)
        return values

    def _bonds_with_single_carry(
        self, ordered_dates: Sequence[date], daily: Mapping[date, Mapping[str, Decimal]]
    ) -> list[Decimal | None]:
        """v2.1 12항: 국고채 총수익지수 결측은 전 거래일 값을 1회에 한해 잇는다.

        Only one session may be bridged; a second consecutive gap stays missing
        so a stale index can never be stretched across a run of absent days.
        """

        values = [daily[day].get("ktb_total_return_index") for day in ordered_dates]
        self._bond_carry_dates: set[date] = set()
        for index in range(1, len(values)):
            if values[index] is not None or values[index - 1] is None:
                continue
            if ordered_dates[index - 1] in self._bond_carry_dates:
                continue
            values[index] = values[index - 1]
            self._bond_carry_dates.add(ordered_dates[index])
        return values

    def _option_expiry_dates(self, ordered_dates: Sequence[date]) -> set[date]:
        """KOSPI200 옵션 만기일. 위클리는 매주 목요일, 월물은 둘째 목요일이다.

        목요일이 휴장이면 만기는 직전 거래일로 앞당겨지므로, 달력상 목요일이
        아니라 그 시점의 실제 거래일을 만기일로 잡는다.
        """

        self._expiry_kinds: dict[date, list[str]] = {}
        if not ordered_dates:
            return set()
        expiries: set[date] = set()
        first, last = ordered_dates[0], ordered_dates[-1]
        cursor = first
        while cursor <= last:
            monthly = cursor.weekday() == 3 and 8 <= cursor.day <= 14
            weekly = (cursor.weekday() == 3 and cursor >= date(2019, 9, 23)
                      or cursor.weekday() == 0 and cursor >= date(2023, 7, 31))
            if monthly or weekly:
                position = bisect_right(ordered_dates, cursor) - 1
                if position >= 0:
                    expiry = ordered_dates[position]
                    expiries.add(expiry)
                    kind = "monthly" if monthly else "weekly_monday" if cursor.weekday() == 0 else "weekly_thursday"
                    self._expiry_kinds.setdefault(expiry, []).append(kind)
            cursor += timedelta(days=1)
        for day, kinds in getattr(self, "_observed_expiry_kinds", {}).items():
            if day in ordered_dates:
                expiries.add(day)
                self._expiry_kinds[day] = kinds
        return expiries

    def _expiry_adjusted_pcr(
        self, ordered_dates: Sequence[date], raw_pcr: Sequence[Decimal | None]
    ) -> tuple[list[Decimal | None], set[date]]:
        """v2.1 8항 만기 보정.

        Expiry days concentrate rolls into one session and can throw the put/call
        ratio far off its own recent level. Only expiry days are tested, which is
        what the spec scopes the rule to; applying it to every day would rewrite
        ordinary moves as well. Returns the corrected series plus the days whose
        correction had to fall back to the previous session because the next one
        does not exist yet -- those make S4 provisional.
        """

        adjusted = list(raw_pcr)
        provisional: set[date] = set()
        expiries = self._option_expiry_dates(ordered_dates)
        for index, day in enumerate(ordered_dates):
            if day not in expiries or index < 20 or raw_pcr[index] is None:
                continue
            prior = [value for value in raw_pcr[index - 20:index] if value is not None]
            if len(prior) < 20:
                continue
            average = sum(prior, Decimal(0)) / Decimal(len(prior))
            variance = sum(((value - average) ** 2 for value in prior), Decimal(0)) / Decimal(len(prior) - 1)
            deviation = variance.sqrt()
            if raw_pcr[index] == average or abs(raw_pcr[index] - average) < 3 * deviation:
                continue
            previous = raw_pcr[index - 1]
            following = raw_pcr[index + 1] if index + 1 < len(raw_pcr) else None
            if previous is None:
                continue
            if following is None:
                adjusted[index] = previous
                provisional.add(day)
            else:
                adjusted[index] = (previous + following) / Decimal(2)
        return adjusted, provisional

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
        """Component raw indicators per day, leaving None wherever inputs are absent.

        Every lookup tolerates a missing field so a provisional run can pass in a
        target day that only has part of its raw data. For a complete day the
        arithmetic is exactly what the final path has always produced, which is
        what keeps provisional and final on one identical formula.
        """

        closes = [daily[day].get("kospi_close") for day in ordered_dates]
        vkospi = self._vkospi_with_backup(ordered_dates, daily)
        bonds = self._bonds_with_single_carry(ordered_dates, daily)
        raw_pcr: list[Decimal | None] = []
        for day in ordered_dates:
            put_value = daily[day].get("put_option_value")
            call_value = daily[day].get("call_option_value")
            raw_pcr.append(put_value / call_value if put_value is not None and call_value is not None and call_value > 0 else None)
        pcr, self._s4_provisional_dates = self._expiry_adjusted_pcr(ordered_dates, raw_pcr)

        series = {code: [None] * len(ordered_dates) for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7")}
        for index, day in enumerate(ordered_dates):
            row = daily[day]
            close = row.get("kospi_close")
            ma125 = self._average(closes, index, 125)
            if close is not None and ma125 not in (None, 0):
                series["S1"][index] = close / ma125

            eligible = row.get("eligible_kospi_count")
            new_high = row.get("new_high_count")
            new_low = row.get("new_low_count")
            if eligible is not None and eligible > 0 and new_high is not None and new_low is not None:
                series["S2"][index] = (new_high - new_low) / eligible

            advances = row.get("advances")
            declines = row.get("declines")
            if advances is not None and declines is not None and advances + declines > 0:
                series["S3"][index] = advances / (advances + declines)

            series["S4"][index] = self._average(pcr, index, 5)

            current_vkospi = vkospi[index]
            ma50 = self._average(vkospi, index, 50)
            if current_vkospi is not None and ma50 not in (None, 0):
                series["S5"][index] = current_vkospi / ma50

            bond = bonds[index]
            if index >= 20 and close is not None and bond is not None:
                past_close = closes[index - 20]
                past_bond = bonds[index - 20]
                if past_close not in (None, 0) and past_bond not in (None, 0):
                    series["S6"][index] = (close / past_close - 1) - (bond / past_bond - 1)

            government = row.get("government_bond_3y_yield")
            aa = row.get("corporate_aa_3y_yield")
            bbb = row.get("corporate_bbb_3y_yield")
            if government is not None and aa is not None and bbb is not None:
                # Section 11: annual percentage points, not basis points.
                series["S7"][index] = Decimal("0.5") * (aa - government) + Decimal("0.5") * (bbb - aa)
        return series
