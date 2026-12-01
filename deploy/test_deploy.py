import fcntl
import hashlib
import http.server
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import tarfile
import threading
import tempfile
import unittest
from unittest import mock
from urllib.parse import urlsplit


ROOT = pathlib.Path(__file__).resolve().parent
DEPLOY_SCRIPT = ROOT / "geo-api-deploy.sh"
HEALTH_PATH = ROOT / "health-check.py"
ROLLBACK_SCRIPT = ROOT / "rollback-release.sh"
FIRST = "a" * 40
SECOND = "b" * 40

health_spec = importlib.util.spec_from_file_location("geo_api_health_check", HEALTH_PATH)
health_module = importlib.util.module_from_spec(health_spec)
health_spec.loader.exec_module(health_module)


class HealthServer(http.server.BaseHTTPRequestHandler):
    seen_requests = []

    def do_GET(self):
        parsed = urlsplit(self.path)
        self.__class__.seen_requests.append((parsed.path, self.headers.get("X-API-Key")))
        responses = {
            "/geo/health": {"status": "ok"},
            "/geo/version": {"gitCommit": "d" * 40},
            "/geo/v1/version": {"datasetVersion": "catalog-v1", "schemaVersion": "2"},
            "/geo/v1/countries/search": [{"code": "BR", "name": "Brazil"}],
        }
        response = json.dumps(responses[parsed.path]).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def log_message(self, _format, *_args):
        pass


class HealthCheckTests(unittest.TestCase):
    def setUp(self):
        HealthServer.seen_requests = []
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), HealthServer)
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.thread.start()
        self.base_patch = mock.patch.object(
            health_module, "BASE", f"http://127.0.0.1:{self.server.server_port}/geo"
        )
        self.base_patch.start()
        self.key_patch = mock.patch.object(
            health_module, "internal_api_key", return_value="internal-test-key"
        )
        self.key_patch.start()

    def tearDown(self):
        self.key_patch.stop()
        self.base_patch.stop()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def test_checks_dataset_expected_commit_and_authenticated_search(self):
        health_module.validate("d" * 40)
        self.assertIn(("/geo/health", None), HealthServer.seen_requests)
        self.assertIn(("/geo/v1/countries/search", "internal-test-key"), HealthServer.seen_requests)

    def test_rejects_unexpected_deployed_commit(self):
        with self.assertRaisesRegex(RuntimeError, "Git commit"):
            health_module.validate("c" * 40)

