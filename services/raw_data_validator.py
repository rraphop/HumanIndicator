from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal
from typing import Any, Iterable, Mapping, Sequence

from collectors.base import CollectorRecord
from .trading_calendar import SEOUL, TradingCalendar


# KOSPI200 종가는 VKOSPI 결측 시 실현변동성 대체를 구현할 때만 필요하다.
# 현재 정식 계산은 VKOSPI가 final인 날만 허용하므로 템플릿에 없는
# kospi200_close를 무조건 요구해 정상 CSV를 막지 않는다.
REQUIRED_FIELDS = {
    "kospi_close",
    "new_high_count",
    "new_low_count",
    "eligible_kospi_count",
    "advances",
    "declines",
    "put_option_value",
    "call_option_value",
    "vkospi",
    "ktb_total_return_index",
    "government_bond_3y_yield",
    "corporate_aa_3y_yield",
    "corporate_bbb_3y_yield",
}


@dataclass(frozen=True)
class ValidationIssue:
    status: str
    field: str | None
    message: str
    details: Mapping[str, Any]

    def as_dict(self) -> dict[str, Any]:
        return {"status": self.status, "field": self.field, "message": self.message, "details": dict(self.details)}


# Raw statuses that carry a real observation which the exchange has not confirmed
# yet: a brokerage's closing quote after the session, or its live quote during it.
PROVISIONAL_STATUSES = frozenset({"provisional_close", "provisional_intraday"})


# A `manual_review` issue means "an unusual but internally consistent value was
# observed", not "this data is unusable". Treating it as fatal used to stop the
# catch-up loop for good: one large index move left every later trading day
# uncalculated with no way to acknowledge it from the app, and `--force` does
# not bypass validation. Anomalies are therefore advisory by default -- they are
# recorded in the result log, the daily snapshot and the run outcome so they stay
# visible -- while genuine integrity failures still block `final`.
# `missing` joins the advisory set because v2.1 12항 gives absent inputs their own
# policy: one gap still publishes the day, two mark it provisional, three hold the
# previous index. Blocking here would pre-empt that policy and, as it did before,
# stop a whole catch-up on the first incomplete day. Integrity failures -- wrong
# date, wrong unit, duplicated field, changed bond series -- still block.
# The provisional statuses are advisory for the same reason, and blocking them
# made the whole supplementary-source path unreachable: a brokerage value is what
# the 잠정치 tiers are made of, and refusing it here meant the calculator -- which
# already knows how to accept one and mark the day non-final for it -- never ran.
# Nothing here can promote such a day to `final`; only the calculator decides the
# status, and any unofficial input it consumes leaves the day provisional.
ADVISORY_STATUSES = frozenset({"manual_review", "missing"}) | PROVISIONAL_STATUSES


@dataclass(frozen=True)
class ValidationResult:
    issues: tuple[ValidationIssue, ...]
    anomalies_block_final: bool = False

    @property
    def blocking_issues(self) -> tuple[ValidationIssue, ...]:
        if self.anomalies_block_final:
            return self.issues
        return tuple(issue for issue in self.issues if issue.status not in ADVISORY_STATUSES)

    @property
    def advisory_issues(self) -> tuple[ValidationIssue, ...]:
        if self.anomalies_block_final:
            return ()
        return tuple(issue for issue in self.issues if issue.status in ADVISORY_STATUSES)

    @property
    def valid(self) -> bool:
        return not self.blocking_issues

    @property
    def status(self) -> str:
        blocking = self.blocking_issues
        priorities = ("validation_failed", "manual_review", "stale_source", "missing")
        for priority in priorities:
            if any(issue.status == priority for issue in blocking):
                return priority
        return "final" if not blocking else blocking[0].status


