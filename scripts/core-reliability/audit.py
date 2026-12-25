"""Offline macOS release audit. Run from native/ with /usr/bin/python3 -B."""
import hashlib
import json
import math
import os
import platform
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

CLOCK = time.monotonic
BINARY = Path("target/release/omni-core")
SOURCES = {"a.js": "// BASE_A", "b.js": "// BASE_B", "test.js":
           "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));"}
CONFIG = (".codex", ".claude", ".gemini")


def check(condition, detail):
    if not condition:
        raise AssertionError(detail)


def wait_for(fn, timeout=10):
    deadline = CLOCK() + timeout
    while CLOCK() < deadline:
        result = fn()
        if result:
            return result
        time.sleep(.025)
    raise TimeoutError(fn)


def alive(pid):
    try:
        os.kill(pid, 0)  # Existence check only, never signal a provider.
        return True
    except ProcessLookupError:
        return False


def fixture(root):
    image = root / "double"
    subprocess.run(["/usr/bin/cc", "-DP15", "tests/fixtures/recovery.c", "-o", image],
                   check=True, timeout=30)
    imports = subprocess.check_output(["/usr/bin/nm", "-u", image], text=True).split()
    allowed = """___chkstk_darwin ___snprintf_chk ___stack_chk_fail ___stack_chk_guard
        ___stderrp ___stdinp ___stdoutp _exit _fclose _fflush _fopen _fprintf _fputs _fread
        _getenv _getpid _printf _putchar _puts _sleep _sscanf _strcmp _strstr _time _usleep"""
    check(imports and set(imports) <= set(allowed.split()), "unexpected provider imports")
    return image.read_bytes()


def race(fn):
    barrier = threading.Barrier(4, timeout=5)

    def one(index):
        barrier.wait()
        return fn(index)

    with ThreadPoolExecutor(max_workers=4) as pool:
        return list(pool.map(one, range(4)))


def single(results):
    check(len({r["id"] for r in results}) == 1 and
          sum(r["replayed"] is False for r in results) == 1, results)
    return results[0]["id"]


class Refused(Exception):
    pass


