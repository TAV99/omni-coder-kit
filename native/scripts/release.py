"""Local verification of the reviewed macOS release pair. No default service access."""
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
from contextlib import closing, contextmanager

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT.parent / "scripts/core-reliability"
# Reviewed source snapshots containing the release evidence. Update both pins
# only after a new offline matrix and independent review of the binary hashes.
CURRENT = "f513d2bb33e1d75297412fa7b155de8ab61b469f"
OLD = "6fb16a0e24fff487d921f225d4876343d9109aa3"
# Audit report prefix for each pin, read at that pin's revision. Both are
# post-fix candidates, so both must report no findings.
EVIDENCE = {CURRENT: "candidate", OLD: "candidate"}
BUILD = ["Cargo.toml", "Cargo.lock", "src", "tools/package-lock.json", "tools/package.json",
         "../templates/workflows/superpower-sdlc.md"]
FIXTURES = ["tests/fixtures", "tests/e2e.rs", "tests/scenarios", "tests/support/mod.rs",
            "tests/support/common.rs", "tests/support/reliability.rs", "examples",
            "../scripts/core-reliability/audit.py"]


def require(condition):
    if not condition:
        raise ValueError("check failed")


def command(*args, env=None, timeout=20):
    return subprocess.check_output(args, cwd=ROOT, stdin=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, timeout=timeout, env=env)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def clean_inputs():
    paths = BUILD + FIXTURES + ["build.rs", ".cargo", "../.cargo", "src/bin"]
    require(not command("git", "status", "--porcelain", "--untracked-files=all", "--", *paths))
    command("git", "diff", "--exit-code", CURRENT, "--", *paths)
    require(not (ROOT / "build.rs").exists())
    for directory in (ROOT, ROOT.parent):
        for name in ("config", "config.toml"):
            require(not (directory / ".cargo" / name).exists())
    listing = command("git", "ls-tree", "-r", CURRENT, "--", *BUILD)
    require(listing and command("git", "rev-parse", "--show-toplevel").strip() == os.fsencode(ROOT.parent))
    return hashlib.sha256(listing).hexdigest()


def evidence(revision):
    require(revision in EVIDENCE)
    prefix = EVIDENCE[revision]
    rows = [json.loads(command("git", "show",
            f"{revision}:scripts/core-reliability/{prefix}-{i}.json")) for i in (1, 2)]
    # The runner may change between pins. Each report must match the one at its own pin.
    runner = hashlib.sha256(command("git", "show",
                            f"{revision}:scripts/core-reliability/audit.py")).hexdigest()
    for row in rows:
        require(row["cleanup"] is True and row["arch"] == platform.machine() == "arm64")
        require(re.fullmatch("[a-f0-9]{64}", row["sha256"]))
        require(row["audit_sha256"] == runner)
        require(row["findings"] == [])
    require(rows[0]["sha256"] == rows[1]["sha256"])
    return rows[0]["sha256"]


def validate_image(path, expected, arch):
    require(arch == platform.machine() == "arm64")
    require(path.is_absolute() and not path.is_symlink() and path.is_file())
    mode = path.stat().st_mode
    require(os.access(path, os.X_OK) and mode & 0o6022 == 0)
    require(sha(path) == expected)
    require(command("/usr/bin/lipo", "-archs", path).decode().strip() == arch)


def stage(source, dest, digest):
    validate_image(source, digest, platform.machine())
    with source.open("rb") as src, dest.open("xb") as out:
        shutil.copyfileobj(src, out)
    dest.chmod(0o500)
    validate_image(dest, digest, platform.machine())


def health_identity(health, pid, exe):
    require(type(health["protocol"]) is int and health["protocol"] == 1)
    require(health["pid"] == pid and not health.get("restart_required"))
    require(health["version"] and {"v1.health", "v1.history", "v1.stop"} <= set(health["methods"]))
    buf = ctypes.create_string_buffer(4096)
    require(ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, buf, len(buf)) > 0)
    require(Path(os.fsdecode(buf.value)).samefile(exe))


def check_socket(state):
    require(state.stat().st_uid == os.getuid() and stat.S_IMODE(state.stat().st_mode) == 0o700)
    meta = (state / "core.sock").lstat()
    require(stat.S_ISSOCK(meta.st_mode) and meta.st_uid == os.getuid())