class RawDataValidator:
    def __init__(
        self,
        *,
        valid_stock_count_change_limit: Decimal = Decimal("0.10"),
        rate_change_limit_percentage_points: Decimal = Decimal("1.00"),
        kospi_return_limit: Decimal = Decimal("0.15"),
        vkospi_change_limit: Decimal = Decimal("0.50"),
        bond_index_return_limit: Decimal = Decimal("0.05"),
        anomalies_block_final: bool = False,
    ) -> None:
        self.anomalies_block_final = anomalies_block_final
        self.valid_stock_count_change_limit = valid_stock_count_change_limit
        self.rate_change_limit = rate_change_limit_percentage_points
        self.kospi_return_limit = kospi_return_limit
        self.vkospi_change_limit = vkospi_change_limit
        self.bond_index_return_limit = bond_index_return_limit

    def validate(
        self,
        records: Sequence[CollectorRecord],
        *,
        target_date: date,
        now: datetime,
        calendar: TradingCalendar,
        previous_records: Sequence[CollectorRecord] = (),
        require_previous: bool = True,
        intraday: bool = False,
        provisional_close: bool = False,
    ) -> ValidationResult:
        issues: list[ValidationIssue] = []
        by_field = self._by_field(records, target_date, issues)
        expected_previous = calendar.expected_previous_trading_day(target_date)
        previous_dates = {record.date for record in previous_records}
        connected_previous = [record for record in previous_records if record.date == expected_previous]
        previous = self._by_field(connected_previous, None, [])

        if target_date > now.astimezone(SEOUL).date():
            issues.append(ValidationIssue("validation_failed", None, "미래 날짜 원자료입니다.", {}))
        # 오늘의 두 잠정 단계는 KRX Open API가 그날 자료를 공개하기 전에 만든다.
        # 장중은 현재가, 장 종료 후는 증권사 종가를 쓰므로 KRX 확정과 18:05
        # 게이트를 적용하지 않는다. 둘 다 계산기가 절대 final로 올리지 않는다.
        if intraday or provisional_close:
            pass
        elif not calendar.is_krx_trading_day(target_date):
            issues.append(ValidationIssue("validation_failed", "kospi_close", "대상일 KRX 거래일이 final KOSPI 종가로 확인되지 않았습니다.", {}))
        elif now.astimezone(SEOUL) < calendar.finalization_cutoff(target_date):
            issues.append(ValidationIssue("validation_failed", None, "거래일 18:05 KST 이전에는 final을 생성할 수 없습니다.", {}))

        # 장중과 장 종료 직후에는 KRX가 그날 자료를 아직 아무것도 공개하지 않았다.
        # 그때 빈 항목을 "필수 원자료가 없습니다"로 적으면 수집이 실패한 것처럼
        # 읽히므로, 실제로 벌어진 일 -- 아직 공개 전 -- 을 그대로 적는다.
        missing_message = (
            "KRX가 아직 공개하지 않은 항목입니다."
            if intraday or provisional_close
            else "필수 원자료가 없습니다."
        )
        for field in sorted(REQUIRED_FIELDS):
            record = by_field.get(field)
            if record is None:
                issues.append(ValidationIssue("missing", field, missing_message, {}))
            elif record.value is None:
                # Collectors insert a nil placeholder with their concrete failure
                # status.  Preserve that root cause instead of turning every
                # authentication/network error into another generic `missing`.
                # Mid-session there is no root cause to preserve: the exchange
                # publishes none of this until the close, so a live run treats an
                # empty required field as the plain gap 12항 already covers.
                status = "missing" if intraday or provisional_close else record.status if record.status != "final" else "missing"
                message = "필수 원자료 수집에 실패했습니다." if status != "missing" else missing_message
                issues.append(ValidationIssue(status, field, message, {}))
            elif record.status in PROVISIONAL_STATUSES:
                issues.append(ValidationIssue(record.status, field, "거래소 확정값이 아닌 보조 자료원 값입니다.", {"source": record.source}))
            elif record.status != "final":
                issues.append(ValidationIssue(record.status, field, "필수 원자료가 final 상태가 아닙니다.", {}))

        if require_previous:
            if expected_previous not in previous_dates:
                issues.append(
                    ValidationIssue(
                        "validation_failed",
                        None,
                        "전 거래일 원자료가 정확히 연결되지 않았습니다.",
                        {"expected_previous": expected_previous.isoformat(), "available": sorted(day.isoformat() for day in previous_dates)},
                    )
                )

        call_value = self._decimal(by_field.get("call_option_value"))
        if call_value is not None and call_value <= 0:
            issues.append(ValidationIssue("validation_failed", "call_option_value", "PCR 분모가 0 이하입니다.", {}))

        # 값이 없는 레코드는 수집 실패의 자리표시자다. 단위도 계열도 실려 있을 리
        # 없으므로, 이미 결측으로 보고된 것을 단위·계열 무결성 위반으로 한 번 더
        # 세면 안 된다. 그렇게 세면 자료원 하나가 쉬어 간 날이 결측이 아니라
        # 자료 오염으로 분류되어, 잠정치가 나올 수 있는 날까지 막혔다.
        for field in ("government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"):
            record = by_field.get(field)
            if record and record.value is not None and record.unit != "percent":
                issues.append(ValidationIssue("validation_failed", field, "금리 단위가 percent가 아닙니다.", {"unit": record.unit}))

        bond = by_field.get("ktb_total_return_index")
        previous_bond = previous.get("ktb_total_return_index")
        if bond and previous_bond and bond.value is not None and previous_bond.value is not None:
            current_series = str(bond.metadata.get("series_id", ""))
            previous_series = str(previous_bond.metadata.get("series_id", ""))
            if not current_series or current_series != previous_series:
                issues.append(ValidationIssue("validation_failed", "ktb_total_return_index", "국고채 TR 지수 계열이 전일과 다릅니다.", {"current": current_series, "previous": previous_series}))

        self._relative_change_issue(by_field, previous, "eligible_kospi_count", self.valid_stock_count_change_limit, issues, "validation_failed")
        self._relative_change_issue(by_field, previous, "kospi_close", self.kospi_return_limit, issues, "manual_review")
        self._relative_change_issue(by_field, previous, "vkospi", self.vkospi_change_limit, issues, "manual_review")
        self._relative_change_issue(by_field, previous, "ktb_total_return_index", self.bond_index_return_limit, issues, "manual_review")
        for field in ("government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"):
            current = self._decimal(by_field.get(field))
            prior = self._decimal(previous.get(field))
            if current is not None and prior is not None and abs(current - prior) > self.rate_change_limit:
                issues.append(ValidationIssue("manual_review", field, "금리 일변동이 설정 한도를 초과했습니다.", {"change_percentage_points": float(current - prior), "limit": float(self.rate_change_limit)}))

        return ValidationResult(
            tuple(self._deduplicate(issues)),
            anomalies_block_final=self.anomalies_block_final,
        )

    @staticmethod
    def _by_field(
        records: Sequence[CollectorRecord], target_date: date | None, issues: list[ValidationIssue]
    ) -> dict[str, CollectorRecord]:
        result: dict[str, CollectorRecord] = {}
        for record in records:
            if target_date is not None and record.date != target_date:
                issues.append(ValidationIssue("stale_source", record.field, "자료원 날짜가 대상일과 다릅니다.", {"source_date": record.date.isoformat(), "target_date": target_date.isoformat()}))
                continue
            existing = result.get(record.field)
            if existing is not None:
                issues.append(ValidationIssue("validation_failed", record.field, "동일 date+field가 수집 배치에 중복되었습니다.", {}))
            result[record.field] = record
        return result

    @staticmethod
    def _decimal(record: CollectorRecord | None) -> Decimal | None:
        if record is None or record.value is None:
            return None
        return record.value if isinstance(record.value, Decimal) else Decimal(str(record.value))

    def _relative_change_issue(
        self,
        current: Mapping[str, CollectorRecord],
        previous: Mapping[str, CollectorRecord],
        field: str,
        limit: Decimal,
        issues: list[ValidationIssue],
        status: str,
    ) -> None:
        value = self._decimal(current.get(field))
        prior = self._decimal(previous.get(field))
        if value is None or prior is None or prior == 0:
            return
        change = abs(value / prior - 1)
        if change > limit:
            issues.append(ValidationIssue(status, field, "전일 대비 변동이 설정 한도를 초과했습니다.", {"relative_change": float(change), "limit": float(limit)}))

    @staticmethod
    def _deduplicate(issues: Iterable[ValidationIssue]) -> list[ValidationIssue]:
        seen: set[tuple[str, str | None, str]] = set()
        result: list[ValidationIssue] = []
        for issue in issues:
            key = (issue.status, issue.field, issue.message)
            if key not in seen:
                seen.add(key)
                result.append(issue)
        return result