class Core:
    def __init__(self, root, name, image):
        self.home = root / name
        self.exe = root / "core"
        self.state = self.home / "state"
        self.db = self.state / "core.sqlite3"
        self.tmp = self.home / "tmp"
        self.bin = self.home / ".local/bin"
        self.image = image
        self.proc = None
        for sub in (*CONFIG, ".local/bin", "state", "tmp"):
            (self.home / sub).mkdir(mode=0o700, parents=True)
        self.env = dict(HOME=str(self.home), OMNI_NATIVE_HOME=str(self.state),
                        TMPDIR=str(self.tmp), PATH=str(self.bin))
        for name in ("codex", "claude", "agy"):
            path = self.bin / name
            path.write_bytes(image)
            path.chmod(0o555)
        (self.bin / "node").symlink_to(Path(shutil.which("node")).resolve(strict=True))
        self.team = json.loads(subprocess.check_output([self.exe, "template"],
                               cwd=self.home, env=self.env, timeout=5))

    def pids(self):
        return {int(pid) for sub in CONFIG for log in (self.home / sub).glob("pids")
                for pid in log.read_text().split()}

    def launch(self):
        check(self.proc is None, "already running")
        for name in ("codex", "claude", "agy"):
            p = self.bin / name
            check(p.resolve(strict=True) == p and p.stat().st_mode & 0o777 == 0o555
                  and p.read_bytes() == self.image, "unverified provider")
        self.proc = subprocess.Popen([self.exe, "serve"], cwd=self.home, env=self.env,
                                     start_new_session=True, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.DEVNULL)

    def boot(self):
        def ready():
            check(self.proc.poll() is None, "daemon exited before health")
            try:
                health = self.rpc("health")
            except (ConnectionRefusedError, FileNotFoundError):
                return False
            check(health["protocol"] == 1 and health["pid"] == self.proc.pid, "wrong service")
            return health["version"]

        start = CLOCK()
        self.launch()
        self.version = wait_for(ready)
        return round(1000 * (CLOCK() - start), 2)

    def stop(self, crash=False):
        if crash:
            self.proc.kill()
        else:
            self.rpc("stop")
        check(self.proc.wait(timeout=6) == (-9 if crash else 0), "unexpected exit")
        self.proc = None

    def cleanup(self):
        if self.proc is not None:
            self.proc.kill()
            self.proc.wait(timeout=6)
        wait_for(lambda: not any(map(alive, self.pids())))
        for p in self.home.glob("proj*"):
            check({f.name: f.read_text() for f in p.iterdir()} == SOURCES, "source drift")

    def rpc(self, method, discard=False, **params):
        data = dict(jsonrpc="2.0", id=1, method="v1." + method, params=params)
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(6)
            sock.connect(str(self.state / "core.sock"))
            sock.sendall(json.dumps(data).encode() + b"\n")
            if discard:
                # A disconnect before dispatch has an unknown outcome. Wait for one
                # byte only when testing a lost reply after the server committed.
                if discard == "reply":
                    check(sock.recv(1) == b"{", "no reply")
                return
            with sock.makefile("rb") as stream:
                line = stream.readline(4194305)
        check(line.endswith(b"\n"), method)
        obj = json.loads(line)
        check(obj["id"] == 1 and obj["jsonrpc"] == "2.0", method)
        if "error" in obj:
            raise Refused(obj["error"])
        return obj["result"]

    def accepted(self, method, **params):
        try:
            self.rpc(method, **params)
            return True
        except Refused:
            return False

    def job(self, key, project=0, goal=None, manual=False):
        path = self.home / ("proj%d" % project)
        if not path.exists():
            path.mkdir()
            for name, text in SOURCES.items():
                (path / name).write_text(text)
        team = [dict(a) for a in self.team]
        job = dict(key=key, project=str(path), goal=goal or "Audit", team=team,
                   rehearsal=goal is None, interactive=True, allow_paid=False)
        if goal:
            team[1].update(permission="edit", scope="a.js")
            team[2].update(permission="edit", scope="b.js", fallback_workers=["Backend"])
            if goal == "p10-steer":
                team[2]["provider"] = "claude"
            job.update(coordinated=True, test="test.js", manual_recovery=manual)
        return job

    def gate(self, run, kind="plan", version=1):
        def ready():
            snap = self.rpc("snapshot", id=run)
            check(snap["run"]["status"] == "running", snap["run"].get("error"))
            g = snap.get("gate") or {}
            return g.get("kind") == kind and g.get("version") == version
        wait_for(ready)

    def status(self, run, expected):
        def ready():
            row = self.rpc("run", id=run)
            check(row["status"] != "failed", row.get("error"))
            return row["status"] == expected
        wait_for(ready)

    def approve(self, run):
        self.gate(run)
        self.rpc("approve_plan", id=run, version=1)

    def events(self, run):
        through = self.rpc("snapshot", id=run)["through_seq"]
        cursor = 0
        events = []
        while cursor < through:
            page = self.rpc("events", id=run, after=cursor, through=through)
            check(0 < len(page) <= 8, "missing events")
            for event in page:
                check(cursor < event["seq"] <= through, "event cursor")
                cursor = event["seq"]
                events.append(event["kind"])
        return events


def recovery(c):
    c.boot()
    parent = c.rpc("start", **c.job("parent", goal="sum", manual=True))["id"]
    c.approve(parent)
    c.gate(parent, "recovery")
    c.stop(crash=True)
    c.boot()
    c.status(parent, "interrupted")
    retained = c.rpc("recovery_status", id=parent)["checkpoint_tasks"]
    check(retained == ["a"], retained)
    cursor = c.rpc("snapshot", id=parent)["through_seq"]
    child = single(race(lambda _: c.rpc("recover", id=parent, key="child")))
    check(not c.accepted("recover", id=parent, key="other"), "duplicate recovery")
    check(c.rpc("snapshot", id=parent)["through_seq"] == cursor and
          c.rpc("recovery_status", id=parent)["recovered_id"] == child, "parent cursor")
    check(c.rpc("run", id=child)["parent"] == parent, "lost parent")
    c.approve(child)
    c.gate(child, "recovery")
    c.rpc("reassign_task", id=child, task_id="b", version=1, worker="Backend")
    c.status(child, "awaiting_human")
    reused = [t["id"] for t in c.rpc("graph", id=child)["tasks"] if t["reused"]]
    check(reused == retained, "lost task")
    events = c.events(child)
    for kind in ("plan_approved", "tests_passed", "review_approved"):
        check(events.count(kind) == 1, events)
    auto = c.rpc("start", **c.job("auto", goal="sum"))["id"]
    c.approve(auto)
    c.status(auto, "awaiting_human")
    cards = {a["card_id"]: a for a in c.rpc("agents", id=auto)["cards"]}
    b = cards["worker:b"]
    check(len(cards["worker:a"]["attempts"]) == 1 and len(b["attempts"]) == 2
          and b["executor"] == "Backend" and b["attempts"][0]["reason"] == "quota", b)
    check(len(c.rpc("history")) == 3, "extra child")
    c.stop()
    return dict(recover_clients=4, children=1, reused=reused, fresh_tests_and_review=True,
                automatic_b=[b["owner"], b["executor"]], automatic_a_attempts=1)


