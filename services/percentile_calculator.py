from __future__ import annotations

from decimal import Decimal
from typing import Iterable


def average_rank_percentile(current: Decimal, comparison_set: Iterable[Decimal]) -> Decimal:
    values = list(comparison_set)
    if not values or current not in values:
        raise ValueError("current must occur in a non-empty comparison set")
    lower = sum(value < current for value in values)
    equal = sum(value == current for value in values)
    average_rank = Decimal(lower) + (Decimal(equal) + 1) / 2
    return (average_rank - Decimal("0.5")) / Decimal(len(values)) * 100
