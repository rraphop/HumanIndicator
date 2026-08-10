#!/usr/bin/env python3
from __future__ import annotations

import argparse
import atexit
import fcntl
import json
import os
import sqlite3
import sys
import time
# `time` 모듈이 이미 위에서 import돼 있다. datetime.time을 같은 이름으로 들이면
# 그것을 가려 prune_stale_progress_files()의 time.time()이 죽는다.
from datetime import date, datetime, timedelta
from datetime import time as clock_time
from decimal import Decimal
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from collectors.bond_index_collector import BondIndexCollector
from collectors.base import CollectorError
from collectors.ecos_rate_collector import ECOSRateCollector
from collectors.krx_client import KRXDataClient
from collectors.krx_derivatives_collector import KRXDerivativesCollector
from collectors.krx_index_collector import KRXIndexCollector
from collectors.krx_stock_collector import KRXStockCollector
from collectors.krx_vkopsi_collector import KRXVKOSPICollector
from collectors.kospi_universe import KOSPIUniverseCache
from collectors.playwright_fallback import KRXPlaywrightDownloadFallback
from collectors.remote_raw_collector import RemoteRawCollector
from collectors.toss_client import TossOpenAPIClient
from collectors.toss_collector import TossBrokerageCollector
from services.chart_refresher import ChartRefresher
from services.pipeline import DailyFGIPipeline
from services.raw_data_validator import ADVISORY_STATUSES, REQUIRED_FIELDS, RawDataValidator
from services.result_writer import ResultWriter
from services.trading_calendar import SEOUL, TradingCalendar


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="KOSPI FGI v2.1 daily official-source collection")
    parser.add_argument("--date", type=date.fromisoformat)
    parser.add_argument("--now", type=datetime.fromisoformat, help="Test/operations override; timezone required")
    parser.add_argument("--data-dir", type=Path, default=PROJECT_ROOT / "Data")
    parser.add_argument("--config", type=Path, default=PROJECT_ROOT / "config" / "kospi_fgi_v2_1.json")
    parser.add_argument("--app-db", type=Path, help="Optional HumanIndicator SQLite path")
    parser.add_argument("--enable-playwright", action="store_true", help="Use only after KRX direct request requires login")
    parser.add_argument("--force", action="store_true", help="Operator-only retry beyond the automatic three-attempt limit")
    parser.add_argument("--raw-api-endpoint", help="Optional raw-record API; uses the same S1-S7 calculator")
    parser.add_argument("--import-wide-csv", type=Path, help="Import a template-shaped raw CSV into the cumulative raw store")
    parser.add_argument("--intraday", action="store_true", help="장중 잠정치 계산: 18:05 게이트를 지나고 final을 만들지 않습니다")
    parser.add_argument("--bootstrap", action="store_true", help="Build the minimum 1,384-trading-day raw history, resumably")
    parser.add_argument("--progress-file", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--check-krx-open-api", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--self-check", action="store_true", help=argparse.SUPPRESS)
    return parser.parse_args()


ACTIVE_RUN_FILENAME = "kospi_fgi_v2_1_active_run.json"

#: 하루가 정상적으로 산출된 것으로 보는 상태들. v2.1 12항의 잠정치와 전 거래일
#: 지수 유지가 여기 포함되는 것은, 그것들이 실패가 아니라 그 규칙이 지시한 결과이기
#: 때문이다. `provisional_missing_data`는 이 이름들이 정리되기 전의 표기다.
CATCH_UP_SUCCESS_STATUSES = frozenset({
    "final", "already_final", "provisional_close", "intraday_provisional",
    "carried_forward", "provisional_missing_data",
})


class ProgressReporter:
    """Publish progress to the caller's file and to a shared active-run file.

    The caller-specific file belongs to the app instance that started this
    worker.  That instance can quit while the worker keeps running, so the
    same payload is also published to one well-known path carrying this
    process id, letting any later app instance reattach to the run in flight.
    """

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.active_path: Path | None = None
        self.target_date: str | None = None

    def publish_active_run(self, path: Path) -> None:
        self.active_path = path
        atexit.register(self.clear_active_run)

    def clear_active_run(self) -> None:
        if self.active_path is not None:
            self.active_path.unlink(missing_ok=True)

    def set_target(self, target_date: date) -> None:
        self.target_date = target_date.isoformat()

    def report(self, fraction: float, phase: str, detail: str | None = None) -> None:
        payload = {
            "fraction": max(0.0, min(1.0, float(fraction))),
            "phase": phase,
            "detail": detail,
            "target_date": self.target_date,
        }
        for path, extra in ((self.path, {}), (self.active_path, {"pid": os.getpid()})):
            if path is None:
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
            temporary.write_text(json.dumps({**payload, **extra}, ensure_ascii=False), encoding="utf-8")
            os.replace(temporary, path)


