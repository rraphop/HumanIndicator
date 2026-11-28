from __future__ import annotations

from datetime import date, datetime, timedelta
from decimal import Decimal

from collectors.base import CollectorRecord
from services.trading_calendar import SEOUL


def weekday_dates_ending(target: date, count: int = 1432) -> list[date]:
    values: list[date] = []
    current = target
    while len(values) < count:
        if current.weekday() < 5:
            values.append(current)
        current -= timedelta(days=1)
    return list(reversed(values))


def synthetic_history(target: date = date(2026, 8, 4), count: int = 1432) -> list[CollectorRecord]:
    """Deterministic test-only history; it is never accepted as collected data."""

    retrieved = datetime(2026, 8, 4, 18, 10, tzinfo=SEOUL)
    records: list[CollectorRecord] = []
    for index, day in enumerate(weekday_dates_ending(target, count=count)):
        kospi = Decimal("2000") + Decimal(index) * Decimal("0.7") + Decimal((index * 17) % 31) / Decimal(10)
        eligible = Decimal(760 + index % 9)
        advances = Decimal(250 + (index * 13) % 400)
        declines = Decimal(700) - advances
        put_value = Decimal(2_000_000_000 + ((index * 37) % 1000) * 1_000_000)
        call_value = Decimal(1_800_000_000 + ((index * 29) % 900) * 1_000_000)
        vkospi = Decimal(15) + Decimal((index * 19) % 250) / Decimal(10)
        bond = Decimal(180) + Decimal(index) * Decimal("0.025") + Decimal((index * 5) % 13) / Decimal(100)
        government = Decimal("2.5") + Decimal((index * 3) % 100) / Decimal(100)
        aa = government + Decimal("0.6") + Decimal((index * 7) % 30) / Decimal(100)
        bbb = aa + Decimal("4.5") + Decimal((index * 11) % 50) / Decimal(100)
        values = {
            "kospi_close": kospi,
            "kospi200_close": kospi / Decimal("6.3"),
            "new_high_count": Decimal(10 + (index * 7) % 70),
            "new_low_count": Decimal(5 + (index * 11) % 55),
            "eligible_kospi_count": eligible,
            "advances": advances,
            "declines": declines,
            "put_option_value": put_value,
            "call_option_value": call_value,
            "vkospi": vkospi,
            "ktb_total_return_index": bond,
            "government_bond_3y_yield": government,
            "corporate_aa_3y_yield": aa,
            "corporate_bbb_3y_yield": bbb,
        }
        for field, value in values.items():
            unit = "percent" if field.endswith("yield") else "count" if field in {
                "new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines"
            } else "KRW" if field in {"put_option_value", "call_option_value"} else "index_point"
            metadata = {"fixture": "synthetic_determinism_only"}
            if field == "ktb_total_return_index":
                metadata["series_id"] = "KRX_KTB_AGGREGATE_TOTAL_RETURN"
            records.append(
                CollectorRecord(
                    day,
                    field,
                    value,
                    "SYNTHETIC_TEST_FIXTURE",
                    "tests/fixtures/2026-08-04_synthetic_determinism.json",
                    retrieved,
                    unit=unit,
                    metadata=metadata,
                )
            )
    return records