def steady_worker(c, before):
    """The worker sleeps. Core's own CLI calls before it end within milliseconds."""
    def sample():
        started = [pid for pid in c.pids() - before if alive(pid)]
        time.sleep(.1)
        return [pid for pid in started if alive(pid)]

    workers = wait_for(sample)
    check(len(workers) == 1, "sleeping worker not observed")
    return workers[0]


def worker_exit(c):
    c.boot()
    result = {}
    for mode in ("cancel", "crash"):
        run = c.rpc("start", **c.job(mode, goal="p10-steer"))["id"]
        c.gate(run)
        before = c.pids()
        c.rpc("approve_plan", id=run, version=1)
        pid = steady_worker(c, before)
        start = CLOCK()
        if mode == "crash":
            c.stop(crash=True)
        else:
            c.rpc("cancel", id=run)
            c.status(run, "cancelled")
        after = alive(pid)
        wait_for(lambda: not alive(pid), timeout=5)
        latency = round(1000 * (CLOCK() - start), 2)
        if mode == "crash":
            c.boot()
            c.status(run, "interrupted")
        result[mode] = dict(alive_at_return=after, exit_observed_ms=latency,
                            remaining_scratch_dirs=len(list(c.tmp.glob("omni-*"))))
    c.stop()
    return result


def settlement(c):
    c.boot()
    run = c.rpc("start", **c.job("settle"))["id"]
    c.gate(run)
    with closing(sqlite3.connect(c.db)) as db:
        db.executescript("""
            CREATE TRIGGER audit_abort BEFORE UPDATE OF status ON runs
            WHEN NEW.status='cancelled'
            BEGIN SELECT RAISE(ABORT,'audit settlement fault'); END;
        """)
        c.rpc("cancel", id=run)
        wait_for(lambda: c.rpc("health")["running"] == 0)
        db.execute("DROP TRIGGER audit_abort")
    time.sleep(.5)
    state = c.rpc("run", id=run)["status"]
    job = c.job("retry")
    blocked = not c.accepted("start", **job)
    if blocked:
        check(c.rpc("projects")[0]["active_id"] == run, "unexpected start refusal")
    if not blocked:
        other = c.rpc("start", **job)["id"]
        c.rpc("cancel", id=other)
        c.status(other, "cancelled")
    c.stop()
    c.boot()
    after = c.rpc("run", id=run)["status"]
    new = c.rpc("start", **c.job("after"))["id"]
    c.rpc("cancel", id=new)
    c.status(new, "cancelled")
    c.stop()
    return dict(active=0, durable_status=state, project_blocked=blocked,
                after_restart=after, restart_unblocked=True)


def sample(c):
    pid = str(c.proc.pid)
    rss, cpu = subprocess.check_output(["/bin/ps", "-o", "rss=,time=", "-p", pid],
                                       text=True).split()
    minutes, seconds = cpu.split(":")
    files = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-p", pid, "-F", "f"],
                                    text=True).splitlines()
    return dict(rss_kib=int(rss), cpu_s=round(int(minutes)*60 + float(seconds), 2),
                fds=sum(line.startswith("f") and line[1:].isdigit() for line in files))


def stats(times):
    ordered = sorted(times)
    return dict(n=len(times), **{"p%d" % p: round(ordered[math.ceil(len(times)*p/100)-1], 3)
                                for p in (50, 95, 99, 100)})


def measure(fn, count=100):
    times = []
    for _ in range(count):
        start = CLOCK()
        fn()
        times.append(1000 * (CLOCK() - start))
        time.sleep(.004)
    return stats(times)


