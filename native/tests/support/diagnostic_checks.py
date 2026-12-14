"""Privacy contract for terminal diagnostics. No installed daemon required."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import diagnostics as d

MARK = "PRIVATE_FIXTURE_MARKER"


class Diagnostics(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="support-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.out = self.root / "support.json"

    def invoke(self, *args, expected=0):
        env = dict(os.environ, OMNI_NATIVE_HOME=str(self.root / MARK), REVIEW_PRIVATE=MARK)
        result = subprocess.run(["/bin/bash", "scripts/support.sh", "--out", self.out, *args],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=10)
        self.assertEqual(result.returncode, expected)
        for stream in [result.stdout, result.stderr]:
            self.assertNotIn(MARK.encode(), stream)
            self.assertNotIn(b"/private/", stream)
        if expected == 2:
            return
        self.assertEqual(self.out.stat().st_mode & 0o777, 0o600)
        raw = self.out.read_text()
        for forbidden in (MARK, "/", "pid", "HOME", "prompt", "socket_path"):
            self.assertNotIn(forbidden, raw)
        return json.loads(raw)

    def test_offline_ignores_default_service_and_environment(self):
        data = self.invoke()
        self.assertEqual(data["service"], {"status": "not_requested"})
        self.assertEqual(data["release"]["status"], "verified_offline")
        self.assertFalse(data["distribution_ready"])
        self.assertEqual(data["soak"]["status"], "not_supplied")

    def test_output_is_exclusive_and_outside_service(self):
        self.out.write_text(MARK)
        self.invoke(expected=2)
        self.assertEqual(self.out.read_text(), MARK)
        self.out.unlink()
        self.out.symlink_to(self.root / MARK)
        self.invoke(expected=2)
        self.assertFalse((self.root / MARK).exists())
        self.out.unlink()
        self.invoke("--state", self.root, "--core", self.root / "exe", expected=2)
        self.assertFalse(self.out.exists())

    def test_bad_arguments_do_not_echo_values_or_create_output(self):
        for args in [("--state", MARK), ("--incident", MARK), ("--extra", MARK)]:
            self.invoke(*args, expected=2)
            self.assertFalse(self.out.exists())

    def test_untrusted_input_produces_only_a_fixed_code(self):
        src = self.root / MARK
        src.write_text(json.dumps({"secret": MARK, "findings": [MARK]}))
        result = self.invoke("--soak", src, expected=1)
        self.assertEqual(result["soak"], {"status": "invalid_evidence"})

    def test_health_is_projected_not_copied(self):
        reply = dict(protocol=1, pid=5, running=1, version="0.1.0",
                     methods=["v1.health", MARK], unknown=MARK)
        actual = d.project_health(reply, 5)
        self.assertEqual(actual, dict(status="ok", running=1, protocol=1))
        reply["restart_required"] = True
        self.assertEqual(d.project_health(reply, 5)["status"], "restart_required")
        self.assertEqual(d.project_health(reply, 9)["status"], "identity_mismatch")
        for field, value in [("running", True), ("running", 5), ("protocol", False),
                             ("restart_required", MARK), ("running", MARK)]:
            with self.assertRaises(ValueError):
                d.project_health(dict(reply, **{field: value}), 5)
        self.assertEqual(d.project_health(dict(reply, protocol=2), 5)["status"], "incompatible")

    def test_report_types_and_size(self):
        src = self.root / "probe"
        for raw in [b'{"ok":true,"ok":false}', b"0"*65537, b'{"value":NaN}', b'[]']:
            src.write_bytes(raw)
            with self.assertRaises(ValueError):
                d.read_object(src)
        with patch.object(d, "EVIDENCE", self.root):
            self.assertEqual(d.release_status(), {"status": "invalid_evidence"})

    def test_missing_unsafe_and_unreachable_states(self):
        state = self.root / "state"
        exe = Path("target/release/omni-core").resolve()
        args = ("--state", state, "--core", exe)
        self.assertEqual(self.invoke(*args, expected=1)["service"]["status"], "unavailable")
        self.out.unlink()
        state.mkdir()
        state.chmod(0o755)
        self.assertEqual(self.invoke(*args, expected=1)["service"]["status"], "unsafe_state")
        self.out.unlink()
        state.chmod(0o700)
        (state / "core.sock").write_text(MARK)
        self.assertEqual(self.invoke(*args, expected=1)["service"]["status"], "unsafe_state")
        self.assertEqual((state / "core.sock").read_text(), MARK)

    def test_incident_and_actions(self):
        data = self.invoke("--incident", "quota", expected=1)
        self.assertEqual(data["next_actions"], ["review_agent_attempts"])
        self.assertEqual(d.actions("storage", {}, dict(status="restart_required"),
                                   dict(status="not_supplied")),
                         ["drain_jobs", "check_space_and_permissions", "restart_manually"])

    def test_symlinks_and_special_files(self):
        link = self.root / "link"
        link.symlink_to(self.root)
        self.out = link / "new.json"
        self.invoke(expected=2)
        self.assertFalse(self.out.exists())
        self.out = self.root / "new.json"
        fifo = self.root / MARK
        os.mkfifo(fifo)
        data = self.invoke("--soak", fifo, expected=1)
        self.assertEqual(data["soak"], {"status": "invalid_evidence"})

    def test_output_inside_default_state_rejected(self):
        home = self.root / MARK
        home.mkdir(mode=0o700)
        self.out = home / "support.json"
        self.invoke(expected=2)
        self.assertFalse(self.out.exists())

    def test_protected_inputs_and_output_alias(self):
        home = self.root / MARK
        home.mkdir(mode=0o700)
        state_file = home / "private.json"
        state_file.write_text(MARK)
        for src in [state_file, self.out]:
            self.invoke("--soak", src, expected=2)
            self.assertFalse(self.out.exists())

    def test_soak_recomputed_and_failure_not_hidden(self):
        release = d.release_status()
        source = self.root / MARK
        fields = ("source_revision", "core", "protocol", "schema", "sha256")
        rows = [dict(second=i*60, threads=7, fds=8, rss_kib=6000, cpu_s=i) for i in range(11)]
        report = dict({k: release[k] for k in fields}, runner_sha256=d.r.sha(Path(d.soak.__file__)),
                      cleanup=True, timeouts=0, minutes=10, elapsed_seconds=600, events=5000,
                      counts=dict(awaiting_human=10, cancelled=200), provider_invocations=80,
                      health_ms=dict(n=200, p50=1, p95=2, p99=3, p100=4),
                      idle=rows, findings=[], unexpected=MARK)
        source.write_text(json.dumps(report))
        data = self.invoke("--soak", source)
        self.assertEqual(data["soak"], dict(status="passed", findings=[], minutes=10,
                                            runs=210, health_p95_ms=2))
        self.out.unlink()
        for key, value in (("cleanup", 1), ("runner_sha256", MARK), ("protocol", True),
                           ("idle", rows[:-1]), ("findings", [MARK]), ("timeouts", 1)):
            source.write_text(json.dumps(dict(report, **{key: value})))
            self.assertEqual(d.soak_status(source, release), d.INVALID)
        for row in rows[-3:]:
            row["fds"] = 15
        source.write_text(json.dumps(report))
        self.assertEqual(d.soak_status(source, release), d.INVALID)
        report["findings"] = ["fd_growth"]
        source.write_text(json.dumps(report))
        data = self.invoke("--soak", source, expected=1)
        self.assertEqual(data["soak"]["status"], "review")
        self.assertEqual(data["next_actions"], ["repeat_isolated_soak"])

    def test_single_health_request_and_malformed_response(self):
        for raw in [b'{"jsonrpc":"2.0","id":true}', b'{"error":"private"}', b"x"*65537]:
            stream = Mock()
            stream.recv.side_effect = [raw[i:i+4096] for i in range(0, len(raw), 4096)] + [b"\n"]
            with self.assertRaises(ValueError):
                d.health(stream, 1)
            stream.sendall.assert_called_once()
            self.assertEqual(json.loads(stream.sendall.call_args.args[0]), {
                "jsonrpc": "2.0", "id": 1, "method": "v1.health", "params": {}})

    def test_fake_peer_refused_before_request(self):
        # Peer credentials are checked before sending the first byte.
        state = self.root / "state"
        state.mkdir(mode=0o700)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(state / "core.sock"))
            listener.listen(1)
            listener.settimeout(2)
            with patch.object(d.r, "validate_image"):
                status = d.service_status(state, self.root / "unknown", d.release_status())
            self.assertEqual(status["status"], "identity_mismatch")
            peer, _ = listener.accept()
            with peer:
                peer.settimeout(2)
                self.assertEqual(peer.recv(1), b"")

    def test_real_peer(self):
        # Selected only by the opt-in Rust target with the reviewed release.
        r = d.r
        r.clean_inputs()
        sys.path.insert(0, str(r.AUDIT))
        import audit
        binary = Path("target/release/omni-core").resolve()
        r.stage(binary, self.root / "core", r.evidence(r.CURRENT))
        with r.service(self.root, "case", audit.fixture(self.root)) as core:
            core.boot()
            for exe, expected, status in [(binary, 1, "identity_mismatch"), (core.exe, 0, "ok")]:
                data = self.invoke("--core", exe, "--state", core.state, expected=expected)
                self.assertEqual(data["service"]["status"], status)
                self.out.unlink()
            self.assertEqual(core.rpc("health")["running"], 0)
            self.assertFalse(core.pids())
            # Smoke-test the real workload without simulating elapsed time.
            first = d.soak.reviewed(core, 0)
            before = core.rpc("snapshot", id=first)
            timings = []
            d.soak.burst(core, 0, timings)
            self.assertEqual(len(timings), 2)
            self.assertEqual(core.rpc("snapshot", id=first), before)
            core.stop()


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Diagnostics)
    real = sys.argv[1:] == ["--real"]
    tests = [case for case in suite if (case.id().endswith(".test_real_peer")) == real]
    result = unittest.TextTestRunner().run(unittest.TestSuite(tests))
    sys.exit(0 if tests and result.wasSuccessful() else 1)