def schema(path):
    # Only inspect stopped and checkpointed journals. Never skip pending WAL data.
    wal = Path(str(path) + "-wal")
    require(path.is_file() and (not wal.exists() or wal.stat().st_size == 0))
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)])
        require(not db.execute("PRAGMA foreign_key_check").fetchall())
        return db.execute("PRAGMA user_version").fetchone()[0]


@contextmanager
def service(root, name, image):
    # Reuse the isolated P15 doubles, source verification and bounded RPCs.
    import audit

    class Verified(audit.Core):
        peak = 0

        def boot(self):
            require(not (self.state / "core.sock").is_symlink())
            if (self.state / "core.sock").exists():
                require(self.crashed)
            super().boot()
            check_socket(self.state)
            health = self.rpc("health")
            health_identity(health, self.proc.pid, self.exe)
            cli = json.loads(command(self.exe, "health", env=self.env))
            require(cli == health)
            self.protocol = cli["protocol"]
            self.crashed = False
            self.sample()

        def sample(self):
            rss = int(command("/bin/ps", "-p", str(self.proc.pid), "-o", "rss="))
            self.peak = max(self.peak, rss * 1024)

        def rpc(self, *args, **kwargs):
            try:
                return super().rpc(*args, **kwargs)
            except TimeoutError:
                self.timeouts += 1
                raise

        timeouts = 0

        crashed = False

        def stop(self, crash=False):
            self.sample()
            super().stop(crash)
            self.crashed = crash
            if not crash:
                require(not (self.state / "core.sock").exists())

    c = Verified(root, name, image)
    try:
        yield c
        require(c.proc is None and not c.crashed)
    finally:
        c.cleanup()
    require(not any(map(audit.alive, c.pids())))


def matrix(expected):
    # Require the test runner's own release artifact to match the staged bytes.
    binary = ROOT / "target/release/omni-core"
    validate_image(binary, expected, platform.machine())
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "CARGO_HOME", "RUSTUP_HOME")
           if k in os.environ}
    env.update(CARGO_TARGET_DIR=str(ROOT / "target"), CARGO_NET_OFFLINE="true",
               CARGO_BUILD_JOBS="2", CARGO_TERM_COLOR="never")
    out = command("cargo", "test", "--offline", "--locked", "--release", "--test", "e2e",
                  "p15_", "--", "--test-threads=1", env=env, timeout=300).decode()
    expected_names = set(re.findall(r"^fn (p15_\w+)\(", (ROOT / "tests/e2e.rs").read_text(), re.M))
    passed = re.findall(r"^test (p15_\w+) \.\.\. ok$", out, re.M)
    require(len(passed) == len(expected_names) == 12 and set(passed) == expected_names)
    validate_image(binary, expected, platform.machine())
    return len(passed)


def smoke(c):
    c.boot()
    runs = []
    for i in range(4):
        job = c.job(f"project-{i}", i)
        result = c.rpc("start", **job)
        runs.append(result["id"])
        require(c.rpc("start", **job)["replayed"])
        c.rpc("health", discard="immediate")
        require(c.rpc("health")["running"] == i+1)
        if i == 0:
            require(not c.accepted("start", **c.job("conflict")))
    c.sample()
    require(not c.accepted("start", **c.job("fifth", 4)))
    c.rpc("pause", id=runs[0])
    c.status(runs[0], "paused")
    for run in runs:
        c.rpc("cancel", id=run)
        c.status(run, "cancelled")
    require(not c.pids())
    c.stop()



def version(text):
    require(re.fullmatch(r"\d{1,4}\.\d{1,4}\.\d{1,4}", text))
    return text


def tools():
    for name, pinned in json.loads(Path("tools/package.json").read_text())["dependencies"].items():
        installed = Path("tools/node_modules") / name / "package.json"
        require(json.loads(installed.read_text())["version"] == pinned)
    return dict(rustc=version(command("rustc", "--version").decode().split()[1]),
                cargo=version(command("cargo", "--version").decode().split()[1]),
                node=version(command("node", "--version").decode().strip().removeprefix("v")),
                typescript=version(json.loads(Path("tools/node_modules/typescript/package.json")
                                              .read_text())["version"]))