def churn(c):
    c.boot()
    job = c.job("race")
    run = single(race(lambda _: c.rpc("start", **job)))
    check(not c.accepted("start", **dict(job, goal="Changed")), "changed key accepted")
    check(not c.accepted("start", **c.job("locked")), "project lock")
    others = [c.rpc("start", **c.job("lock%d" % i, i))["id"] for i in range(1, 4)]
    check(c.rpc("health")["running"] == 4 and not c.accepted("stop"), "active stop")
    check(not c.accepted("start", **c.job("fifth", 4)), "capacity")
    check(c.rpc("start", **job) == dict(id=run, replayed=True), "replay at capacity")
    for other in others:
        c.rpc("cancel", id=other)
        c.status(other, "cancelled")
    c.gate(run)
    for _ in range(5):
        race(lambda _: c.rpc("pause", id=run))
        c.status(run, "paused")
        check(not c.accepted("approve_plan", id=run, version=1), "paused approval")
        race(lambda _: c.rpc("resume", id=run))
        c.gate(run)
    chat = dict(id=run, key="chat", text="What is the first task?")
    replies = race(lambda _: c.rpc("chat", **chat))
    check({r["message_id"] for r in replies} == {1}
          and sum(not r["replayed"] for r in replies) == 1, replies)
    second = dict(chat, key="lost", text="Which tests?")
    c.rpc("chat", discard="reply", **second)
    replay = c.rpc("chat", **second)
    check(replay["replayed"] and replay["message_id"] == 2, "lost response")
    already_saved = 0
    for i in range(12):
        msg = dict(chat, key="drop%d" % i, text="Check task %d" % i)
        c.rpc("chat", discard="immediate", **msg)
        time.sleep(.03)
        ack = c.rpc("chat", **msg)
        check(ack["message_id"] == i+3, "uncertain delivery duplicated")
        already_saved += int(ack["replayed"])

    def answered():
        items = c.rpc("conversation", id=run)["items"]
        return len(items) == 14 and all(i["state"] == "answered" for i in items)
    wait_for(answered)
    c.rpc("request_plan_change", id=run, version=1, note="Include regression checks")
    c.gate(run, version=2)
    check(not c.accepted("approve_plan", id=run, version=1), "stale approval")
    wins = race(lambda _: c.accepted("approve_plan", id=run, version=2))
    check(sum(wins) == 1, wins)
    c.status(run, "awaiting_human")
    events = c.events(run)
    check(events.count("plan_approved") == 1 and events.count("lead_answer") == 14 and
          events.count("lead_message") == 14, events)
    check(events.count("paused") == events.count("resumed") == 5, "duplicate pause")
    samples = [sample(c)]
    elapsed = []
    for batch in range(50):
        def cycle(i):
            job = c.job("cycle%d-%d" % (batch, i), (4*batch + i) % 20)
            start = CLOCK()
            result = c.rpc("start", **job)
            check(not result["replayed"], "unexpected replay")
            rid = result["id"]
            c.rpc("cancel", id=rid)
            c.status(rid, "cancelled")
            return (CLOCK() - start) * 1000

        elapsed.extend(race(cycle))
        if (batch+1) % 10 == 0:
            time.sleep(.06)
            samples.append(sample(c))
        time.sleep(.025)
    check(c.rpc("health")["running"] == 0 and c.events(run) == events, "stale active")
    check(not c.pids(), "provider invoked by rehearsal")
    c.stop()
    with closing(sqlite3.connect(c.db)) as db:
        counts = dict(db.execute("SELECT status,count(*) FROM runs GROUP BY status"))
    check(counts == {"cancelled": 203, "awaiting_human": 1}, counts)
    return dict(race_clients=4, pause_resume_pairs=5, approval_winners=sum(wins), chat_answers=14, capacity=4,
                immediate_disconnects=12, already_saved=already_saved,
                projects=20, terminal_counts=counts, cycle_ms=stats(elapsed),
                samples_every_40_runs=samples)


def db_check(path, version=3):
    with closing(sqlite3.connect(path)) as db:
        check(db.execute("PRAGMA user_version").fetchone() == (version,), "schema")
        check(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "integrity")
        check(not db.execute("PRAGMA foreign_key_check").fetchall(), "foreign keys")
        return [db.execute("SELECT count(*) FROM " + table).fetchone()[0]
                for table in ("runs", "events")]


def fingerprint(path):
    digest = hashlib.sha256()
    with closing(sqlite3.connect(path)) as db:
        for table in ("runs", "events"):
            for row in db.execute("SELECT * FROM " + table + " ORDER BY 1"):
                digest.update(json.dumps(row).encode())
    return digest.digest()


