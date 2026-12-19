"""Local support report for the reviewed macOS release. No implicit service access."""
import argparse
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release as r
from release import require
import soak

EVIDENCE = r.ROOT / "evidence/p16"
# Reviewed release and restore reports for the pinned pair. Rotate together with
# the release pins; the previous pair's reports are kept under evidence/p16/c9cf945.
PINS = {
    "candidate": "a1986a0fd3c7ed818e2d09b1da657212a88da37ade400336e7ddf01ed3a3b019",
    "restore": "67dca69d91b2a43e55cabbc7e3a03c300eac2e2cab63a37bd0d17ba7375b667b",
}
LIMIT = 65536
INVALID = {"status": "invalid_evidence"}
BAD_DATA = (OSError, ValueError, KeyError, TypeError, OverflowError, RecursionError)
INCIDENTS = {
    "none": None,
    "startup": "verify_release_and_state",
    "connection": "check_local_service",
    "quota": "review_agent_attempts",
    "recovery": "check_recovery_child",
    "storage": "check_space_and_permissions",
    "performance": "repeat_isolated_soak",
}


def unique(pairs):
    obj = dict(pairs)
    require(len(pairs) == len(obj))
    return obj


def finite(value):
    number = float(value)
    require(math.isfinite(number))
    return number


def decode(raw):
    obj = json.loads(raw.decode("utf-8"), object_pairs_hook=unique,
                     parse_float=finite, parse_constant=finite)
    require(type(obj) is dict)
    return obj


def read_object(path, digest=None):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags), "rb") as file:
        require(stat.S_ISREG(os.fstat(file.fileno()).st_mode))
        raw = file.read(LIMIT + 1)
    require(len(raw) <= LIMIT)
    if digest:
        require(hashlib.sha256(raw).hexdigest() == digest)
    return decode(raw)


def release_status():
    try:
        current, restore = [read_object(EVIDENCE / (name + ".json"), pin)
                            for name, pin in PINS.items()]
        require(current["source_revision"] == r.CURRENT and current["core_checks"] == "passed")
        require(restore["restore_drill"] == "passed" and restore["sha256"] == current["sha256"])
        require(all(row["distribution_ready"] is False for row in (current, restore)))
        keys = ("source_revision", "core", "architecture", "protocol", "schema", "sha256")
        return dict(status="verified_offline", **{key: current[key] for key in keys})
    except BAD_DATA:
        return INVALID


def integer(value, low, high):
    require(type(value) is int and low <= value <= high)
    return value


def number(value, high):
    require(type(value) in (int, float) and 0 <= value <= high)
    return value


def soak_status(path, release):
    if path is None:
        return {"status": "not_supplied"}
    try:
        report = read_object(path)
        for key in ("source_revision", "core", "protocol", "schema", "sha256"):
            require(type(report[key]) is type(release[key]) and report[key] == release[key])
        require(report["runner_sha256"] == r.sha(Path(soak.__file__)))
        require(report["cleanup"] is True and integer(report["timeouts"], 0, 0) == 0)
        duration = integer(report["minutes"], 10, 120)
        bursts = duration * soak.BURSTS * 2
        counts = report["counts"]
        require(counts == {"awaiting_human": duration, "cancelled": bursts})
        require(all(type(value) is int for value in counts.values()))
        integer(report["events"], duration + bursts, 10**8)
        integer(report["provider_invocations"], duration, 10**6)
        rows = report["idle"]
        require(type(rows) is list and len(rows) == duration + 1)
        for row in rows:
            number(row["second"], duration * 60 + 5)
            number(row["cpu_s"], 10**6)
            integer(row["threads"], 1, 10**5)
            integer(row["fds"], 1, 10**6)
            integer(row["rss_kib"], 1, 2**40)
        require(number(report["elapsed_seconds"], duration * 60 + 5) == rows[-1]["second"])
        health = report["health_ms"]
        integer(health["n"], bursts, bursts)
        times = [number(health[key], 60000) for key in ("p50", "p95", "p99", "p100")]
        require(times == sorted(times))
        findings = soak.assess(rows, duration)
        require(report["findings"] == findings)
        return dict(status="review" if findings else "passed", minutes=duration,
                    runs=duration + bursts, health_p95_ms=round(times[1], 3), findings=findings)
    except BAD_DATA:
        return INVALID


def project_health(reply, peer):
    require(type(reply) is dict)
    if integer(reply["pid"], 1, 2**31 - 1) != peer:
        return {"status": "identity_mismatch"}
    if integer(reply["protocol"], 0, 65535) != 1 or reply["version"] != "0.1.0":
        return {"status": "incompatible"}
    require(type(reply["methods"]) is list and "v1.health" in reply["methods"])
    running = integer(reply["running"], 0, 4)
    restart = reply.get("restart_required", False)
    require(type(restart) is bool)
    return dict(status="restart_required" if restart else "ok", running=running, protocol=1)