def release(root, image, digest):
    versions = tools()
    count = matrix(digest)
    import audit
    with service(root, "recover", image) as recovery:
        require(audit.recovery(recovery)["reused"] == ["a"])
    with service(root, "Thử", image) as c:
        smoke(c)
        observed = schema(c.db)
        require(observed == 3)
    return dict(**versions, core=version(c.version), protocol=c.protocol, schema=observed,
                p15_tests=count, peak_rss_bytes=max(c.peak, recovery.peak),
                leaked_children=sum(map(audit.alive, c.pids() | recovery.pids())),
                remaining_sockets=len(list(root.rglob("core.sock"))),
                timeouts=c.timeouts + recovery.timeouts, core_checks="passed")


def report(fields, drill):
    # Construct the output from typed, bounded scalars. Never serialize RPC
    # results, subprocess output or exception strings.
    allowed = {"core", "protocol", "schema"}
    if drill:
        from restore import CHECKS
        allowed.update(CHECKS | {"restore_drill", "old_schema", "migration_from", "runs", "events"})
    else:
        allowed.update({"rustc", "cargo", "node", "typescript", "p15_tests",
                        "peak_rss_bytes", "leaked_children", "remaining_sockets",
                        "timeouts", "core_checks"})
    require(set(fields) == allowed)
    for key, value in fields.items():
        if key in ("core", "rustc", "cargo", "node", "typescript"):
            version(value)
        elif key in ("core_checks", "restore_drill"):
            require(value == "passed")
        elif drill and key in CHECKS:
            require(value is True)
        else:
            require(type(value) is int and 0 <= value <= 2**48)
    if not drill:
        require(fields["p15_tests"] == 12 and fields["peak_rss_bytes"] > 0)
        require(all(fields[key] == 0 for key in ("leaked_children", "remaining_sockets", "timeouts")))
    return dict(**fields, desktop_checks="missing", signing="unverified",
                notarization="unverified", distribution_ready=False,
                blockers=["desktop_checks", "signing", "notarization", "release_approval"])


def validate_destination(dest):
    require(dest.is_absolute() and dest.resolve(strict=False) == dest and not dest.is_symlink())
    require(not dest.exists() and dest.parent.is_dir())
    homes = [Path.home() / ".omni-native"]
    if os.environ.get("OMNI_NATIVE_HOME"):
        homes.append(Path(os.environ["OMNI_NATIVE_HOME"]))
    for home in homes:
        path = home.resolve()
        require(dest != path and path not in dest.parents and dest not in path.parents)


def main(args):
    require(platform.system() == "Darwin" and os.geteuid() != 0)
    sys.path.insert(0, str(ROOT / "scripts"))
    drill = len(args) == 4 and args[0] == "restore"
    require(drill or (len(args) == 3 and args[0] == "check"))
    os.umask(0o077)
    os.nice(12)
    source, dest = map(Path, args[-2:])
    validate_destination(dest)
    inputs = clean_inputs()
    digest = evidence(CURRENT)
    validate_image(source, digest, platform.machine())
    if drill:
        old = Path(args[1])
        previous = evidence(OLD)
        require(previous != digest)
        validate_image(old, previous, platform.machine())
    dest.mkdir(mode=0o700)
    sys.path.insert(0, str(AUDIT))
    import audit
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="omni-p16-") as tmp:
        root = Path(tmp)
        stage(source, root / "core", digest)
        image = audit.fixture(root)
        if drill:
            import restore
            stage(old, root / "prior", previous)
            result = report(restore.drill(root, image, dest / "private"), True)
            result.update(old_sha256=previous, old_revision=OLD)
        else:
            result = report(release(root, image, digest), False)
            stage(root / "core", dest / "omni-core", digest)
        require(clean_inputs() == inputs)
    result.update(architecture=platform.machine(), sha256=digest, source_revision=CURRENT,
                  build_inputs_sha256=inputs, profile="release")
    text = json.dumps(result, sort_keys=True, indent=2) + "\n"
    with (dest / "report.json").open("x") as output:
        output.write(text)
    sys.stdout.write(text)


if __name__ == "__main__":
    # The restore module shares this exact verifier instance.
    sys.modules["release"] = sys.modules[__name__]
    try:
        main(sys.argv[1:])
    except Exception:
        print("Offline verification failed. Check inputs, artifacts and prerequisites.", file=sys.stderr)
        sys.exit(1)