def backup(source, target):
    check(source.is_file() and not target.exists(), "expected new backup")
    with closing(sqlite3.connect(source)) as src, closing(sqlite3.connect(target)) as dst:
        src.backup(dst)


def seed(c, n):
    jobs = [c.job("seed", i) for i in range(100)]
    with closing(sqlite3.connect(c.db)) as db:
        db.executescript(Path("tests/fixtures/v2.sql").read_text())
        with db:
            for i in range(n):
                job = dict(jobs[i % 100], key="run%d" % i)
                db.execute("""INSERT INTO runs(key,project,job,status,phase,finished)
                    VALUES(?,?,?,'cancelled','plan',unixepoch())""",
                           (job["key"], job["project"], json.dumps(job)))
            db.execute("""INSERT INTO events(run_id,phase,agent,kind,message)
                       SELECT id,'think','Core','started','start' FROM runs""")
            db.executemany("""INSERT INTO events(run_id,phase,agent,kind,message)
                           VALUES(1,'plan','Core',?,'audit')""", [("paused",), ("resumed",)]*1000)
            for kind in ("cancelling", "cancelled"):
                db.execute("""INSERT INTO events(run_id,phase,agent,kind,message)
                           SELECT id,'plan','Core',?,? FROM runs""", (kind, kind))
    return jobs[0]["project"]


