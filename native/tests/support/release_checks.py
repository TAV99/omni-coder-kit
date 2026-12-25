"""Fail-closed checks that do not start a daemon."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import release as r
sys.path.insert(0, str(r.AUDIT))
import audit


class Checks(unittest.TestCase):
    def test_evidence_uses_the_runner_of_its_own_pin(self):
        def show(runner):
            row = dict(cleanup=True, arch="arm64", sha256="a" * 64, findings=[],
                       audit_sha256=hashlib.sha256(b"runner of the pin").hexdigest())
            return lambda *args, **_: runner if args[-1].endswith("audit.py") else json.dumps(row).encode()

        with patch.object(r, "command", side_effect=show(b"runner of the pin")):
            for revision in (r.CURRENT, r.OLD):
                self.assertEqual(r.evidence(revision), "a" * 64)
        with patch.object(r, "command", side_effect=show(b"another runner")), self.assertRaises(ValueError):
            r.evidence(r.OLD)

    def test_audit_waits_for_a_worker_that_stays(self):
        class Core:
            children = []

            def pids(self):
                return {p.pid for p in self.children}

        def spawn(seconds):
            child = subprocess.Popen(["/bin/sleep", seconds])
            Core.children.append(child)
            threading.Thread(target=child.wait, daemon=True).start()
            return child.pid

        # The short CLI calls Core makes before the worker.
        spawn(".04")
        late = threading.Timer(.3, lambda: spawn("3"))
        late.start()
        try:
            found = audit.steady_worker(Core(), set())
            late.join()
            self.assertEqual(found, Core.children[-1].pid)
        finally:
            late.cancel()
            for child in Core.children:
                if child.poll() is None:
                    child.kill()

    def test_missing_evidence(self):
        with patch.object(r, "command", return_value=b"{}"), self.assertRaises(KeyError):
            r.evidence(r.CURRENT)

    def test_wrong_image(self):
        exe = Path(sys.executable).resolve()
        for digest, arch in [("0"*64, "arm64"), (r.sha(exe), "wrong")]:
            with self.assertRaises(ValueError):
                r.validate_image(exe, digest, arch)

    def test_wrong_protocol_or_identity(self):
        for protocol, pid in [(0, os.getpid()), (1, 0), (True, os.getpid())]:
            with self.assertRaises(ValueError):
                r.health_identity(dict(protocol=protocol, pid=pid), os.getpid(), Path(sys.executable))

    def test_service_home_collision(self):
        path = Path("/private/tmp/test-service")
        with patch.dict(os.environ, {"OMNI_NATIVE_HOME": str(path)}):
            for dest in [path, path / "new"]:
                with self.assertRaises(ValueError):
                    r.validate_destination(dest)

    def test_dirty_input(self):
        with patch.object(r, "command", return_value=b" M src/service.rs"), self.assertRaises(ValueError):
            r.clean_inputs()

    def test_report_fields(self):
        for extra in [dict(prompt="PRIVATE_FIXTURE_MARKER"), dict(core="/Users/user"), dict(leaked_children=1), dict(p15_tests=0)]:
            with self.assertRaises(ValueError):
                r.report({"core": "1.0.0", "protocol": 1, "schema": 3, "rustc": "1.0.0",
                          "cargo": "1.0.0", "node": "1.0.0", "typescript": "1.0.0",
                          "p15_tests": 12, "peak_rss_bytes": 1, "leaked_children": 0,
                          "remaining_sockets": 0, "timeouts": 0, "core_checks": "passed",
                          **extra}, False)


if __name__ == "__main__":
    unittest.main()
