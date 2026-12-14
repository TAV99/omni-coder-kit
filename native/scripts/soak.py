"""Low-duty-cycle release soak on one isolated daemon. Run through soak.sh."""
import json
import os
from pathlib import Path
import signal
import sqlite3
from statistics import median
import sys
import tempfile
import time
from contextlib import closing

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release as r

CLOCK = time.monotonic
BURSTS = 10


def minutes(value):
    duration = int(value)
    r.require(10 <= duration <= 120)
    return duration


def assess(rows, duration):
    # Exclude startup and compare typical idle measurements. These budgets
    # flag a change for investigation, not proof of a memory leak.
    if (len(rows) != duration + 1 or rows[-1]["second"] < duration * 60
            or any(abs(row["second"] - i*60) > 5 for i, row in enumerate(rows))):
        return ["coverage"]
    issues = []
    for metric, tolerance, issue in [("rss_kib", 8192, "rss_growth"),
                                     ("fds", 1, "fd_growth"), ("threads", 1, "thread_growth")]:
        baseline = median(row[metric] for row in rows[1:4])
        tail = median(row[metric] for row in rows[-3:])
        if tail - baseline > tolerance:
            issues.append(issue)
    return issues


def sample(c, start):
    import audit
    health = c.rpc("health")
    r.require(health["running"] == 0 and not health.get("restart_required"))
    r.health_identity(health, c.proc.pid, c.exe)
    values = audit.sample(c)
    threads = r.command("/bin/ps", "-M", "-p", str(c.proc.pid)).splitlines()[1:]
    r.require(threads and values["fds"] > 0 and values["rss_kib"] > 0)
    return dict(second=round(CLOCK()-start, 2), threads=len(threads), **values)


def tick(deadline):
    # Never compress missed work into a burst after sleep or a long stall.
    remaining = deadline - CLOCK()
    r.require(remaining > -3)
    if remaining > 0:
        time.sleep(remaining)


def health_probe(c, timings, expected):
    start = CLOCK()
    value = c.rpc("health")
    timings.append((CLOCK()-start)*1000)
    r.require(value["pid"] == c.proc.pid and value["running"] == expected)
    r.require(not value.get("restart_required"))


def reviewed(c, index):
    job = c.job(f"review-{index}", project=2, goal="sum")
    rid = c.rpc("start", **job)["id"]
    c.approve(rid)
    c.status(rid, "awaiting_human")
    cards = {a["card_id"]: a for a in c.rpc("agents", id=rid)["cards"]}
    b = cards["worker:b"]
    r.require(len(cards["worker:a"]["attempts"]) == 1 and len(b["attempts"]) == 2
              and b["executor"] == "Backend" and b["attempts"][0]["reason"] == "quota")
    events = c.events(rid)
    r.require(events.count("tests_passed") == events.count("review_approved") == 1)
    return rid


def burst(c, index, timings):
    jobs = [c.job(f"churn-{index}-{i}", project=i) for i in range(2)]
    runs = [c.rpc("start", **job)["id"] for job in jobs]
    health_probe(c, timings, 2)
    c.rpc("pause", id=runs[0])
    c.rpc("start", discard="reply", **jobs[0])
    r.require(c.rpc("start", **jobs[0]) == dict(id=runs[0], replayed=True))
    c.rpc("history", limit=10)
    for rid in runs:
        c.rpc("cancel", id=rid)
        c.status(rid, "cancelled")
    health_probe(c, timings, 0)


def exercise(c, duration):
    import audit
    c.boot()
    start = CLOCK()
    idle = [sample(c, start)]
    timings = []
    first = None
    for minute in range(duration):
        base = start + 60 * minute
        rid = reviewed(c, minute)
        if first is None:
            first = c.rpc("snapshot", id=rid)
        for step in range(BURSTS):
            tick(base + 6 + step*4)
            burst(c, minute*BURSTS + step, timings)
        r.require(c.rpc("snapshot", id=first["run"]["id"]) == first)
        r.require(CLOCK() < base + 50)
        tick(base + 60)
        idle.append(sample(c, start))
        r.require(not list(c.tmp.glob("omni-*")))
        print(f"Idle sample {minute+1}/{duration}: {json.dumps(idle[-1])}", file=sys.stderr,
              flush=True)
    c.stop()
    r.require(r.schema(c.db) == 3)
    with closing(sqlite3.connect(c.db.as_uri()+"?mode=ro&immutable=1", uri=True)) as db:
        counts = dict(db.execute("SELECT status,count(*) FROM runs GROUP BY status"))
        r.require(counts == {"awaiting_human": duration, "cancelled": duration * BURSTS * 2})
        r.require(not db.execute("""SELECT id FROM runs LEFT JOIN events
            ON runs.id=events.run_id AND events.kind=runs.status
            GROUP BY id HAVING count(events.seq) != 1""").fetchall())
        events = db.execute("SELECT count(*) FROM events").fetchone()[0]
    r.require(not c.timeouts and not (c.state / "core.sock").exists())
    return dict(minutes=duration, elapsed_seconds=idle[-1]["second"], protocol=c.protocol,
                core=r.version(c.version), schema=3, idle=idle, counts=counts, events=events,
                health_ms=audit.stats(timings), findings=assess(idle, duration),
                timeouts=c.timeouts, provider_invocations=len(c.pids()))


def main(args):
    r.require(len(args) == 2 and os.geteuid() != 0)
    duration = minutes(args[1])
    os.umask(0o077)
    os.nice(15)
    r.clean_inputs()
    digest = r.evidence(r.CURRENT)
    sys.path.insert(0, str(r.AUDIT))
    import audit
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="omni-soak-") as tmp:
        root = Path(tmp)
        r.stage(Path(args[0]), root / "core", digest)
        with r.service(root, "soak", audit.fixture(root)) as core:
            result = exercise(core, duration)
        r.require(not list(root.rglob("core.sock")))
    r.require(not root.exists())
    result.update(sha256=digest, source_revision=r.CURRENT, cleanup=True,
                  runner_sha256=r.sha(Path(__file__)))
    print(json.dumps(result, indent=2, sort_keys=True))
    return 1 if result["findings"] else 0


def interrupted(*_):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main(sys.argv[1:]))
    except (Exception, KeyboardInterrupt):
        print("Incomplete soak. No passing report generated.", file=sys.stderr)
        sys.exit(2)