def verified_peer(stream, exe):
    uid, gid = ctypes.c_uint(), ctypes.c_uint()
    require(ctypes.CDLL(None).getpeereid(stream.fileno(), ctypes.byref(uid), ctypes.byref(gid)) == 0)
    require(uid.value == os.geteuid())
    pid = stream.getsockopt(0, 2)  # Darwin SOL_LOCAL, LOCAL_PEERPID
    buf = ctypes.create_string_buffer(4096)
    require(pid > 0 and ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, buf, len(buf)) > 0)
    require(Path(os.fsdecode(buf.value)).samefile(exe))
    return pid


def health(stream, peer):
    deadline = time.monotonic() + 2
    stream.sendall(b'{"jsonrpc":"2.0","id":1,"method":"v1.health","params":{}}\n')
    data = bytearray()
    while b"\n" not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise socket.timeout
        stream.settimeout(remaining)
        chunk = stream.recv(4096)
        require(chunk and len(data) + len(chunk) <= LIMIT)
        data.extend(chunk)
    response = decode(data)
    require(response.get("jsonrpc") == "2.0" and "error" not in response)
    integer(response["id"], 1, 1)
    return project_health(response["result"], peer)


def private_dir(path):
    info = path.lstat()
    return (stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid()
            and stat.S_IMODE(info.st_mode) == 0o700 and path.resolve() == path)


def service_status(state, core, release):
    if state is None:
        return {"status": "not_requested"}
    try:
        if not private_dir(state):
            return {"status": "unsafe_state"}
        r.check_socket(state)
    except FileNotFoundError:
        return {"status": "unavailable"}
    except BAD_DATA:
        return {"status": "unsafe_state"}
    try:
        r.validate_image(core, release["sha256"], release["architecture"])
    except (subprocess.SubprocessError, *BAD_DATA):
        return {"status": "identity_mismatch"}
    try:
        with socket.socket(socket.AF_UNIX) as stream:
            stream.settimeout(2)
            stream.connect(str(state / "core.sock"))
            try:
                peer = verified_peer(stream, core)
            except BAD_DATA:
                return {"status": "identity_mismatch"}
            return health(stream, peer)
    except socket.timeout:
        return {"status": "timeout"}
    except OSError:
        return {"status": "unavailable"}
    except BAD_DATA:
        return {"status": "invalid_response"}


def actions(incident, release, service, result):
    advice = []
    status = service["status"]
    if status == "restart_required":
        advice.extend(["drain_jobs", "check_space_and_permissions", "restart_manually"])
    elif status not in ("ok", "not_requested"):
        advice.append("verify_release_and_state" if status in
                      ("incompatible", "unsafe_state", "identity_mismatch") else "check_local_service")
    if release == INVALID or result == INVALID:
        advice.append("verify_evidence")
    if result["status"] == "review":
        advice.append("repeat_isolated_soak")
    if INCIDENTS[incident]:
        advice.append(INCIDENTS[incident])
    return list(dict.fromkeys(advice))


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError


def output_file(path):
    # Pin the private parent while creating the new file. Never follow a link
    # or truncate an existing report, even when a second collector races us.
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        require(private_dir(path.parent) and os.path.samestat(os.fstat(parent), path.parent.lstat()))
        flags = os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY
        return os.fdopen(os.open(path.name, flags, 0o600, dir_fd=parent), "w")
    finally:
        os.close(parent)


def main():
    parser = Parser(allow_abbrev=False)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--incident", choices=INCIDENTS, default="none")
    for name in ("soak", "state", "core"):
        parser.add_argument("--" + name, type=Path)
    args = parser.parse_args()
    require(bool(args.core) == bool(args.state))
    require(all(path.is_absolute() for path in (args.out, args.core, args.state, args.soak) if path))
    require(args.out.suffix == ".json")
    protected = [Path.home() / ".omni-native", args.state, os.getenv("OMNI_NATIVE_HOME")]
    homes = {Path(path).resolve() for path in protected if path}
    for path in (args.out, args.soak, args.core):
        if path:
            require(path.resolve() == path and not homes.intersection(path.parents))
    require(args.out not in (args.soak, args.core, args.state))
    # Reserve the output before making even an explicit service request.
    with output_file(args.out) as out:
        release = release_status()
        result = soak_status(args.soak, release)
        service = service_status(args.state, args.core, release)
        advice = actions(args.incident, release, service, result)
        json.dump(dict(format_version=1, distribution_ready=False, incident=args.incident,
                       release=release, service=service, soak=result, next_actions=advice),
                  out, indent=2, sort_keys=True)
        out.write("\n")
    return 1 if advice else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Exception, KeyboardInterrupt):
        print("Cannot produce support report. Check arguments and private output.", file=sys.stderr)
        sys.exit(2)
