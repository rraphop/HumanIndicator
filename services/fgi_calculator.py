from __future__ import annotations

from bisect import bisect_right
from dataclasses import dataclass
from datetime import date, datetime, timedelta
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

    def as_dict(self) -> dict[str, Any]:
        values: dict[str, Any] = {
            "code": self.code,
            "raw_value": float(self.raw_value),
            "percentile": float(self.percentile),
            "score": float(self.score),
            "is_fallback": self.is_fallback,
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
    ) -> FGIResult:
        """Same v2.1 formula, run against a day whose raw data is still partial.

        Only the completeness of the inputs differs from `calculate`. A component
        the target day cannot produce carries its previous trading day's score
        forward, and the run is abandoned rather than guessing when too much is
        missing. Nothing here substitutes 50, 0, an interpolation, or a reduced
        denominator.
        """

        daily = self._daily_rows(records)
        target_row = self._partial_row(records, target_date, intraday=intraday)
        if not target_row:
            raise FGICalculationError("대상일 원자료가 없습니다.")
        # The target day is deliberately allowed to be partial; every earlier day
        # still has to be complete, because the 5-year window must be sound.
        daily[target_date] = target_row
        ordered_dates = sorted(daily)
        target_index = ordered_dates.index(target_date)
        if target_index + 1 < self.required_warmup:
            raise FGICalculationError(
                f"5년 백분위와 S1 준비기간에 최소 {self.required_warmup} 거래일이 필요합니다; 현재 {target_index + 1}일"
            )

        raw_series = self._raw_component_series(ordered_dates, daily)
        previous_scores = {
            component.code: component for component in (previous_result.components if previous_result else ())
        }

        components: list[FGIComponent] = []
        missing: list[str] = []
        for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7"):
            series = raw_series[code]
            current = series[target_index]
            window = series[target_index - self.comparison_days + 1 : target_index + 1]
            usable = (
                current is not None
                and len(window) == self.comparison_days
                and all(value is not None for value in window)
            )
            if usable:
                values = [value for value in window if value is not None]
                percentile = average_rank_percentile(current, values)
                score = Decimal(100) - percentile if code in {"S4", "S5", "S7"} else percentile
                components.append(FGIComponent(
                    code, current, percentile,
                    min(Decimal(100), max(Decimal(0), score)),
                    source_date=target_date,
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
                is_fallback=True,
            ))

        # v2.1 12항: 3개 이상 결측이면 신규 산출하지 않고 전 거래일 지수를 유지한다.
        # 이 규칙은 그날의 공식 지수에 대한 것이라 장중 잠정치에는 적용하지 않는다.
        # 장중에는 옵션 대금·VKOSPI·국고채 TR을 주는 자료원이 없어 S4~S7이 언제나
        # 결측이고, 규칙을 그대로 걸면 장중 잠정치는 무조건 전일값이 되어 존재할
        # 이유가 없어진다. 대신 결측 구성요소는 전 거래일 점수를 잇고, 장중에
        # 실제로 움직이는 S1·S2·S3만 그날 값으로 반영한다. 그렇게 나온 값은
        # `intraday_provisional`이며 확정치가 될 수 없다.
        if len(missing) >= 3 and not intraday:
            if previous_result is None:
                raise FGICalculationError(
                    "결측 3개 이상이며 유지할 전 거래일 지수가 없습니다: " + ", ".join(missing)
                )
            return FGIResult(
                date=target_date,
                fear_greed_score=previous_result.fear_greed_score,
                components=previous_result.components,
                status="carried_forward",
                calculated_at=calculated_at,
                data_cutoff_at=data_cutoff_at,
                data_source=previous_result.data_source,
                raw_snapshot_path=raw_snapshot_path,
                coverage=Decimal(0),
            )
        # v2.1 12항: S1·S3·S5 중 2개 이상 결측이면 신규 산출하지 않는다.
        core_missing = [code for code in missing if code in {"S1", "S3", "S5"}]
        if len(core_missing) >= 2:
            raise FGICalculationError(
                "핵심 구성요소(S1·S3·S5) 중 2개 이상이 결측이라 신규 산출하지 않습니다: "
                + ", ".join(core_missing)
            )

        unrounded = sum((component.score for component in components), Decimal(0)) / Decimal(7)
        final_score = unrounded.quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
        same_day = 7 - len(missing)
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
                    target_date in getattr(self, "_s4_provisional_dates", set())
                    or target_date in getattr(self, "_vkospi_backup_dates", set())
                    # 공식 확정값이 아닌 원자료가 하나라도 쓰였으면 잠정치다.
                    or bool(getattr(self, "_unofficial_fields", set()))
                ),
                intraday=intraday,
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

        After the close only `final` records qualify, which is what keeps a live
        quote from standing in for a closing value. An intraday run is the one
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
        for record in records:
            if record.field not in self.input_fields or record.status != "final" or record.value is None:
                continue
            result.setdefault(record.date, {})[record.field] = record.value if isinstance(record.value, Decimal) else Decimal(str(record.value))
        complete: dict[date, dict[str, Decimal]] = {}
        for day, row in result.items():
            if self.input_fields.issubset(row):
                complete[day] = row
        return complete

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

    @staticmethod
    def _option_expiry_dates(ordered_dates: Sequence[date]) -> set[date]:
        """KOSPI200 옵션 만기일. 위클리는 매주 목요일, 월물은 둘째 목요일이다.

        목요일이 휴장이면 만기는 직전 거래일로 앞당겨지므로, 달력상 목요일이
        아니라 그 시점의 실제 거래일을 만기일로 잡는다.
        """

        if not ordered_dates:
            return set()
        expiries: set[date] = set()
        first, last = ordered_dates[0], ordered_dates[-1]
        thursday = first + timedelta(days=(3 - first.weekday()) % 7)
        while thursday <= last:
            position = bisect_right(ordered_dates, thursday) - 1
            if position >= 0:
                expiries.add(ordered_dates[position])
            thursday += timedelta(days=7)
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
            if deviation == 0 or abs(raw_pcr[index] - average) < 3 * deviation:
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

            current_vkospi = row.get("vkospi")
            ma50 = self._average(vkospi, index, 50)
            if current_vkospi is not None and ma50 not in (None, 0):
                series["S5"][index] = current_vkospi / ma50

            bond = row.get("ktb_total_return_index")
            if index >= 20 and close is not None and bond is not None:
                past_close = closes[index - 20]
                past_bond = bonds[index - 20]
                if past_close not in (None, 0) and past_bond not in (None, 0):
                    series["S6"][index] = (close / past_close - 1) - (bond / past_bond - 1)

            government = row.get("government_bond_3y_yield")
            aa = row.get("corporate_aa_3y_yield")
            bbb = row.get("corporate_bbb_3y_yield")
            if government is not None and aa is not None and bbb is not None:
                government_bp = government * 100
                aa_bp = aa * 100
                bbb_bp = bbb * 100
                series["S7"][index] = Decimal("0.5") * (aa_bp - government_bp) + Decimal("0.5") * (bbb_bp - aa_bp)
        return series
