from __future__ import annotations

import csv
from dataclasses import dataclass, field
from datetime import date, datetime, time, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo


SEOUL = ZoneInfo("Asia/Seoul")


@dataclass
class TradingCalendar:
    """KRX trading dates cached from official index observations.

    Weekends and configured exchange holidays are rejected immediately. A
    weekday not present in the cache may be probed by collectors, but it is not
    treated as confirmed until a final KOSPI row for that same date exists.
    """

    trading_dates: set[date] = field(default_factory=set)
    holidays: set[date] = field(default_factory=set)

    @classmethod
    def from_files(cls, trading_days_path: Path | None, holidays_path: Path | None = None) -> "TradingCalendar":
        result = cls()
        if trading_days_path and trading_days_path.exists():
            with trading_days_path.open(encoding="utf-8-sig", newline="") as handle:
                for row in csv.DictReader(handle):
                    raw = row.get("date") or row.get("trading_date")
                    if raw:
                        result.trading_dates.add(date.fromisoformat(raw))
        if holidays_path and holidays_path.exists():
            with holidays_path.open(encoding="utf-8-sig", newline="") as handle:
                for row in csv.DictReader(handle):
                    raw = row.get("date") or row.get("holiday")
                    if raw:
                        result.holidays.add(date.fromisoformat(raw))
        return result

    def is_krx_trading_day(self, day: date, *, allow_unconfirmed_weekday: bool = False) -> bool:
        if day.weekday() >= 5 or day in self.holidays:
            return False
        if day in self.trading_dates:
            return True
        return allow_unconfirmed_weekday

    def confirm_from_kospi(self, day: date, status: str) -> None:
        if status == "final" and day.weekday() < 5 and day not in self.holidays:
            self.trading_dates.add(day)

    def previous_trading_day(self, day: date) -> date | None:
        candidates = [value for value in self.trading_dates if value < day]
        return max(candidates) if candidates else None

    def expected_previous_trading_day(self, day: date) -> date:
        candidate = day - timedelta(days=1)
        while not self.is_krx_trading_day(candidate, allow_unconfirmed_weekday=True):
            candidate -= timedelta(days=1)
        return candidate

    @staticmethod
    def finalization_cutoff(day: date) -> datetime:
        return datetime.combine(day, time(18, 5), SEOUL)

    @staticmethod
    def scheduled_attempts(day: date) -> tuple[datetime, datetime, datetime]:
        return tuple(datetime.combine(day, value, SEOUL) for value in (time(18, 10), time(18, 30), time(19, 0)))  # type: ignore[return-value]

    def may_finalize(self, target_date: date, now: datetime) -> bool:
        now_kst = now.astimezone(SEOUL)
        return self.is_krx_trading_day(target_date) and now_kst >= self.finalization_cutoff(target_date)

    def add_weekday_range(self, start: date, end: date) -> None:
        current = start
        while current <= end:
            if current.weekday() < 5 and current not in self.holidays:
                self.trading_dates.add(current)
            current += timedelta(days=1)
