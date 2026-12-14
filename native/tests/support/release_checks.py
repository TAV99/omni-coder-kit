"""Fail-closed checks that do not start a daemon."""
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import release as r


class Checks(unittest.TestCase):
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
