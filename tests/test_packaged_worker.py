from __future__ import annotations

import json
import plistlib
import re
import subprocess
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch

from automation import run_packaged_worker


class PackagedWorkerTests(unittest.TestCase):
    def test_xcode_and_packaging_versions_stay_in_sync(self) -> None:
        root = Path(__file__).resolve().parents[1]
        with (root / "Packaging/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        project = (root / "HumanIndicator.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        release_notes = (root / "HumanIndicator/Views/ReleaseNotes.swift").read_text(encoding="utf-8")

        marketing_versions = set(re.findall(r"MARKETING_VERSION = ([^;]+);", project))
        build_versions = set(re.findall(r"CURRENT_PROJECT_VERSION = ([^;]+);", project))
        first_release_version = re.search(r'version: "([^"]+)"', release_notes)

        self.assertEqual(marketing_versions, {info["CFBundleShortVersionString"]})
        self.assertEqual(build_versions, {info["CFBundleVersion"]})
        self.assertIsNotNone(first_release_version)
        self.assertEqual(first_release_version.group(1), info["CFBundleShortVersionString"])

    def test_manual_request_is_removed_and_response_is_written(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            data_dir = root / "data"
            request_dir = data_dir / "requests"
            request_dir.mkdir(parents=True)
            request = {
                "id": "request-1",
                "force": True,
                "raw_api_token": "one-shot-secret",
                "krx_open_api_auth_key": "krx-one-shot-secret",
            }
            request_path = request_dir / "request-1.json"
            request_path.write_text(json.dumps(request), encoding="utf-8")
            received = []

            def fake_execute(_args: Namespace, payload: dict[str, object]) -> dict[str, object]:
                received.append(payload)
                self.assertFalse(request_path.exists())
                return {"date": "2026-08-04", "status": "final", "attempt": 1}

            namespace = Namespace(automation_root=root, data_dir=data_dir, app_db=root / "app.sqlite3")
            with patch.object(run_packaged_worker, "arguments", return_value=namespace), \
                 patch.object(run_packaged_worker, "execute_request", side_effect=fake_execute):
                self.assertEqual(run_packaged_worker.main(), 0)

            marker = data_dir / "worker-installed"
            self.assertTrue(marker.exists())
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
            self.assertEqual(received, [request])
            response = json.loads((data_dir / "responses/request-1.json").read_text(encoding="utf-8"))
            self.assertEqual(response["status"], "final")
            self.assertNotIn("one-shot-secret", json.dumps(response))
            self.assertNotIn("krx-one-shot-secret", json.dumps(response))

    def test_krx_open_api_key_is_only_passed_in_child_environment(self) -> None:
        namespace = Namespace(
            automation_root=Path("/tmp/automation"),
            data_dir=Path("/tmp/data"),
            app_db=Path("/tmp/app.sqlite3"),
        )
        completed = subprocess.CompletedProcess(args=[], returncode=0, stdout='{"status":"final"}', stderr="")
        with patch.object(run_packaged_worker.subprocess, "run", return_value=completed) as run:
            result = run_packaged_worker.execute_request(
                namespace,
                {"krx_open_api_auth_key": "krx-one-shot-secret"},
            )

        command = run.call_args.args[0]
        environment = run.call_args.kwargs["env"]
        self.assertEqual(command[:2], ["/usr/bin/python3", "-B"])
        self.assertEqual(environment["PYTHONDONTWRITEBYTECODE"], "1")
        self.assertNotIn("krx-one-shot-secret", command)
        self.assertEqual(environment["KRX_OPEN_API_AUTH_KEY"], "krx-one-shot-secret")
        self.assertNotIn("krx-one-shot-secret", json.dumps(result))


if __name__ == "__main__":
    unittest.main()
