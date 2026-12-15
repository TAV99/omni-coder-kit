"""Launch the integrated development build with its own persistent Core."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from diagnostics import private_dir, verified_peer

TARGET = Path(__file__).resolve().parents[1] / "target"
CORE = TARGET / "release/omni-core"
APP = TARGET / "desktop/Build/Products/Release/OmniNative.app"
ROOT = Path.home().resolve() / ".omni-native-dev"
STATE = ROOT / "state"
PROJECT = ROOT / "Demo"
FILES = {
    "a.js": "module.exports = 0;\n",
    "b.js": "module.exports = 0;\n",
    "test.js": """const test = require("node:test");
const assert = require("node:assert/strict");
test("sum", () => assert.equal(require("./a.js") + require("./b.js"), 3));
""",
}


def environment():
    # Both processes get the same service location, without stale run IDs or API keys.
    env = {key: os.environ[key] for key in ("PATH", "HOME", "USER", "LOGNAME", "LANG", "TMPDIR")
           if key in os.environ}
    env["OMNI_NATIVE_HOME"] = str(STATE)
    return env


def core(*args):
    return json.loads(subprocess.check_output([CORE, *args], env=environment(), timeout=12))


def ensure_private(path, create):
    if create:
        path.mkdir(mode=0o700, exist_ok=True)
    if not private_dir(path):
        raise ValueError(f"Expected a private directory owned by this account at {path}")


def verify_service(info):
    with socket.socket(socket.AF_UNIX) as stream:
        stream.settimeout(2)
        stream.connect(str(STATE / "core.sock"))
        if verified_peer(stream, CORE) != info["pid"]:
            raise ValueError("Core service changed during startup")
    if info["protocol"] != 1:
        raise ValueError("Incompatible Core protocol")


def prepare_demo():
    ensure_private(PROJECT, True)
    for name, content in FILES.items():
        path = PROJECT / name
        try:
            with path.open("x") as source:
                source.write(content)
        except FileExistsError:
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"Expected a regular file at {path}")
    if "Demo" not in core("teams"):
        team = core("template")
        for agent in team:
            if agent["role"] == "worker":
                backend = agent["name"] == "Backend"
                agent.update(provider="claude" if backend else "codex", permission="edit",
                             scope="a.js" if backend else "b.js",
                             fallback_workers=["Frontend" if backend else "Backend"])
        with tempfile.NamedTemporaryFile(mode="w", dir=ROOT) as preset:
            json.dump(team, preset)
            preset.flush()
            core("save", "Demo", preset.name)
    team = core("team", "Demo")
    if not team or any(agent["connection"] != "cli" for agent in team):
        raise ValueError("The saved Demo team requires CLI connections")


def launch(args):
    start = not (args.status or args.stop)
    if start and not (APP / "Contents/MacOS/OmniNative").is_file():
        raise ValueError("Desktop build missing. Run native/start.sh")
    ensure_private(ROOT, start)
    with os.fdopen(os.open(ROOT / "launcher.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW,
                           0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        ensure_private(STATE, start)
        info = core("up" if start else "health")
        verify_service(info)
        print(f"Core PID {info['pid']}   Active runs {info['running']}   State {STATE}")
        if args.stop:
            if info["running"]:
                raise ValueError("Core is busy. Finish active runs before stopping it")
            core("stop")
            print("Shutdown requested")
            return
        if info.get("restart_required"):
            raise ValueError("Core needs a restart. When idle, run native/start.sh --stop")
        if args.status:
            return
        prepare_demo()
        print(f"Project {PROJECT}   Preset Demo")
        if not args.check:
            env = environment()
            settings = dict(OMNI_NATIVE_HOME=str(STATE), OMNI_NATIVE_PROJECT=str(PROJECT),
                            OMNI_NATIVE_PRESET="Demo", OMNI_NATIVE_MODE="coordinate",
                            OMNI_NATIVE_TEST="test.js")
            options = [part for key, value in settings.items() for part in ("--env", f"{key}={value}")]
            subprocess.run(["/usr/bin/open", "-n", APP, *options], env=env, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="native/start.sh", description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="prepare and verify without opening a window")
    mode.add_argument("--status", action="store_true", help="check the development service")
    mode.add_argument("--stop", action="store_true", help="stop the idle development service")
    os.umask(0o077)
    try:
        launch(parser.parse_args())
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"Desktop launcher failed. {error}")
