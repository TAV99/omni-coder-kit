"""Beta package checks with a stand-in Core and app. No daemon, network or real home is used."""
import contextlib
from datetime import datetime, timezone
import io
import json
import os
import re
import shutil
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import beta

# Answers health, up and stop like omni-core, with state kept under the fake home.
STUB_CORE = """#!/bin/bash
home="$HOME/.omni-native"
case "$1" in
  health) [ -f "$home/stub-running" ] || exit 1
          printf '{"protocol":1,"pid":1,"running":%s,"version":"0.1.0","restart_required":false}\\n' \\
                 "$(cat "$HOME/stub-busy" 2>/dev/null || echo 0)" ;;
  up) mkdir -p "$home"; touch "$home/stub-running"; printf '%s\n' "$PATH" > "$HOME/stub-path"; exec "$0" health ;;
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
        # A stand-in for open(1) that records what it would open.
        stubs = self.root / "bin"
        stubs.mkdir()
        (stubs / "open").write_text('#!/bin/bash\nprintf "%s\\n" "$*" >> "$HOME/opened"\n')
        (stubs / "open").chmod(0o755)
        self.path = f"{stubs}:/usr/bin:/bin:/usr/sbin:/sbin"
        # Terminal's usual locale. Under UTF-8, bash 3.2 reads "$NAME…" as part of the variable name.
        self.env = {"HOME": str(self.home), "PATH": self.path, "TMPDIR": str(self.root) + "/",
                    "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"}

    def tearDown(self):
        self.tmp.cleanup()

    def package(self, mark, build=1):
        source = self.root / f"src-{mark}"
        app = source / "OmniNative.app/Contents/MacOS"
        app.mkdir(parents=True)
        (app / "OmniNative").write_text(f"app {mark}\n")
        core = source / "omni-core"
        core.write_text(STUB_CORE.replace("MARK", mark))
        dest = self.root / f"pkg-{mark}"
        beta.assemble(dest, source / "OmniNative.app", core, beta.beta_version(mark * 40, NOW), mark * 40, NOW,
                      build=build)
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
        # A first install starts Core with this PATH and opens the app, so the app can connect at once.
        self.assertTrue((self.home / ".omni-native/stub-running").exists())
        self.assertEqual((self.home / "stub-path").read_text(), self.path + "\n")
        self.assertEqual((self.home / "opened").read_text(), f"{self.home}/Applications/Omni Beta.app\n")

        self.tool("start", "--no-open")
        self.assertIn("Core running", self.tool("status").stdout)
        self.store("one")

        # Updating stops the idle Core, backs up the store, then starts Core again with the saved PATH.
        self.env["PATH"] = self.path + ":/other"
        self.run_tool(second / "install.sh")
        self.env["PATH"] = self.path
        v2 = self.state()
        self.assertEqual((v2["previous_version"], v2["previous_core"]), (v1["version"], v1["core"]))
        self.assertTrue((self.home / ".omni-native/stub-running").exists())
        self.assertEqual((self.home / "stub-path").read_text(), self.path + "\n")
        self.tool("stop")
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

    def test_installed_typescript(self):
        pkg = self.package("a")
        self.run_tool(pkg / "install.sh")
        image = self.support / "Core" / self.state()["core"]
        compiler = image / "tools/node_modules/typescript/lib/_tsc.js"
        self.assertFalse((image / "tools/node_modules/.bin").exists())
        self.assertEqual(beta.r.sha(compiler), beta.r.sha(beta.ROOT / "tools/node_modules/typescript/lib/_tsc.js"))
        compiler.write_text("corrupt")
        refused = self.run_tool(pkg / "install.sh", "--reinstall", ok=False)
        self.assertIn("tools are damaged", refused.stderr)

    def test_notarization_and_cask(self):
        pkg = self.package("a")
        self.assertIn("Developer ID", self.run_tool(pkg / "install.sh", "--require-developer-id", ok=False).stderr)
        with self.assertRaises(ValueError):
            beta.notarize(pkg, "unused")
        data = dict(build=12, signature="developer-id", core_source="pinned-source",
                    archive="omni-beta-12.zip", archive_sha256="b" * 64)
        cask = beta.render_cask(data)
        self.assertIn('version "12"', cask)
        self.assertIn('sha256 "' + "b" * 64 + '"', cask)
        self.assertIn("--require-developer-id", cask)
        with self.assertRaises(ValueError):
            beta.render_cask(dict(data, signature="ad-hoc"))

    def test_notarization_requires_acceptance_and_gatekeeper(self):
        pkg = self.package("a", 12)
        manifest = json.loads((pkg / "manifest.json").read_text())
        manifest["signature"] = "developer-id"
        manifest["core"]["source"] = "pinned-source"
        (pkg / "manifest.json").write_text(json.dumps(manifest))
        with patch.object(subprocess, "run") as run, patch.object(subprocess, "check_output") as submit:
            submit.return_value = b'{"status":"Invalid"}'
            with self.assertRaises(ValueError):
                beta.notarize(pkg, "test-profile")
            self.assertEqual(run.call_count, 1)  # ditto only
            submit.return_value = b'{"status":"Accepted"}'
            beta.notarize(pkg, "test-profile")
            self.assertIn("staple", run.call_args.args[0])
            self.assertIn("--keychain-profile", submit.call_args.args[0])

            def refuse_core(command, **kwargs):
                if command[0] == "/usr/sbin/spctl" and command[-1] == pkg / "omni-core":
                    raise subprocess.CalledProcessError(1, command)

            run.side_effect = refuse_core
            with self.assertRaises(subprocess.CalledProcessError):
                beta.seal(pkg)
            self.assertFalse(Path(f"{pkg}.zip").exists())

    @unittest.skipUnless(os.environ.get("OMNI_TS_TEST_IMAGE"), "requires the Cargo lib test image")
    def test_relocated_typescript(self):
        pkg = self.package("a")
        self.run_tool(pkg / "install.sh")
        image = self.support / "Core" / self.state()["core"]
        binary = image / "relocated"
        shutil.copy2(os.environ["OMNI_TS_TEST_IMAGE"], binary)
        self.env["PATH"] = os.environ["PATH"]
        command = [binary, "typescript_compiles_new_modules_then_runs_node_tests", "--nocapture"]
        result = subprocess.run(command, cwd=self.home, env=self.env, capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 passed", result.stdout)
        (image / "tools/node_modules/typescript/bin/tsc").write_text("corrupt")
        failed = subprocess.run(command, cwd=self.home, env=self.env, capture_output=True, text=True, timeout=90)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("do not match the pinned compiler", failed.stderr)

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

    def test_app_driven_update(self):
        first, second, third = self.package("a", 1), self.package("b", 2), self.package("c", 3)
        self.run_tool(first / "install.sh")
        self.tool("start", "--no-open")
        self.assertEqual(json.loads((second / "manifest.json").read_text())["build"], 2)

        # The app asks first. A busy Core is refused with a message the app shows.
        (self.home / "stub-busy").write_text("1")
        refused = self.run_tool(second / "install.sh", "--check", ok=False)
        self.assertIn("install: Core has 1 active run(s)", refused.stderr)
        (self.home / "stub-busy").write_text("0")
        self.assertIn("Ready to install", self.run_tool(second / "install.sh", "--check").stdout)
        self.assertTrue(self.state()["version"].endswith(".aaaaaaa"))

        # Then it quits and install.sh waits for it, installs, restarts Core and reopens the app.
        # A detached stand-in for the quitting app, reaped by launchd like the real one.
        app = subprocess.run(["/bin/sh", "-c", "/bin/sleep 1 > /dev/null 2>&1 & echo $!"],
                             capture_output=True, text=True, check=True).stdout.strip()
        self.run_tool(second / "install.sh", "--after-app-exit", app, "--open")
        self.assertNotEqual(subprocess.run(["/bin/kill", "-0", app], capture_output=True).returncode, 0)
        self.assertTrue(self.state()["version"].endswith(".bbbbbbb"))
        self.assertTrue((self.home / ".omni-native/stub-running").exists())
        self.assertEqual((self.home / "opened").read_text(), f"{self.home}/Applications/Omni Beta.app\n" * 2)
        self.assertFalse((self.support / "Beta/update-error").exists())

        # A failure after the app quit leaves the installed app, reopens it and tells the app why.
        (self.home / "stub-busy").write_text("2")
        self.run_tool(third / "install.sh", "--after-app-exit", "1999999", "--open", ok=False)
        self.assertTrue(self.state()["version"].endswith(".bbbbbbb"))
        self.assertEqual((self.support / "Beta/update-error").read_text(),
                         "Core has 2 active run(s). Finish or cancel them in the app, then try again.\n")
        self.assertEqual((self.home / "opened").read_text().count("Omni Beta.app"), 3)
        self.assertEqual((self.home / "Applications/Omni Beta.app/Contents/MacOS/OmniNative").read_text(), "app b\n")

    def test_quarantined_download_needs_the_tester(self):
        package = self.package("a")
        subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", "0081;00000000;Test;", package / "omni-core"],
                       check=True)
        # No terminal to ask: nothing is installed and the quarantine stays.
        self.assertIn("quarantined", self.run_tool(package / "install.sh", ok=False).stderr)
        self.assertIn("quarantined", self.run_tool(package / "install.sh", "--check", ok=False).stderr)
        self.assertFalse((self.support / "Beta").exists())
        kept = subprocess.run(["/usr/bin/xattr", "-p", "com.apple.quarantine", package / "omni-core"])
        self.assertEqual(kept.returncode, 0)

    def test_no_variable_runs_into_non_ascii_text(self):
        for name in ("install.sh", "omni-beta"):
            text = (beta.TOOLS / name).read_text()
            self.assertIsNone(re.search(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7f]", text), name)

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
        flags = beta.remap_flags(Path("/Users/u"), Path("/Users/u/w/omni"), Path("/Users/u/.cargo"))
        self.assertEqual(flags.split("\x1f"), ["--remap-path-prefix=/Users/u=/home", "--remap-path-prefix=/Users/u/.cargo=/cargo",
                                         "--remap-path-prefix=/Users/u/w/omni=/omni"])
        with self.assertRaises(ValueError):
            beta.assemble(self.root / "bad", folder, folder / "a b.txt", "v", "a" * 40, NOW, build=0)

    def test_update_record(self):
        dest = self.package("a", 1797687085)
        manifest = json.loads((dest / "manifest.json").read_text())
        self.assertEqual((manifest["build"], manifest["core"]["source"]), (1797687085, "pinned-binary"))
        self.assertEqual(manifest["core"]["unsigned_sha256"], manifest["core"]["sha256"])
        archive = Path(f"{dest}.zip")
        with contextlib.redirect_stdout(io.StringIO()):
            beta.archive_and_report(dest, manifest, 9, archive)
        record = json.loads(Path(f"{dest}.update.json").read_text())
        self.assertEqual(record["build"], 1797687085)
        self.assertEqual(record["archive"], "pkg-a.zip")
        self.assertEqual(record["archive_sha256"], beta.r.sha(archive))
        with self.assertRaises(ValueError):
            beta.seal(dest)

    def test_seal_refuses_changed_binaries(self):
        dest = self.package("a")
        (dest / "omni-core").write_text("changed\n")
        with self.assertRaises(ValueError):
            beta.seal(dest)


if __name__ == "__main__":
    unittest.main()