def holidays_path(data_dir: Path) -> Path:
    """Locate the exchange-holiday list, preferring a user-maintained copy.

    The packaged app runs with --data-dir pointing at Application Support while
    the shipped holiday list lives beside the code inside the bundle, so looking
    only in the data directory silently found nothing and every holiday had to be
    rediscovered through failed API probes.
    """

    override = data_dir / "krx_holidays.csv"
    if override.exists():
        return override
    return PROJECT_ROOT / "Data" / "krx_holidays.csv"


def prune_stale_progress_files(data_dir: Path, *, older_than_seconds: float = 6 * 3600) -> None:
    """Delete progress files orphaned by app instances that never came back.

    The app removes its own file when a run ends, but a crash or force-quit
    leaves one behind forever. A live run keeps rewriting its file, so its
    modification time stays recent and it is never a candidate here.
    """

    cutoff = time.time() - older_than_seconds
    for path in data_dir.glob("fgi-progress-*.json"):
        try:
            if path.stat().st_mtime < cutoff:
                path.unlink(missing_ok=True)
        except OSError:
            continue


def acquire_execution_lock(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = path.open("a+")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        return None
    return handle


def discover_app_database(explicit: Path | None) -> Path | None:
    if explicit:
        return explicit.expanduser().resolve()
    candidates = [
        Path.home() / "Library/Application Support/HumanIndicator/human_indicator.sqlite3",
        Path.home() / "Library/Containers/com.personal.HumanIndicator/Data/Library/Application Support/HumanIndicator/human_indicator.sqlite3",
    ]
    return next((path for path in candidates if path.exists()), None)


def app_database_has_final(app_database: Path | None, target_date: date) -> bool:
    """Return whether the app already owns an authoritative final for a day.

    Imported/verified finals are first-class results in the app.  Re-running
    the raw collector for the same day would only produce a misleading KRX
    authentication error while the visible final remains correctly protected.
    """

    if app_database is None or not app_database.exists():
        return False
    try:
        connection = sqlite3.connect(str(app_database), timeout=5)
        connection.execute("PRAGMA query_only = ON")
        row = connection.execute(
            """SELECT 1 FROM market_snapshots
            WHERE day_key = ? AND fear_greed_status = 'final'
              AND fear_greed_score IS NOT NULL
            LIMIT 1""",
            (target_date.isoformat(),),
        ).fetchone()
        return row is not None
    except sqlite3.Error:
        return False
    finally:
        if "connection" in locals():
            connection.close()


def main() -> int:
    args = arguments()
    if args.self_check:
        print(json.dumps({"status": "ok", "calculator": "kospi_fgi_v2_1"}, ensure_ascii=False))
        return 0
    progress = ProgressReporter(args.progress_file)
    execution_lock = None
    if not args.check_krx_open_api:
        execution_lock = acquire_execution_lock(args.data_dir / "kospi_fgi_v2_1.lock")
        if execution_lock is None:
            # Never publish progress here. This invocation performs no work, and
            # reporting a fraction would overwrite the gauge of the run that is
            # actually in flight -- reporting 1.0 in particular made a rejected
            # button press look like a finished calculation.
            print(json.dumps({
                "date": args.date.isoformat() if args.date else "-",
                "status": "already_running",
                "attempt": 0,
                "result": None,
                "failures": [{
                    "code": "worker_already_running",
                    "message": "이미 원자료 계산이 실행 중입니다.",
                    "source": "process_lock",
                    "retryable": True,
                    "details": {},
                }],
                "validation_issues": [],
            }, ensure_ascii=False, indent=2))
            return 3
        progress.publish_active_run(args.data_dir / ACTIVE_RUN_FILENAME)
        prune_stale_progress_files(args.data_dir)
    progress.report(0.0, "실행 준비", "자동 계산 모듈을 시작하는 중")
    config = json.loads(args.config.read_text(encoding="utf-8"))
    krx = config["krx"]
    enable_playwright = args.enable_playwright or os.environ.get("KOSPI_FGI_ENABLE_PLAYWRIGHT") == "1"
    fallback = KRXPlaywrightDownloadFallback(krx.get("playwright_screens", {})) if enable_playwright else None
    client = KRXDataClient(
        browser_fallback=fallback,
        open_api_auth_key=os.environ.get("KRX_OPEN_API_AUTH_KEY") or None,
        cache_directory=args.data_dir / "krx-open-api-cache",
    )
    writer = ResultWriter(args.data_dir)
    import_summary = None
    if args.import_wide_csv:
        import_summary = writer.import_wide_raw_csv(args.import_wide_csv.expanduser().resolve())
        if not args.bootstrap and args.date is None:
            print(json.dumps({
                "date": "-",
                "status": "raw_imported",
                **import_summary,
            }, ensure_ascii=False, indent=2))
            return 0
    calendar = TradingCalendar.from_files(
        args.data_dir / "krx_trading_days.csv",
        holidays_path(args.data_dir),
    )
    for record in writer.load_raw_records():
        if record.field == "kospi_close" and record.status == "final":
            calendar.confirm_from_kospi(record.date, record.status)
    now = args.now or datetime.now(SEOUL)
    if now.tzinfo is None:
        raise SystemExit("--now에는 시간대 오프셋이 필요합니다.")
    if args.check_krx_open_api:
        target_date = args.date or select_target_date(now, calendar, krx_open_api=True)
        progress.set_target(target_date)
        progress.report(0.1, "KRX Open API 확인", "6개 승인 서비스에 직접 요청하는 중")
        check = client.check_open_api_services(target_date)
        progress.report(1.0, "KRX Open API 확인 완료", check.get("status"))
        print(json.dumps(check, ensure_ascii=False, indent=2))
        return 0
    validator_config = config.get("validation", {})
    validator = RawDataValidator(
        valid_stock_count_change_limit=Decimal(str(validator_config.get("valid_stock_count_change_limit", 0.10))),
        rate_change_limit_percentage_points=Decimal(str(validator_config.get("rate_change_limit_percentage_points", 1.00))),
        kospi_return_limit=Decimal(str(validator_config.get("kospi_return_limit", 0.15))),
        vkospi_change_limit=Decimal(str(validator_config.get("vkospi_change_limit", 0.50))),
        bond_index_return_limit=Decimal(str(validator_config.get("bond_index_return_limit", 0.05))),
        anomalies_block_final=bool(validator_config.get("anomalies_block_final", False)),
    )
    if args.raw_api_endpoint:
        collectors = {
            "remote_raw": RemoteRawCollector(
                args.raw_api_endpoint,
                bearer_token=os.environ.get("KOSPI_FGI_RAW_API_TOKEN") or None,
            )
        }
    else:
        collectors = {
            "krx_index": KRXIndexCollector(client),
            "krx_stock": KRXStockCollector(client, request_interval=0 if client.uses_open_api else 0.15),
            "krx_derivatives": KRXDerivativesCollector(client, dataset=krx["derivatives_dataset"], query_parameters=krx["derivatives_query"]),
            "krx_vkopsi": KRXVKOSPICollector(client, dataset=krx["vkospi_dataset"], query_parameters=krx["vkospi_query"]),
            "bond_index": BondIndexCollector(client, dataset=krx["bond_index_dataset"], query_parameters=krx["bond_index_query"], series_id=krx["bond_index_series_id"]),
            "ecos_rate": ECOSRateCollector(),
        }
        # 증권사 보조 자료원은 KRX가 아직 공개하지 않은 당일 값만 메운다. KRX
        # 수집기보다 뒤에 두어, 같은 필드에 KRX 확정값이 이미 있으면 그것이 남는다.
        toss = TossOpenAPIClient(
            os.environ.get("TOSS_CLIENT_ID", ""),
            os.environ.get("TOSS_CLIENT_SECRET", ""),
        )
        if toss.is_configured:
            # 모집단과 52주 기준선은 이미 받아 둔 KRX 일별 응답에서 만든다.
            # 증권사에는 오늘 값만 묻는다.
            collectors["toss_brokerage"] = TossBrokerageCollector(
                toss,
                intraday=args.intraday,
                universe=KOSPIUniverseCache(args.data_dir / "krx-open-api-cache"),
            )
    app_db = discover_app_database(args.app_db)
    chart_refresher = ChartRefresher(writer, app_database_path=app_db)
    pipeline = DailyFGIPipeline(
        collectors=collectors,
        calendar=calendar,
        writer=writer,
        validator=validator,
        chart_refresher=chart_refresher,
        progress_callback=progress.report,
    )
    try:
        target_date = args.date or (
            now.astimezone(SEOUL).date() if args.intraday
            else select_target_date(now, calendar, krx_open_api=client.uses_open_api)
        )
        progress.set_target(target_date)
        progress.report(0.02, "거래일 확인", target_date.isoformat())
        if (args.date is not None or args.intraday) and not args.force and not args.bootstrap and app_database_has_final(app_db, target_date):
            progress.report(1.0, "기존 확정값 사용", target_date.isoformat())
            print(json.dumps({
                "date": target_date.isoformat(),
                "status": "already_final",
                "attempt": 0,
                "result": None,
                "failures": [],
                "validation_issues": [],
            }, ensure_ascii=False, indent=2))
            return 0
        if args.bootstrap:
            return run_bootstrap(
                pipeline,
                writer,
                calendar,
                target_date,
                now,
                force=args.force,
                progress=progress,
            )
        # `--intraday`는 대상일이 오늘로 정해져 있고 확정을 만들지 않으므로
        # 누락 따라잡기 경로로 보내면 안 된다. 그 경로는 intraday 플래그를
        # 전달하지 않아, 지금까지 장중 계산은 18:05 게이트에서 끝나 버렸다.
        if args.date is None and not args.intraday:
            return run_catch_up(
                pipeline,
                writer,
                calendar,
                target_date,
                now,
                progress=progress,
                provisional_today=today_provisional_request(now, calendar, pipeline),
            )
        outcome = pipeline.run(target_date, now=now, force=args.force, intraday=args.intraday)
    except RuntimeError as error:
        blocked_date = args.date or select_target_date(now, calendar, krx_open_api=client.uses_open_api)
        progress.report(1.0, "계산 중단", str(error))
        print(json.dumps({"date": blocked_date.isoformat(), "status": "blocked", "message": str(error)}, ensure_ascii=False))
        return 2
    print(json.dumps({
        "date": outcome.target_date.isoformat(),
        "status": outcome.status,
        "attempt": outcome.attempt,
        "result": outcome.result.as_dict() if outcome.result else None,
        "failures": list(outcome.failures),
        "validation_issues": list(outcome.validation_issues),
        "anomalies": anomaly_messages(outcome.validation_issues),
    }, ensure_ascii=False, indent=2))
    return 0 if outcome.status in CATCH_UP_SUCCESS_STATUSES | {"skipped"} else 2


def anomaly_messages(issues: Sequence[Mapping[str, Any]]) -> list[str]:
    """Human-readable advisory notes attached to an otherwise successful run."""

    return [
        f"{issue.get('field') or '전체'}: {issue.get('message', '')}".strip()
        for issue in issues
        if issue.get("status") in ADVISORY_STATUSES
    ]


#: 정규장 마감 15:30 뒤 증권사 일봉에 그날 종가가 실릴 때까지의 여유.
#: 이 시각 전이면 현재가로 장중 잠정치를, 뒤면 종가로 장 종료 후 잠정치를 만든다.
CLOSE_QUOTE_AVAILABLE_AT = clock_time(15, 40)


def today_provisional_request(
    now: datetime, calendar: TradingCalendar, pipeline: DailyFGIPipeline
) -> tuple[date, bool] | None:
    """오늘 잠정치를 뽑아야 하면 (대상일, 장중 여부), 아니면 None.

    확정 경로는 KRX가 공개한 날까지만 다룬다 -- Open API를 쓰면 그 날은 늘 어제다.
    그래서 오늘 값은 보조 자료원을 가진 이 경로에서만 나올 수 있다. 보조 자료원이
    없으면 채울 것이 없으므로 아무것도 하지 않는다.
    """

    if "toss_brokerage" not in pipeline.collectors:
        return None
    now_kst = now.astimezone(SEOUL)
    today = now_kst.date()
    if not calendar.is_krx_trading_day(today, allow_unconfirmed_weekday=True):
        return None
    return today, now_kst.time() < CLOSE_QUOTE_AVAILABLE_AT


def run_today_provisional(
    pipeline: DailyFGIPipeline,
    writer: ResultWriter,
    request: tuple[date, bool],
    now: datetime,
    *,
    progress: ProgressReporter,
) -> dict[str, Any]:
    """오늘의 장중 또는 장 종료 후 잠정치 한 번.

    확정 경로가 이미 끝난 뒤에 도는 보조 단계다. 여기서 무엇이 실패하든 앞서
    계산한 확정치를 뒤집지 않으므로, 실패는 결과에 실려 나갈 뿐 예외로 올리지
    않는다.
    """

    day, intraday = request
    label = "장중 잠정치" if intraday else "장 종료 후 잠정치"
    if day in writer.final_result_dates():
        return {"date": day.isoformat(), "stage": label, "status": "already_final"}
    progress.report(0.97, label, day.isoformat())
    try:
        outcome = pipeline.run(day, now=now, force=True, intraday=intraday)
    except (RuntimeError, CollectorError) as error:
        return {"date": day.isoformat(), "stage": label, "status": "blocked", "message": str(error)}
    return {
        "date": day.isoformat(),
        "stage": label,
        "status": outcome.status,
        "result": outcome.result.as_dict() if outcome.result else None,
        "failures": list(outcome.failures),
    }


def select_target_date(now: datetime, calendar: TradingCalendar, *, krx_open_api: bool = False) -> date:
    now_kst = now.astimezone(SEOUL)
    today = now_kst.date()
    # Resolve the latest completed calendar day independently of the local raw
    # cache. One failed recent collection must never send the target back to an
    # observation cached months or years ago.
    if krx_open_api:
        candidate = today - timedelta(days=1)
        while not calendar.is_krx_trading_day(candidate, allow_unconfirmed_weekday=True):
            candidate -= timedelta(days=1)
        return candidate
    candidate = today if now_kst >= calendar.finalization_cutoff(today) else today - timedelta(days=1)
    while not calendar.is_krx_trading_day(candidate, allow_unconfirmed_weekday=True):
        candidate -= timedelta(days=1)
    return candidate


def run_catch_up(
    pipeline: DailyFGIPipeline,
    writer: ResultWriter,
    calendar: TradingCalendar,
    target_date: date,
    now: datetime,
    *,
    progress: ProgressReporter | None = None,
    provisional_today: tuple[date, bool] | None = None,
) -> int:
    """Calculate every missing KRX trading day through the latest target."""

    progress = progress or ProgressReporter(None)

    def finish(payload: dict[str, Any], code: int) -> int:
        """확정 경로 결과를 내보내되, 오늘 잠정치를 한 칸 더 실어 준다.

        순서가 중요하다. 잠정치는 결측 구성요소를 전 거래일 점수로 잇기 때문에
        직전 확정일이 먼저 계산돼 있어야 한다. 확정 경로가 대상으로 삼는 날은
        KRX가 공개한 날까지이고 -- Open API를 쓰면 언제나 어제다 -- 오늘 값은
        보조 자료원을 쓰는 이 단계에서만 나온다.
        """

        if provisional_today is not None:
            payload["provisional"] = run_today_provisional(
                pipeline, writer, provisional_today, now, progress=progress
            )
            progress.report(1.0, "계산 완료", payload["provisional"]["date"])
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return code

    final_dates = writer.final_result_dates()
    last_final = max(final_dates) if final_dates else None
    progress.report(
        0.02,
        "누락 거래일 확인",
        f"마지막 계산일 {last_final.isoformat()}" if last_final else "기존 계산 결과 없음",
    )

    if last_final is not None and last_final >= target_date:
        progress.report(1.0, "최신 계산 완료", target_date.isoformat())
        return finish({
            "date": target_date.isoformat(),
            "status": "already_final",
            "attempt": 0,
            "calculated_dates": [],
            "calculated_count": 0,
            "failures": [],
            "validation_issues": [],
        }, 0)

    blocker: CollectorError | None = None
    if last_final is None:
        candidates = [target_date]
    else:
        candidates, blocker = discover_catch_up_dates(
            pipeline,
            calendar,
            last_final,
            target_date,
            progress_callback=lambda completed, total, day: progress.report(
                0.02 + (completed / max(1, total)) * 0.16,
                "누락 거래일 확인",
                f"{completed:,}/{total:,} · {day.isoformat()}",
            ),
        )
        # A source that goes down at the frontier must not discard the earlier
        # days we can already calculate from raw we hold.
        if not candidates and blocker is not None:
            progress.report(1.0, "누락 계산 중단", str(blocker))
            print(json.dumps({
                "date": target_date.isoformat(),
                "status": "catchup_blocked",
                "attempt": 0,
                "calculated_dates": [],
                "calculated_count": 0,
                "failures": [blocker.as_dict()],
                "validation_issues": [],
            }, ensure_ascii=False, indent=2))
            return 2

    missing = [day for day in candidates if day not in final_dates]
    if not missing:
        progress.report(1.0, "최신 계산 완료", target_date.isoformat())
        return finish({
            "date": target_date.isoformat(),
            "status": "already_final",
            "attempt": 0,
            "calculated_dates": [],
            "calculated_count": 0,
            "failures": [],
            "validation_issues": [],
        }, 0)

    calculated: list[date] = []
    anomalies: list[str] = []
    last_outcome = None
    total = len(missing)
    for index, day in enumerate(missing):
        pipeline.progress_callback = lambda fraction, phase, detail, index=index, day=day: progress.report(
            0.18 + ((index + fraction) / max(1, total)) * 0.82,
            "누락 거래일 계산",
            f"{index + 1:,}/{total:,} · {day.isoformat()} · {detail or phase}",
        )
        # A previous transient failure must not permanently block this date.
        last_outcome = pipeline.run(day, now=now, force=True)
        # 12항의 잠정치와 전일 지수 유지도 그날의 정상적인 산출 결과다.
        # `provisional_close`는 계산기가 실제로 내보내는 이름이다. 예전 이름을
        # 그대로 두는 바람에, 보조 자료원으로 채운 날이 나오면 그날부터 따라잡기
        # 전체가 중단됐다.
        if last_outcome.status not in CATCH_UP_SUCCESS_STATUSES:
            progress.report(1.0, "누락 계산 중단", f"{day.isoformat()} · {index + 1:,}/{total:,}")
            print(json.dumps({
                "date": day.isoformat(),
                "status": "catchup_blocked",
                "attempt": last_outcome.attempt,
                "calculated_dates": [value.isoformat() for value in calculated],
                "calculated_count": len(calculated),
                "remaining_count": total - len(calculated),
                "failures": list(last_outcome.failures),
                "validation_issues": list(last_outcome.validation_issues),
            }, ensure_ascii=False, indent=2))
            return 2
        calculated.append(day)
        anomalies.extend(
            f"{day.isoformat()} · {note}"
            for note in anomaly_messages(last_outcome.validation_issues)
        )

    reached = max(calculated) if calculated else target_date
    progress.report(1.0, "누락 계산 완료", f"{len(calculated):,}거래일 · {reached.isoformat()}")
    return finish({
        "date": reached.isoformat(),
        "status": "catchup_partial" if blocker is not None else "final",
        "attempt": last_outcome.attempt if last_outcome else 0,
        "calculated_dates": [value.isoformat() for value in calculated],
        "calculated_count": len(calculated),
        "result": last_outcome.result.as_dict() if last_outcome and last_outcome.result else None,
        "failures": [blocker.as_dict()] if blocker is not None else [],
        "validation_issues": [],
        "anomalies": anomalies,
    }, 2 if blocker is not None else 0)


def discover_catch_up_dates(
    pipeline: DailyFGIPipeline,
    calendar: TradingCalendar,
    start_exclusive: date,
    target_date: date,
    progress_callback: Callable[[int, int, date], None] | None = None,
) -> tuple[list[date], CollectorError | None]:
    """Confirm forward KRX trading dates without trusting a stale last date.

    Returns the days confirmed so far plus the error that stopped confirmation,
    if any. Reporting them together lets the caller calculate the confirmed days
    instead of throwing away a whole backlog because the newest day is missing.
    """

    potential: list[date] = []
    candidate = start_exclusive + timedelta(days=1)
    while candidate <= target_date:
        if candidate.weekday() < 5 and candidate not in calendar.holidays:
            potential.append(candidate)
        candidate += timedelta(days=1)

    index_collector = pipeline.collectors.get("krx_index")
    confirmed: list[date] = []
    for index, day in enumerate(potential):
        if day in calendar.trading_dates or index_collector is None:
            confirmed.append(day)
        else:
            try:
                batch = index_collector.collect(day)
            except CollectorError as error:
                if error.code != "stale_source":
                    # The source itself is unusable (auth, network, schema).
                    # Stop confirming, but hand back what is already confirmed.
                    return confirmed, error
                if day == target_date:
                    return confirmed, CollectorError(
                        error.code,
                        f"최신 완료 거래일 {target_date.isoformat()} 원자료가 아직 공개되지 않았습니다.",
                        source=error.source,
                        retryable=error.retryable,
                        details=error.details,
                    )
                calendar.holidays.add(day)
            else:
                kospi = next(
                    (
                        record
                        for record in batch.records
                        if record.field == "kospi_close"
                        and record.status == "final"
                        and record.value is not None
                    ),
                    None,
                )
                if kospi is None:
                    return confirmed, CollectorError(
                        "collector_schema_changed",
                        "KOSPI 거래일 확인 응답에 확정 종가가 없습니다.",
                        source="KRX",
                    )
                calendar.confirm_from_kospi(day, kospi.status)
                confirmed.append(day)
        if progress_callback is not None:
            progress_callback(index + 1, len(potential), day)
    return confirmed, None


def run_bootstrap(
    pipeline: DailyFGIPipeline,
    writer: ResultWriter,
    calendar: TradingCalendar,
    target_date: date,
    now: datetime,
    *,
    force: bool,
    progress: ProgressReporter | None = None,
) -> int:
    progress = progress or ProgressReporter(None)
    required_days = pipeline.calculator.required_warmup
    progress.report(0.02, "초기 구축 범위 확인", f"필요 거래일 {required_days:,}일")
    try:
        candidates = discover_bootstrap_dates(
            pipeline,
            calendar,
            target_date,
            required_days,
            progress_callback=lambda completed, total, day: progress.report(
                0.02 + (completed / max(1, total)) * 0.18,
                "초기 구축 범위 확인",
                f"거래일 {completed:,}/{total:,} · {day.isoformat()}",
            ),
        )
    except CollectorError as error:
        failure = error.as_dict()
        print(json.dumps({
            "date": target_date.isoformat(),
            "status": "bootstrap_blocked",
            "attempt": 0,
            "completed_trading_days": 0,
            "required_trading_days": required_days,
            "failures": [failure],
            "validation_issues": [],
        }, ensure_ascii=False, indent=2))
        progress.report(1.0, "초기 구축 중단", str(error))
        return 2

    def complete_dates() -> set[date]:
        by_day: dict[date, set[str]] = {}
        for record in writer.load_raw_records():
            if record.status == "final" and record.value is not None and record.field in REQUIRED_FIELDS:
                by_day.setdefault(record.date, set()).add(record.field)
        return {day for day, fields in by_day.items() if REQUIRED_FIELDS.issubset(fields)}

    completed = complete_dates()
    last_outcome = None
    candidate_count = max(1, len(candidates))
    for index, day in enumerate(candidates):
        if day in completed:
            progress.report(
                0.20 + ((index + 1) / candidate_count) * 0.72,
                "최근 5년 원자료 구축",
                f"{index + 1:,}/{candidate_count:,} 거래일 · 기존 자료 확인",
            )
            continue
        # 초기 구축은 수천 건의 공식 API 요청을 여러 번에 나눠 이어갈 수 있어야 한다.
        # 일일 자동 실행의 3회 제한은 유지하되, 사용자가 다시 누른 초기 구축은 제한하지 않는다.
        previous_day = calendar.previous_trading_day(day)
        pipeline.progress_callback = lambda fraction, phase, detail, index=index, day=day: progress.report(
            0.20 + ((index + fraction) / candidate_count) * 0.72,
            "최근 5년 원자료 구축",
            f"{index + 1:,}/{candidate_count:,} · {day.isoformat()} · {detail or phase}",
        )
        last_outcome = pipeline.run(
            day,
            now=now,
            force=True,
            collect_only=True,
            require_previous=previous_day is not None and previous_day in completed,
        )
        # Recomputing this from the raw store after every single day reparsed a
        # file that grows all bootstrap long, making the pass quadratic. The
        # outcome already says whether the day landed complete.
        if last_outcome.status == "raw_final":
            completed.add(day)
        if last_outcome.failures:
            progress.report(
                1.0,
                "초기 구축 중단",
                f"{day.isoformat()} · {index + 1:,}/{candidate_count:,} 거래일",
            )
            print(json.dumps({
                "date": day.isoformat(),
                "status": "bootstrap_blocked",
                "attempt": last_outcome.attempt,
                "completed_trading_days": len(completed.intersection(candidates)),
                "required_trading_days": required_days,
                "failures": list(last_outcome.failures),
                "validation_issues": list(last_outcome.validation_issues),
            }, ensure_ascii=False, indent=2))
            return 2
    pipeline.progress_callback = lambda fraction, phase, detail: progress.report(
        0.92 + fraction * 0.08,
        phase,
        detail,
    )
    outcome = pipeline.run(target_date, now=now, force=True)
    progress.report(1.0, "계산 완료" if outcome.status in {"final", "already_final"} else "계산 중단", target_date.isoformat())
    print(json.dumps({
        "date": target_date.isoformat(),
        "status": outcome.status,
        "attempt": outcome.attempt,
        "completed_trading_days": len(completed.intersection(candidates)),
        "required_trading_days": required_days,
        "result": outcome.result.as_dict() if outcome.result else None,
        "failures": list(outcome.failures),
        "validation_issues": list(outcome.validation_issues),
        "anomalies": anomaly_messages(outcome.validation_issues),
    }, ensure_ascii=False, indent=2))
    return 0 if outcome.status in {"final", "already_final"} else 2


def discover_bootstrap_dates(
    pipeline: DailyFGIPipeline,
    calendar: TradingCalendar,
    target_date: date,
    required_days: int,
    progress_callback: Callable[[int, int, date], None] | None = None,
) -> list[date]:
    """Resolve exact historical KRX trading days before the long bootstrap.

    A plain weekday range includes exchange holidays and makes the collection
    stop part-way through. Confirm unknown weekdays with the official KOSPI
    endpoint; its response is disk-cached by KRXDataClient for the collection
    pass that follows.
    """

    if required_days < 1:
        return []
    index_collector = pipeline.collectors.get("krx_index")
    candidates: list[date] = []
    candidate = target_date
    while len(candidates) < required_days:
        if candidate.weekday() >= 5 or candidate in calendar.holidays:
            candidate = candidate.fromordinal(candidate.toordinal() - 1)
            continue
        if candidate in calendar.trading_dates:
            candidates.append(candidate)
        elif index_collector is None:
            candidates.append(candidate)
        else:
            try:
                batch = index_collector.collect(candidate)
            except CollectorError as error:
                if error.code != "stale_source":
                    raise
                if candidate == target_date:
                    raise CollectorError(
                        error.code,
                        f"최신 완료 거래일 {target_date.isoformat()} 원자료가 아직 공개되지 않았습니다.",
                        source=error.source,
                        retryable=error.retryable,
                        details=error.details,
                    ) from error
                calendar.holidays.add(candidate)
            else:
                kospi = next(
                    (
                        record
                        for record in batch.records
                        if record.field == "kospi_close"
                        and record.status == "final"
                        and record.value is not None
                    ),
                    None,
                )
                if kospi is None:
                    raise CollectorError(
                        "collector_schema_changed",
                        "KOSPI 거래일 확인 응답에 확정 종가가 없습니다.",
                        source="KRX",
                    )
                calendar.confirm_from_kospi(candidate, kospi.status)
                candidates.append(candidate)
        if progress_callback is not None and candidates:
            progress_callback(len(candidates), required_days, candidate)
        candidate = candidate.fromordinal(candidate.toordinal() - 1)
    candidates.reverse()
    return candidates


if __name__ == "__main__":
    raise SystemExit(main())
