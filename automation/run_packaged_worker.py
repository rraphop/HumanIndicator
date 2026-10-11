#!/usr/bin/env python3
"""Runs packaged KOSPI FGI jobs outside the app sandbox.

The sandboxed app communicates through one-shot request/response JSON files in
its own Application Support directory. Request files are removed before the
collector process starts so an optional bearer token is not left on disk.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Any
from zoneinfo import ZoneInfo


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--automation-root", type=Path, required=True)
    parser.add_argument("--data-dir", type=Path, required=True)
    parser.add_argument("--app-db", type=Path, required=True)
    return parser.parse_args()


def write_json(path: Path, payload: dict[str, Any]) -> None:
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def refresh_worker_marker(data_dir: Path) -> None:
    """Acknowledge that launchd successfully woke the installed worker."""
    marker = data_dir / "worker-installed"
    marker.touch()
    os.chmod(marker, 0o600)


def execute_request(args: argparse.Namespace, request: dict[str, Any]) -> dict[str, Any]:
    command = [
        "/usr/bin/python3",
        "-B",
        str(args.automation_root / "scripts/run_kospi_fgi.py"),
        "--data-dir", str(args.data_dir),
        "--config", str(args.automation_root / "config/kospi_fgi_v2_1.json"),
        "--app-db", str(args.app_db),
    ]
    if request.get("force"):
        command.append("--force")
    if request.get("bootstrap"):
        command.append("--bootstrap")
    if request.get("enable_playwright"):
        command.append("--enable-playwright")
    endpoint = str(request.get("raw_api_endpoint") or "").strip()
    if endpoint:
        command.extend(["--raw-api-endpoint", endpoint])

    environment = os.environ.copy()
    environment["PYTHONDONTWRITEBYTECODE"] = "1"
    token = str(request.get("raw_api_token") or "")
    if token:
        environment["KOSPI_FGI_RAW_API_TOKEN"] = token
    krx_open_api_auth_key = str(request.get("krx_open_api_auth_key") or "").strip()
    if krx_open_api_auth_key:
        environment["KRX_OPEN_API_AUTH_KEY"] = krx_open_api_auth_key
    completed = subprocess.run(
        command,
        cwd=args.automation_root,
        env=environment,
        text=True,
        capture_output=True,
        check=False,
    )
    try:
        payload = json.loads(completed.stdout)
        if not isinstance(payload, dict):
            raise ValueError("collector output is not an object")
    except (json.JSONDecodeError, ValueError) as error:
        payload = {
            "date": "-",
            "status": "worker_failed",
            "message": completed.stderr.strip() or completed.stdout.strip() or str(error),
        }
    payload["worker_exit_code"] = completed.returncode
    return payload


def scheduled_request(data_dir: Path) -> dict[str, Any] | None:
    settings = data_dir / "automation-settings.json"
    try:
        payload = json.loads(settings.read_text(encoding="utf-8"))
        if payload.get("automatic_enabled") is not True:
            return None
        request: dict[str, Any] = {
            "enable_playwright": payload.get("enable_playwright") is True,
        }
        if payload.get("use_raw_api") is True:
            endpoint = str(payload.get("raw_api_endpoint") or "").strip()
            if endpoint:
                request["raw_api_endpoint"] = endpoint
        return request
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return None


def within_scheduled_window() -> bool:
    now = datetime.now(ZoneInfo("Asia/Seoul"))
    if now.weekday() >= 5:
        return False
    return (now.hour == 18 and 10 <= now.minute < 15) or \
        (now.hour == 18 and 30 <= now.minute < 35) or \
        (now.hour == 19 and 0 <= now.minute < 5)


def main() -> int:
    args = arguments()
    args.data_dir.mkdir(parents=True, exist_ok=True)
    request_dir = args.data_dir / "requests"
    response_dir = args.data_dir / "responses"
    request_dir.mkdir(exist_ok=True)
    response_dir.mkdir(exist_ok=True)
    lock_path = args.data_dir / ".worker-lock"
    lock = lock_path.open("w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        return 0

    refresh_worker_marker(args.data_dir)
    processed = False
    try:
        while True:
            requests = sorted(request_dir.glob("*.json"))
            if not requests:
                break
            for request_path in requests:
                try:
                    request = json.loads(request_path.read_text(encoding="utf-8"))
                    request_id = str(request.get("id") or request_path.stem)
                except (json.JSONDecodeError, OSError) as error:
                    request = {}
                    request_id = request_path.stem
                    result = {"date": "-", "status": "worker_failed", "message": str(error)}
                else:
                    # Delete the one-shot file, including any bearer token, before network work begins.
                    request_path.unlink(missing_ok=True)
                    result = execute_request(args, request)
                request_path.unlink(missing_ok=True)
                write_json(response_dir / f"{request_id}.json", result)
                processed = True

        automatic_request = scheduled_request(args.data_dir)
        if not processed and automatic_request is not None and within_scheduled_window():
            result = execute_request(args, automatic_request)
            write_json(args.data_dir / "last-scheduled-result.json", result)
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