def history(c, n):
    project = seed(c, n)
    expected = [n, n*3 + 2000]
    check(db_check(c.db, 2) == expected, "seed")
    original = fingerprint(c.db)
    result = dict(runs=n, projects=100, events=expected[1], migration_to_health_ms=c.boot())
    check(c.rpc("health")["running"] == 0, "unexpected active")
    result["before"] = sample(c)
    result["serial_ms"] = {
        "health": measure(lambda: c.rpc("health")),
        "history": measure(lambda: c.rpc("history")),
        "filtered": measure(lambda: c.rpc("history", project=project)),
        "projects": measure(lambda: c.rpc("projects")),
    }
    calls = dict(projects={}, history={"project": project}, health={}, snapshot={"id": n})
    names = list(calls)

    def reader(index):
        method = names[index]
        return measure(lambda: c.rpc(method, **calls[method]))

    result["concurrent_ms"] = dict(zip(names, race(reader)))
    result["after"] = sample(c)
    cursor = n+1
    pages = 0
    while cursor > 1:
        rows = c.rpc("history", before=cursor)
        check([r["id"] for r in rows] == list(range(cursor-1, max(0, cursor-51), -1)), "history")
        cursor = rows[-1]["id"]
        pages += 1
        time.sleep(.003)
    check(not c.rpc("history", before=1), "end cursor")
    result["history_pages"] = pages
    groups = c.rpc("projects")
    groups += c.rpc("projects", before=groups[-1]["last_id"])
    check(len({r["project"] for r in groups}) == 100 and
          all(r["run_count"] == n//100 for r in groups), "project pagination")
    start = CLOCK()
    check(len(c.events(1)) == 2003, "lost events")
    result["events_replay_ms"] = round(1000 * (CLOCK()-start), 2)
    through = c.rpc("snapshot", id=1)["through_seq"]
    after = 0
    seqs = []
    times = []
    while after < through:
        start = CLOCK()
        page = c.rpc("timeline", id=1, through=through, after=after)
        times.append(1000 * (CLOCK() - start))
        check(after < page["next_after"] <= through, "timeline cursor")
        after = page["next_after"]
        seqs.extend(i["seq"] for i in page["items"])
    check(len(seqs) == 2003 and sorted(set(seqs)) == seqs, "timeline replay")
    result["timeline_ms"] = dict(first=round(times[0], 3), total=round(sum(times), 3),
                                 **stats(times))
    c.stop()
    check(db_check(c.db) == expected and fingerprint(c.db) == original, "migration drift")
    if n == 10000:
        c.boot()
        note = dict(project=project, key="saved", body="Keep fixtures local")
        receipt = c.rpc("save_note", **note)
        c.stop(crash=True)
        c.boot()
        check(c.rpc("save_note", **note) == dict(receipt, replayed=True), "lost WAL receipt")
        c.stop()
        saved = c.home / "backup"
        backup(c.db, saved)
        check(db_check(saved) == expected, "backup")
        c.state = c.home / "restored"
        c.state.mkdir(mode=0o700)
        c.env["OMNI_NATIVE_HOME"] = str(c.state)
        c.db = c.state / "core.sqlite3"
        backup(saved, c.db)
        c.boot()
        check(c.rpc("save_note", **note) == dict(receipt, replayed=True), "lost restore receipt")
        items = c.rpc("memory", project=project)["items"]
        check(len(items) == 1 and items[0]["digest"] == receipt["digest"], "restored note")
        c.stop()
        check(fingerprint(c.db) == original, "restore drift")
        result.update(wal_receipt_replayed=True, restored_note_count=len(items),
                      restored_runs_and_events_match=True)
    return result


def contention(c):
    c.boot()
    job = c.job("exclusive")
    with closing(sqlite3.connect(c.db)) as db, ThreadPoolExecutor(max_workers=2) as pool:
        db.execute("BEGIN IMMEDIATE")
        writer = pool.submit(c.rpc, "start", **job)
        time.sleep(.05)

        def health_delay():
            start = CLOCK()
            c.rpc("health")
            return round(1000 * (CLOCK()-start), 2)

        reader = pool.submit(health_delay)
        time.sleep(.30)
        pending = not reader.done()
        db.rollback()
        delay = reader.result(timeout=7)
        run = writer.result(timeout=7)["id"]
    c.rpc("cancel", id=run)
    c.status(run, "cancelled")
    c.stop()
    return dict(health_pending_after_300ms=pending, observed_completion_ms=delay)


def corrupt(c):
    original = b"invalid synthetic journal" * 100
    c.db.write_bytes(original)
    c.launch()
    check(c.proc.wait(timeout=5) > 0, "invalid journal accepted")
    c.proc = None
    check(c.db.read_bytes() == original and not (c.state / "core.sock").exists(),
          "invalid journal modified")
    return dict(refused=True, unchanged=True)


def unsupported(c):
    with closing(sqlite3.connect(c.db)) as db:
        db.execute("PRAGMA user_version=4")
    original = c.db.read_bytes()
    c.launch()
    check(c.proc.wait(timeout=5) > 0, "future schema accepted")
    c.proc = None
    check(c.db.read_bytes() == original and not (c.state / "core.sock").exists(),
          "future state changed")
    return dict(refused=True, unchanged=True)


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sha256", required=True, help="Expected release binary digest")
    args = parser.parse_args()
    check(platform.system() == "Darwin" and os.geteuid() != 0, "use unprivileged macOS")
    os.umask(0o077)
    os.nice(12)
    report = dict(sha256=args.sha256, arch=platform.machine(), macos=platform.mac_ver()[0],
                  python=platform.python_version(), seed_sqlite=sqlite3.sqlite_version)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="omni-audit-") as tmp:
        root = Path(tmp)
        exe = root / "core"
        shutil.copyfile(BINARY, exe)
        check(hashlib.sha256(exe.read_bytes()).hexdigest() == args.sha256, "release changed")
        exe.chmod(0o500)
        image = fixture(root)
        cases = dict(churn=churn, recovery=recovery, worker_exit=worker_exit,
                     settlement=settlement, contention=contention,
                     small=lambda c: history(c, 100), large=lambda c: history(c, 10000),
                     future=unsupported, corrupt=corrupt)
        for name, fn in cases.items():
            print("Running", name, file=sys.stderr, flush=True)
            c = Core(root, name, image)
            try:
                report[name] = fn(c)
            finally:
                c.cleanup()
            if name not in ("future", "corrupt"):
                db_check(c.db)
                check(not (c.state / "core.sock").exists(), "socket not removed")
                report["core"] = c.version
            time.sleep(.25)
    check(not root.exists(), "private directory still present")
    report["cleanup"] = True
    report["audit_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    findings = []
    for mode, sample_result in report["worker_exit"].items():
        if sample_result["alive_at_return"] or sample_result["remaining_scratch_dirs"]:
            findings.append("worker_cleanup_" + mode)
    if report["settlement"]["project_blocked"]:
        findings.append("blocked_project_after_failed_settlement")
    if report["contention"]["health_pending_after_300ms"]:
        findings.append("health_blocked_by_writer")
    report["findings"] = findings
    print(json.dumps(report, indent=2, sort_keys=True))
    return 1 if findings else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        import traceback
        traceback.print_exc()
        raise SystemExit(2)

