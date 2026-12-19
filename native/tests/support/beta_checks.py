"""Beta package checks with a stand-in Core and app. No daemon, network or real home is used."""
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import beta

# Answers health, up and stop like omni-core, with state kept under the fake home.
STUB_CORE = """#!/bin/bash
home="$HOME/.omni-native"
case "$1" in
  health) [ -f "$home/stub-running" ] || exit 1
          printf '{"protocol":1,"pid":1,"running":%s,"version":"0.1.0","restart_required":false}\\n' \\
                 "$(cat "$HOME/stub-busy" 2>/dev/null || echo 0)" ;;
  up) mkdir -p "$home"; touch "$home/stub-running"; exec "$0" health ;;
  stop) rm -f "$home/stub-running"; echo '{}' ;;
  *) exit 2 ;;
esac
# build MARK
"""
NOW = datetime(2026, 12, 19, tzinfo=timezone.utc)


class Package(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="omni-beta-test.")
        self.root = Path(self.tmp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "TMPDIR": str(self.root) + "/", "LANG": "C"}

    def tearDown(self):
        self.tmp.cleanup()

    def package(self, mark):
        source = self.root / f"src-{mark}"
        app = source / "OmniNative.app/Contents/MacOS"
        app.mkdir(parents=True)
        (app / "OmniNative").write_text(f"app {mark}\n")
        core = source / "omni-core"
        core.write_text(STUB_CORE.replace("MARK", mark))
        dest = self.root / f"pkg-{mark}"
        beta.assemble(dest, source / "OmniNative.app", core, beta.beta_version(mark * 40, NOW), mark * 40, NOW)
        return dest

    def run_tool(self, *args, ok=True):
        result = subprocess.run([str(a) for a in args], env=self.env, capture_output=True, text=True, timeout=60)
        if ok and result.returncode:
            self.fail(f"{args[0]} failed: {result.stderr}")
        if not ok:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result

    @property
    def support(self):
        return self.home / "Library/Application Support/OmniNative"

    def tool(self, *args, ok=True):
        return self.run_tool(self.support / "Beta/omni-beta", *args, ok=ok)

    def state(self):
        rows = (self.support / "Beta/state").read_text().splitlines()
        return dict(row.split("=", 1) for row in rows)

    def store(self, *rows):
        path = self.home / ".omni-native/core.sqlite3"
        path.parent.mkdir(mode=0o700, exist_ok=True)
        with sqlite3.connect(path) as db:
            db.execute("create table if not exists notes(text)")
            db.executemany("insert into notes values(?)", [(row,) for row in rows])

    @staticmethod
    def rows(path):
        with sqlite3.connect(path) as db:
            return [row[0] for row in db.execute("select text from notes order by rowid")]

    def test_install_update_rollback_and_uninstall(self):
        first, second = self.package("a"), self.package("b")
        self.run_tool(first / "install.sh")
        v1 = self.state()
        self.assertTrue(v1["version"].endswith(".aaaaaaa"))
        self.assertEqual(v1["last_backup"], "")
        core = self.support / "Core" / v1["core"] / "omni-core"
        self.assertEqual(core.stat().st_mode & 0o777, 0o500)
        self.assertTrue((self.home / "Applications/Omni Beta.app/Contents/MacOS/OmniNative").is_file())

        self.tool("start", "--no-open")
        self.assertIn("Core running", self.tool("status").stdout)
        self.store("one")

        # Updating stops the idle Core and backs up the store first.
        self.run_tool(second / "install.sh")
        v2 = self.state()
        self.assertEqual((v2["previous_version"], v2["previous_core"]), (v1["version"], v1["core"]))
        self.assertFalse((self.home / ".omni-native/stub-running").exists())
        self.assertEqual(self.rows(Path(v2["last_backup"]) / "core.sqlite3"), ["one"])
        app = self.home / "Applications/Omni Beta.app/Contents/MacOS/OmniNative"
        self.assertEqual(app.read_text(), "app b\n")

        report = self.tool("report").stdout.split("Report written to ")[1].split("\n")[0]
        fields = json.loads(Path(report).read_text())
        self.assertEqual((fields["beta"], fields["core_running"]), (v2["version"], False))
        self.assertNotIn(str(self.home), Path(report).read_text())

        self.store("two")
        self.tool("rollback")
        self.assertEqual(self.state(), {"version": v1["version"], "core": v1["core"], "previous_version": "",
                                        "previous_core": "", "last_backup": ""})
        self.assertEqual(self.rows(self.home / ".omni-native/core.sqlite3"), ["one"])
        kept = list((self.support / "Backups").glob("*-rolled-back-from-*/omni-native/core.sqlite3"))
        self.assertEqual([self.rows(path) for path in kept], [["one", "two"]])
        self.assertEqual(app.read_text(), "app a\n")
        self.tool("rollback", ok=False)

        self.tool("uninstall")
        self.assertFalse((self.home / "Applications/Omni Beta.app").exists())
        self.assertFalse((self.support / "Beta").exists())
        self.assertEqual(list((self.support / "Core").iterdir()), [])
        self.assertEqual(self.rows(self.home / ".omni-native/core.sqlite3"), ["one"])
        self.assertTrue(any((self.support / "Backups").iterdir()))

    def test_refusals(self):
        first, second = self.package("a"), self.package("b")
        (second / "README.md").write_text("changed\n")
        self.assertIn("damaged", self.run_tool(second / "install.sh", ok=False).stderr)
        self.assertFalse((self.support / "Beta").exists())

        self.store("theirs")
        self.assertIn("did not create", self.run_tool(first / "install.sh", ok=False).stderr)
        self.assertFalse((self.support / "Beta").exists())
        self.run_tool(first / "install.sh", "--adopt-existing-store")
        self.assertEqual(self.rows(Path(self.state()["last_backup"]) / "core.sqlite3"), ["theirs"])
        self.assertIn("already installed", self.run_tool(first / "install.sh").stdout)

        third = self.package("c")
        self.tool("start", "--no-open")
        (self.home / "stub-busy").write_text("1")
        self.assertIn("active run", self.run_tool(third / "install.sh", ok=False).stderr)
        self.assertTrue(self.state()["version"].endswith(".aaaaaaa"))
        self.assertIn("active run", self.tool("stop", ok=False).stderr)

    def test_builder_inputs(self):
        with self.assertRaises(ValueError):
            beta.beta_version("abc", NOW)
        self.assertEqual(beta.beta_version("0123456789abcdef" * 2 + "01234567", NOW), "0.1.0-beta.20261219.0123456")
        for dest in [Path("relative"), self.root, self.root / "missing/parent"]:
            with self.assertRaises(ValueError):
                beta.validate_destination(dest)
        folder = self.root / "sums"
        folder.mkdir()
        (folder / "a b.txt").write_text("x")
        self.assertEqual(beta.write_sums(folder), 1)
        self.assertIn("  a b.txt\n", (folder / "SHA256SUMS").read_text())
        (folder / "link").symlink_to("a b.txt")
        with self.assertRaises(ValueError):
            beta.write_sums(folder)

    def test_seal_refuses_changed_binaries(self):
        dest = self.package("a")
        (dest / "omni-core").write_text("changed\n")
        with self.assertRaises(ValueError):
            beta.seal(dest)


if __name__ == "__main__":
    unittest.main()
