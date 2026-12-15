"""Offline checks against the release Core. No window or provider is launched."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

NATIVE = Path(__file__).resolve().parents[2]
CORE = NATIVE / "target/release/omni-core"
LAUNCHER = NATIVE / "scripts/launcher.py"


class DesktopLaunch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="omni launcher ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / ".omni-native-dev"
        self.state = self.root / "state"
        self.env = dict(os.environ, HOME=str(self.home), OMNI_NATIVE_RUN_ID="91",
                        OMNI_NATIVE_HOME=str(self.home / "other"))
        self.addCleanup(self.stop)

    def stop(self):
        if (self.state / "core.sock").is_socket():
            self.core("stop")
            for _ in range(50):
                if not (self.state / "core.sock").exists():
                    break
                time.sleep(0.02)

    def core(self, *args):
        env = dict(self.env, OMNI_NATIVE_HOME=str(self.state))
        return json.loads(subprocess.check_output([CORE, *args], env=env))

    def launch(self, option="--check", success=True):
        result = subprocess.run(["/usr/bin/python3", "-I", "-B", LAUNCHER, option],
                                env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return result.stdout

    def test_reopen_preserves_project_and_team_without_starting_work(self):
        self.launch()
        pid = self.core("health")["pid"]
        team = self.core("team", "Demo")
        self.assertEqual([a["provider"] for a in team], ["codex", "claude", "codex", "codex"])
        self.assertTrue(all(a["connection"] == "cli" for a in team))
        self.assertEqual([a["scope"] for a in team if a["role"] == "worker"], ["a.js", "b.js"])
        team[0]["instructions"] = "Keep this"
        preset = self.home / "edited.json"
        preset.write_text(json.dumps(team))
        self.core("save", "Demo", preset)
        source = self.root / "Demo/a.js"
        source.write_text("module.exports = 1;")
        self.launch()
        self.assertIn(str(pid), self.launch("--status"))
        self.assertEqual(source.read_text(), "module.exports = 1;")
        self.assertEqual(self.core("team", "Demo")[0]["instructions"], "Keep this")
        self.assertFalse((self.home / "other").exists())
        self.assertEqual(self.core("history"), [])
        self.launch("--stop")

    def test_refuse_redirected_home(self):
        target = self.home / "other"
        target.mkdir(mode=0o700)
        self.root.symlink_to(target)
        self.launch(success=False)
        self.assertEqual(list(target.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
