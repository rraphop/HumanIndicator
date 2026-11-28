from __future__ import annotations

import json
import os
import tempfile
from dataclasses import dataclass
from datetime import date, datetime, time
from pathlib import Path
from typing import Any, Callable, Mapping, Protocol, Sequence

from collectors.base import CollectionBatch, CollectorError, CollectorRecord
from .chart_refresher import ChartRefresher
from .fgi_calculator import FGICalculationError, FGICalculator, FGIResult
from .raw_data_validator import PROVISIONAL_STATUSES, REQUIRED_FIELDS, RawDataValidator
from .result_writer import ResultWriter
from .trading_calendar import SEOUL, TradingCalendar


class Collector(Protocol):
    def collect(self, target_date: date, retrieved_at: datetime | None = None) -> CollectionBatch: ...


@dataclass(frozen=True)
class PipelineOutcome:
    target_date: date
    status: str
    attempt: int
    result: FGIResult | None
    failures: tuple[Mapping[str, Any], ...]
    validation_issues: tuple[Mapping[str, Any], ...]


class DailyFGIPipeline:
    # `kospi200_close` and `unchanged` feed no S1~S7 term and are intentionally
    # absent from REQUIRED_FIELDS, so neither can block a final. They are kept
    # because both are free -- KOSPI200 arrives in the same index response as
    # KOSPI, and `unchanged` is derived arithmetic -- and both are audit
    # context: advances + declines + unchanged must equal the observed count.
    expected_fields = {
        "krx_index": ("kospi_close", "kospi200_close"),
        "krx_stock": ("new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines", "unchanged"),
        "krx_derivatives": ("put_option_value", "call_option_value"),
        "krx_vkopsi": ("vkospi",),
        "bond_index": ("ktb_total_return_index",),
        "ecos_rate": ("government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"),
        # 증권사는 지수·종목 집계와 국채 3년 수익률만 제공한다. 옵션·VKOSPI·
        # 국고채 TR·회사채 금리는 엔드포인트가 없어, 실패해도 결측 자리표시자를
        # 만들 필드가 아니다.
        "toss_brokerage": (
            "kospi_close", "eligible_kospi_count", "new_high_count",
            "new_low_count", "advances", "declines", "unchanged",
            "government_bond_3y_yield",
        ),
        # 나무증권에는 지수 시세 창구가 없다. 국내 시세는 모두 상장 종목 단위라
        # kospi_close는 애초에 만들어지지 않으므로 결측 자리표시자도 두지 않는다.
        "namuh_brokerage": (
            "eligible_kospi_count", "new_high_count", "new_low_count",
            "advances", "declines", "unchanged", "government_bond_3y_yield",
        ),
        "remote_raw": tuple(sorted({
            "kospi_close", "kospi200_close", "new_high_count", "new_low_count",
            "eligible_kospi_count", "advances", "declines", "put_option_value",
            "call_option_value", "vkospi", "ktb_total_return_index",
            "government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield",
        })),
    }

    def __init__(
        self,
        *,
        collectors: Mapping[str, Collector],
        calendar: TradingCalendar,
        writer: ResultWriter,
        validator: RawDataValidator | None = None,
        calculator: FGICalculator | None = None,
        chart_refresher: ChartRefresher | None = None,
        progress_callback: Callable[[float, str, str | None], None] | None = None,
    ) -> None:
        self.collectors = dict(collectors)
        self.calendar = calendar
        self.writer = writer
        self.validator = validator or RawDataValidator()
        self.calculator = calculator or FGICalculator()
        self.chart_refresher = chart_refresher or ChartRefresher(writer)
        self.progress_callback = progress_callback
        self.state_path = writer.data_directory / "kospi_fgi_v2_1_job_state.json"

    def run(
        self,
        target_date: date,
        *,
        now: datetime,
        force: bool = False,
        collect_only: bool = False,
        require_previous: bool = True,
        reuse_complete_raw: bool = True,
        intraday: bool = False,
        provisional_close: bool = False,
    ) -> PipelineOutcome:
        self._report_progress(0.02, "거래일 확인", target_date.isoformat())
        now_kst = now.astimezone(SEOUL)
        existing_state = self._read_state().get(target_date.isoformat(), {})
        saved_result = self.writer.load_result(target_date)
        if existing_state.get("last_status") == "final" and not force and saved_result is not None and saved_result.status == "final":
            # A previous process may have saved CSV before failing to sync SQLite.
            # The final itself is safe on disk, so a failed re-sync is reported
            # the same way the calculation path reports it instead of escaping
            # as an exception that hides which day was affected.
            try:
                self.chart_refresher.refresh(self.writer.load_raw_records())
            except Exception as error:
                failure = {"code": "chart_refresh_failed", "message": str(error), "source": "chart_refresher"}
                self._report_progress(1.0, "그래프 갱신 실패", str(error))
                return PipelineOutcome(
                    target_date,
                    "chart_refresh_failed",
                    int(existing_state.get("attempts", 0)),
                    saved_result,
                    (failure,),
                    (),
                )
            self._report_progress(1.0, "계산 완료", "기존 확정값 사용")
            return PipelineOutcome(
                target_date,
                "already_final",
                int(existing_state.get("attempts", 0)),
                None,
                (),
                (),
            )
        # 3회 제한은 마감 후 확정 재시도를 위한 것이다. 장중 잠정치는 장이 열려
        # 있는 동안 몇 번이고 다시 뽑는 것이 정상이므로 그 예산을 쓰지 않는다.
        attempt = self._register_attempt(target_date, now_kst, force=force or intraday)
        failures: list[Mapping[str, Any]] = []
        all_records: list[CollectorRecord] = []
        payloads: dict[str, Any] = {}

        if not self.calendar.is_krx_trading_day(target_date, allow_unconfirmed_weekday=True):
            failure = {"code": "not_trading_day", "message": "KRX 거래일이 아닙니다.", "source": "trading_calendar"}
            self._log(target_date, now_kst, attempt, "skipped", [failure], [])
            self._report_progress(1.0, "계산 중단", "KRX 휴장일")
            return PipelineOutcome(target_date, "skipped", attempt, None, (failure,), ())
        # 오늘의 잠정 두 단계는 KRX 확정 전에 도는 것이 목적이므로 18:05
        # 게이트를 지난다. 대신 결과가 final이 될 수 없고, 기존 final을
        # 덮어쓰지도 못한다.
        if not intraday and not provisional_close and now_kst < self.calendar.finalization_cutoff(target_date):
            failure = {"code": "before_finalization_cutoff", "message": "18:05 KST 이전에는 final을 생성하지 않습니다.", "source": "trading_calendar"}
            self._log(target_date, now_kst, attempt, "validation_failed", [failure], [])
            self._report_progress(1.0, "계산 중단", "장 마감 자료 확정 전")
            return PipelineOutcome(target_date, "validation_failed", attempt, None, (failure,), ())

        # Re-collecting a day whose raw store is already complete and final buys
        # nothing: every S1~S7 input is fixed once the exchange closes. Catching
        # up hundreds of days used to re-request all of them, which is why a
        # backlog cost minutes per trading day instead of a fraction of a second.
        stored = self.writer.load_raw_records()
        if reuse_complete_raw and self._has_complete_final_raw(stored, target_date):
            self._report_progress(0.60, "원자료 재사용", "이미 확정된 원자료 사용")
            self.calendar.confirm_from_kospi(target_date, "final")
            payloads["reused_raw"] = {
                "method": "stored_final_raw",
                "note": "확정 원자료가 이미 있어 자료원에 다시 요청하지 않았습니다.",
            }
            return self._finish(
                target_date,
                stored=stored,
                payloads=payloads,
                failures=failures,
                attempt=attempt,
                now_kst=now_kst,
                collect_only=collect_only,
                require_previous=require_previous,
                intraday=intraday,
                provisional_close=provisional_close,
            )

        collector_count = max(1, len(self.collectors))
        for index, (name, collector) in enumerate(self.collectors.items()):
            self._report_progress(
                0.05 + (index / collector_count) * 0.55,
                "원자료 수집",
                f"{index + 1}/{collector_count} · {name}",
            )
            try:
                batch = collector.collect(target_date, retrieved_at=now_kst)
                all_records.extend(batch.records)
                payloads[name] = batch.raw_payload
                if batch.diagnostics:
                    payloads[f"{name}_diagnostics"] = batch.diagnostics
            except CollectorError as error:
                failure = error.as_dict()
                failure["collector"] = name
                failures.append(failure)
                for field in self.expected_fields.get(name, ()):
                    all_records.append(
                        CollectorRecord(target_date, field, None, error.source, "", now_kst, status=error.code, metadata={"error": error.as_dict()})
                    )
            except Exception as error:
                is_network_error = isinstance(error, (TimeoutError, ConnectionError, OSError))
                failure_code = "collector_network_error" if is_network_error else "collector_schema_changed"
                failure_message = (
                    f"자료원 연결이 일시적으로 끊겼습니다: {error}"
                    if is_network_error
                    else f"수집기에서 예상하지 못한 응답/파싱 오류가 발생했습니다: {error}"
                )
                failure = {
                    "code": failure_code,
                    "message": failure_message,
                    "source": name,
                    "retryable": True,
                    "details": {"exception_type": type(error).__name__},
                    "collector": name,
                }
                failures.append(failure)
                for field in self.expected_fields.get(name, ()):
                    all_records.append(
                        CollectorRecord(target_date, field, None, name, "", now_kst, status=failure_code, metadata={"error": failure})
                    )

        self._report_progress(0.62, "원자료 저장", target_date.isoformat())
        self.writer.upsert_raw(all_records)
        kospi = next((record for record in all_records if record.field == "kospi_close" and record.status == "final"), None)
        if kospi:
            self.calendar.confirm_from_kospi(target_date, kospi.status)
        stored = self.writer.load_raw_records()
        return self._finish(
            target_date,
            stored=stored,
            payloads=payloads,
            failures=failures,
            attempt=attempt,
            now_kst=now_kst,
            collect_only=collect_only,
            require_previous=require_previous,
            intraday=intraday,
            provisional_close=provisional_close,
        )

    def _finish(
        self,
        target_date: date,
        *,
        stored: Sequence[CollectorRecord],
        payloads: Mapping[str, Any],
        failures: list[Mapping[str, Any]],
        attempt: int,
        now_kst: datetime,
        collect_only: bool,
        require_previous: bool,
        intraday: bool = False,
        provisional_close: bool = False,
    ) -> PipelineOutcome:
        """Validate, calculate and persist from whatever raw is now on disk."""

        target_records = [record for record in stored if record.date == target_date]
        previous_date = self.calendar.expected_previous_trading_day(target_date)
        previous_records = [record for record in stored if previous_date is not None and record.date == previous_date]
        self._report_progress(0.72, "원자료 검증", "필수 항목·날짜·이상치 확인")
        validation = self.validator.validate(
            target_records,
            target_date=target_date,
            now=now_kst,
            calendar=self.calendar,
            previous_records=previous_records,
            require_previous=require_previous,
            intraday=intraday,
            provisional_close=provisional_close,
        )
        snapshot = self.writer.write_snapshot(
            target_date,
            target_records,
            collector_payloads=payloads,
            failures=failures,
            validation_issues=[issue.as_dict() for issue in validation.issues],
        )
        blocking_failures = self._blocking_failures(
            failures, target_records,
            intraday=intraday, provisional_close=provisional_close,
        )
        if blocking_failures or not validation.valid:
            status = validation.status if not validation.valid else "collection_failed"
            self._log(target_date, now_kst, attempt, status, failures, [issue.as_dict() for issue in validation.issues])
            self._report_progress(1.0, "원자료 수집 중단", status)
            return PipelineOutcome(target_date, status, attempt, None, tuple(failures), tuple(issue.as_dict() for issue in validation.issues))

        # Advisory anomalies do not block, but they must never be silently
        # dropped: they travel with the successful outcome so the log, the CLI
        # output and the app can all show what looked unusual.
        advisories = tuple(issue.as_dict() for issue in validation.advisory_issues)

        if collect_only:
            self._log(target_date, now_kst, attempt, "raw_final", [], advisories)
            self._report_progress(1.0, "원자료 구축 완료", target_date.isoformat())
            return PipelineOutcome(target_date, "raw_final", attempt, None, (), advisories)

        self._report_progress(0.84, "백분위 지수 계산", "S1~S7 산식 적용")
        try:
            # v2.1 12항의 결측 정책을 통과시키려면 계산기가 판단해야 한다. 완전한
            # 날에는 strict 경로와 같은 값을 내고, 결측이 있는 날만 승계·잠정·유지로
            # 갈린다.
            previous_result = None
            previous_day = self.calendar.previous_trading_day(target_date)
            if previous_day is not None:
                previous_result = self.writer.load_result(previous_day)
            # 장중은 계산 버튼을 누른 바로 그 시각의 현재가가 기준이고,
            # 장 종료 후는 정규장 종가 시각(15:30)이 기준이다.
            data_cutoff_at = (
                now_kst if intraday
                else datetime.combine(target_date, time(15, 30), SEOUL)
            )
            result = self.calculator.calculate_provisional(
                stored,
                target_date=target_date,
                calculated_at=now_kst,
                data_cutoff_at=data_cutoff_at,
                raw_snapshot_path=str(snapshot),
                previous_result=previous_result,
                intraday=intraday,
                provisional_close=provisional_close,
            )
        except FGICalculationError as error:
            failure = {"code": "calculation_blocked", "message": str(error), "source": "fgi_calculator"}
            failures.append(failure)
            self._log(target_date, now_kst, attempt, "calculation_blocked", failures, advisories)
            self._report_progress(1.0, "계산 중단", "비교 이력 부족")
            return PipelineOutcome(target_date, "calculation_blocked", attempt, None, tuple(failures), advisories)
        self.writer.upsert_result(result)
        self._report_progress(0.94, "그래프 갱신", "최종 지수 저장 완료")
        try:
            self.chart_refresher.refresh(stored)
        except Exception as error:
            failure = {"code": "chart_refresh_failed", "message": str(error), "source": "chart_refresher"}
            failures.append(failure)
            self._log(target_date, now_kst, attempt, "chart_refresh_failed", failures, [])
            self._report_progress(1.0, "그래프 갱신 실패", str(error))
            return PipelineOutcome(target_date, "chart_refresh_failed", attempt, result, tuple(failures), advisories)
        # The day's own status decides the outcome; 12항 can legitimately produce
        # a provisional or a carried-forward day rather than a final one.
        self._log(target_date, now_kst, attempt, result.status, [], advisories)
        self._report_progress(1.0, "계산 완료", target_date.isoformat())
        return PipelineOutcome(target_date, result.status, attempt, result, (), advisories)

    def _blocking_failures(
        self,
        failures: Sequence[Mapping[str, Any]],
        target_records: Sequence[CollectorRecord],
        *,
        intraday: bool,
        provisional_close: bool,
    ) -> list[Mapping[str, Any]]:
        """The failures that must stop the day, out of everything that went wrong.

        A collector failure only matters if it left a required field without a
        value. The supplementary brokerage runs after KRX and fills the same
        fields, so KRX not having published today's figures yet is exactly the
        situation the 장 종료 후 잠정치 exists for -- blocking on it made that
        tier unreachable. A hole nothing filled still blocks, so the confirmed
        path is unchanged: it only ever reaches here with every field final.

        Today's intraday and post-close provisional runs are the cases where KRX
        failures are expected rather than informative: the Open API has not yet
        published that session. They are recorded and stepped over; the
        calculator carries the components those missing sources would have fed.
        """

        if intraday or provisional_close:
            return []
        usable = {"final"} | PROVISIONAL_STATUSES
        covered = {
            record.field for record in target_records
            if record.value is not None and record.status in usable
        }
        blocking = []
        for failure in failures:
            collector = str(failure.get("collector", ""))
            if collector not in self.expected_fields:
                # An unrecognised source cannot be reasoned about; keep it fatal.
                blocking.append(failure)
                continue
            if not (set(self.expected_fields[collector]) & REQUIRED_FIELDS) <= covered:
                blocking.append(failure)
        return blocking

    @staticmethod
    def _has_complete_final_raw(records: Sequence[CollectorRecord], target_date: date) -> bool:
        confirmed = {
            record.field
            for record in records
            if record.date == target_date and record.status == "final" and record.value is not None
        }
        return REQUIRED_FIELDS.issubset(confirmed)

    def _report_progress(self, fraction: float, phase: str, detail: str | None = None) -> None:
        if self.progress_callback is not None:
            self.progress_callback(max(0.0, min(1.0, fraction)), phase, detail)

    def _register_attempt(self, target_date: date, now: datetime, *, force: bool) -> int:
        state = self._read_state()
        key = target_date.isoformat()
        current = state.get(key, {})
        attempts = int(current.get("attempts", 0))
        if attempts >= 3 and not force:
            raise RuntimeError(f"{key} 작업은 이미 최대 3회 실행되었습니다.")
        attempts += 1
        state[key] = {
            **current,
            "attempts": attempts,
            "last_attempt_at": now.isoformat(),
            "last_status": "running",
        }
        self._write_json_atomic(self.state_path, state)
        return attempts

    def _read_state(self) -> dict[str, Any]:
        if not self.state_path.exists():
            return {}
        try:
            payload = json.loads(self.state_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError) as error:
            raise RuntimeError(f"작업 상태 파일을 읽을 수 없습니다: {error}") from error
        if not isinstance(payload, dict):
            raise RuntimeError("작업 상태 파일 형식이 변경되었습니다.")
        return payload

    def _record_status(self, target_date: date, status: str) -> None:
        state = self._read_state()
        key = target_date.isoformat()
        current = state.get(key, {})
        state[key] = {**current, "last_status": status}
        self._write_json_atomic(self.state_path, state)

    def _log(
        self,
        target_date: date,
        now: datetime,
        attempt: int,
        status: str,
        failures: Sequence[Mapping[str, Any]],
        issues: Sequence[Mapping[str, Any]],
    ) -> None:
        self.writer.append_log({"date": target_date.isoformat(), "attempt": attempt, "run_at_kst": now.isoformat(), "status": status, "failures": list(failures), "validation_issues": list(issues)})
        self._record_status(target_date, status)

    @staticmethod
    def _write_json_atomic(path: Path, payload: Mapping[str, Any]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary: str | None = None
        try:
            with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as handle:
                temporary = handle.name
                json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
                handle.write("\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