class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.app = self.root / "app"
        self.incoming = self.root / "incoming"
        self.bin = self.root / "mock-bin"
        for directory in (self.app / "releases", self.app / "state", self.incoming, self.bin):
            directory.mkdir(parents=True)
        self.state = self.root / "restart-count"
        self.stop_state = self.root / "stop-count"
        self.service_log = self.root / "service-log"
        self.systemctl = self.bin / "systemctl"
        self.systemctl.write_text(
            """#!/usr/bin/env python3
import os, pathlib, sys
action = sys.argv[1] if len(sys.argv) > 1 else ""
current = pathlib.Path(os.environ["GEO_API_ROOT"]) / "current"
target = os.readlink(current) if current.is_symlink() else "absent"
if action in {"stop", "restart"}:
    with pathlib.Path(os.environ["SERVICE_LOG"]).open("a") as log:
        log.write(f"{action}:{target}\\n")
if action == "restart":
    state = pathlib.Path(os.environ["RESTART_COUNT"])
    count = int(state.read_text()) if state.exists() else 0
    count += 1
    state.write_text(str(count))
    if count in {int(value) for value in os.environ.get("FAIL_RESTART_NUMBERS", "").split(",") if value}:
        raise SystemExit(1)
    if count == int(os.environ.get("FAIL_RESTART_NUMBER", "-1")):
        raise SystemExit(1)
elif action == "stop":
    state = pathlib.Path(os.environ["STOP_COUNT"])
    count = int(state.read_text()) if state.exists() else 0
    count += 1
    state.write_text(str(count))
    if count in {int(value) for value in os.environ.get("FAIL_STOP_NUMBERS", "").split(",") if value}:
        raise SystemExit(1)
    if count == int(os.environ.get("FAIL_STOP_NUMBER", "-1")):
        raise SystemExit(1)
elif action == "is-active":
    pass
else:
    raise SystemExit(2)
"""
        )
        self.systemctl.chmod(0o755)
        self.mv = self.bin / "mv"
        self.mv.write_text(
            """#!/usr/bin/env python3
import os, sys
if os.environ.get("FAIL_CURRENT_RENAME") == "true" and sys.argv[-1].endswith("/current"):
    raise SystemExit(1)
os.execv("/usr/bin/mv", ["mv", *sys.argv[1:]])
"""
        )
        self.mv.chmod(0o755)
        self.health = self.bin / "health-check"
        self.health.write_text(
            """#!/usr/bin/env python3
import os, sys
raise SystemExit(1 if sys.argv[1] == os.environ.get("FAIL_HEALTH_COMMIT") else 0)
"""
        )
        self.health.chmod(0o755)

    def tearDown(self):
        self.temp.cleanup()

    def upload(self, release_id, checksum_valid=True, names=("geo-api", "geo.db", "SHA256SUMS")):
        directory = self.root / f"payload-{release_id}"
        directory.mkdir(exist_ok=True)
        binary = b"compiled-linux-binary-" + release_id.encode()
        database = b"sqlite-catalog-" + release_id.encode()
        (directory / "geo-api").write_bytes(binary)
        (directory / "geo.db").write_bytes(database)
        binary_hash = hashlib.sha256(binary).hexdigest()
        if not checksum_valid:
            binary_hash = "0" * 64
        (directory / "SHA256SUMS").write_text(
            f"{binary_hash}  geo-api\n{hashlib.sha256(database).hexdigest()}  geo.db\n"
        )
        archive = self.incoming / f"{release_id}.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            for name in names:
                if name == "../escape":
                    member = tarfile.TarInfo(name)
                    member.size = 4
                    bundle.addfile(member, io.BytesIO(b"evil"))
                else:
                    bundle.add(directory / name, arcname=name)
        return archive

    def deploy(self, release_id, **extra_env):
        env = os.environ.copy()
        env.update(
            GEO_API_TESTING="true",
            GEO_API_ROOT=str(self.app),
            GEO_API_INCOMING=str(self.incoming),
            GEO_API_DEPLOY_LOCK=str(self.root / "deploy.lock"),
            GEO_API_SYSTEMCTL=str(self.systemctl),
            GEO_API_HEALTH_CHECK=str(self.health),
            RESTART_COUNT=str(self.state),
            STOP_COUNT=str(self.stop_state),
            SERVICE_LOG=str(self.service_log),
        )
        env.update(extra_env)
        return subprocess.run(
            ["bash", str(DEPLOY_SCRIPT), release_id],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def release_ids(self):
        return sorted(
            path.name
            for path in (self.app / "releases").iterdir()
            if path.is_dir() and len(path.name) == 40
        )

    def test_successful_first_deployment(self):
        self.upload(FIRST)
        result = self.deploy(FIRST)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertEqual(self.release_ids(), [FIRST])
        self.assertEqual((self.app / "releases" / FIRST).stat().st_mode & 0o777, 0o550)
        self.assertEqual((self.app / "releases" / FIRST / "geo-api").stat().st_mode & 0o777, 0o550)
        self.assertEqual((self.app / "releases" / FIRST / "geo.db").stat().st_mode & 0o777, 0o440)
        self.assertEqual(
            (self.app / "state" / "validated-releases").read_text().splitlines(),
            [FIRST],
        )
        self.assertEqual(
            sorted(path.name for path in (self.app / "releases" / FIRST).iterdir()),
            ["SHA256SUMS", "geo-api", "geo.db"],
        )
        self.assertFalse((self.incoming / f"{FIRST}.tar.gz").exists())

    def test_service_stops_before_new_release_is_switched(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND)
        self.assertEqual(result.returncode, 0, result.stderr)
        events = self.service_log.read_text().splitlines()
        self.assertIn(f"stop:releases/{FIRST}", events)
        self.assertIn(f"restart:releases/{SECOND}", events)
        self.assertLess(events.index(f"stop:releases/{FIRST}"), events.index(f"restart:releases/{SECOND}"))

    def test_stop_failure_does_not_switch_or_restart_service(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND, FAIL_STOP_NUMBER="2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("service was left untouched", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        events = self.service_log.read_text().splitlines()
        self.assertNotIn(f"restart:releases/{SECOND}", events)

    def test_activation_failure_keeps_current_target_unchanged(self):
        self.upload(FIRST)
        result = self.deploy(
            FIRST,
            FAIL_CURRENT_RENAME="true",
            PATH=f"{self.bin}:{os.environ['PATH']}",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("atomic release activation failed", result.stderr)
        self.assertFalse((self.app / "current").exists())
        self.assertEqual(self.release_ids(), [])

    def test_successful_subsequent_deployment_retains_previous(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{SECOND}")
        self.assertEqual(self.release_ids(), sorted((FIRST, SECOND)))
        self.assertEqual(
            (self.app / "state" / "validated-releases").read_text().splitlines(),
            [SECOND, FIRST],
        )

    def test_rejects_invalid_checksum_without_changing_active_release(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND, checksum_valid=False)
        result = self.deploy(SECOND)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checksum validation failed", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")

    def test_failed_first_deployment_reports_missing_rollback(self):
        self.upload(FIRST)
        result = self.deploy(FIRST, FAIL_RESTART_NUMBER="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no successfully validated rollback target exists", result.stderr)
        self.assertFalse((self.app / "current").exists())
        self.assertFalse((self.app / "releases" / FIRST).exists())

    def test_failed_subsequent_restart_restores_previous_release(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND, FAIL_RESTART_NUMBER="2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rollback successful", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertFalse((self.app / "releases" / SECOND).exists())

    def test_failed_health_check_rolls_back_to_previous_release(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND, FAIL_HEALTH_COMMIT=SECOND)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rollback successful", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertFalse((self.app / "releases" / SECOND).exists())
        events = self.service_log.read_text().splitlines()
        stop_index = events.index(f"stop:releases/{SECOND}")
        restored_restart_index = events.index(f"restart:releases/{FIRST}", stop_index + 1)
        self.assertLess(stop_index, restored_restart_index)

    def test_failed_rollback_stop_keeps_candidate_release_and_link(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND, FAIL_RESTART_NUMBER="2", FAIL_STOP_NUMBER="3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ROLLBACK FAILED: could not stop", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{SECOND}")
        self.assertTrue((self.app / "releases" / SECOND).is_dir())
        self.assertNotIn(
            SECOND,
            (self.app / "state" / "validated-releases").read_text().splitlines(),
        )
        recovered = self.run_rollback()
        self.assertEqual(recovered.returncode, 0, recovered.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertFalse((self.app / "releases" / SECOND).exists())

    def test_failed_release_is_not_selected_for_later_manual_rollback(self):
        third = "c" * 40
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        failed = self.deploy(SECOND, FAIL_HEALTH_COMMIT=SECOND)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse((self.app / "releases" / SECOND).exists())
        self.upload(third)
        self.assertEqual(self.deploy(third).returncode, 0)
        result = self.run_rollback()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")

    def test_redeploying_active_release_preserves_previous_success(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        self.assertEqual(self.deploy(SECOND).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.release_ids(), sorted((FIRST, SECOND)))
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{SECOND}")
        self.assertEqual(
            (self.app / "state" / "validated-releases").read_text().splitlines(),
            [SECOND, FIRST],
        )

    def test_failed_rollback_is_explicitly_reported(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        result = self.deploy(SECOND, FAIL_RESTART_NUMBERS="2,3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ROLLBACK FAILED", result.stderr)

    def test_rejects_invalid_release_identifier(self):
        result = self.deploy("../outside")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid release identifier", result.stderr)

    def test_retention_keeps_active_and_previous_release(self):
        ids = [f"{number:040x}" for number in range(1, 5)]
        for release_id in ids:
            self.upload(release_id)
            result = self.deploy(release_id)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.release_ids(), ids[-2:])
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{ids[-1]}")

    def test_repeated_deployment_of_same_commit_is_idempotent(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        previous_sums = (self.app / "releases" / FIRST / "SHA256SUMS").read_bytes()
        self.upload(FIRST)
        result = self.deploy(FIRST)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertEqual((self.app / "releases" / FIRST / "SHA256SUMS").read_bytes(), previous_sums)

    def test_explicit_rollback_uses_only_validated_retained_release(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        self.assertEqual(self.deploy(SECOND).returncode, 0)
        result = self.run_rollback()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{FIRST}")
        self.assertIn("Rollback successful", result.stdout)
        self.assertEqual(
            (self.app / "state" / "validated-releases").read_text().splitlines(),
            [FIRST, SECOND],
        )
        events = self.service_log.read_text().splitlines()
        stop_index = events.index(f"stop:releases/{SECOND}")
        restored_restart_index = events.index(f"restart:releases/{FIRST}", stop_index + 1)
        self.assertLess(stop_index, restored_restart_index)

    def test_failed_explicit_rollback_restores_the_original_release(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        self.assertEqual(self.deploy(SECOND).returncode, 0)
        result = self.run_rollback(FAIL_HEALTH_COMMIT=FIRST)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{SECOND}")
        self.assertIn("Restored and validated", result.stderr)

    def test_explicit_rollback_stop_failure_keeps_current_target(self):
        self.upload(FIRST)
        self.assertEqual(self.deploy(FIRST).returncode, 0)
        self.upload(SECOND)
        self.assertEqual(self.deploy(SECOND).returncode, 0)
        result = self.run_rollback(FAIL_STOP_NUMBER="3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not stop geo-api.service", result.stderr)
        self.assertEqual(os.readlink(self.app / "current"), f"releases/{SECOND}")

    def run_rollback(self, **extra_env):
        env = os.environ.copy()
        env.update(
            GEO_API_TESTING="true",
            GEO_API_ROOT=str(self.app),
            GEO_API_DEPLOY_LOCK=str(self.root / "deploy.lock"),
            GEO_API_SYSTEMCTL=str(self.systemctl),
            GEO_API_HEALTH_CHECK=str(self.health),
            RESTART_COUNT=str(self.state),
            STOP_COUNT=str(self.stop_state),
            SERVICE_LOG=str(self.service_log),
        )
        env.update(extra_env)
        return subprocess.run(
            ["bash", str(ROLLBACK_SCRIPT)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_activation_lock_rejects_concurrent_runs(self):
        lock_path = self.root / "deploy.lock"
        self.upload(FIRST)
        with lock_path.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.deploy(FIRST)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("operation is in progress", result.stderr)
        self.assertFalse((self.app / "current").exists())

    def test_rejects_unexpected_archive_members(self):
        self.upload(FIRST, names=("geo-api", "geo.db", "SHA256SUMS", "../escape"))
        result = self.deploy(FIRST)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "escape").exists())


if __name__ == "__main__":
    unittest.main()
