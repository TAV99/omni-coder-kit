"""Synthetic rollback only. Never accept a user journal or a service path."""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import resource
import signal
import sqlite3
import subprocess

import audit
from release import require, schema, service, sha

TABLES = ("runs", "events", "teams", "project_notes", "note_receipts", "memory_projects")
CHECKS = {"backup_integrity", "source_unchanged", "receipt_replay", "failed_migration",
          "future_refused", "corrupt_refused", "limited_write_refused", "rollback_matches"}


def rows(path, tables=TABLES):
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        return {table: db.execute("SELECT * FROM " + table + " ORDER BY rowid").fetchall()
                for table in tables}


def backup(source, target):
    before = sha(source)
    version = schema(source)
    require(not target.exists())
    with closing(sqlite3.connect(source.as_uri() + "?mode=ro&immutable=1", uri=True)) as src:
        with closing(sqlite3.connect(target)) as dst:
            src.backup(dst)
    require(sha(source) == before and schema(target) == version)
    require(rows(source) == rows(target))


def seed(core):
    core.boot()
    first = core.job("message")
    core.rpc("save_team", name="Fixture", team=first["team"])
    run = core.rpc("start", **first)["id"]
    core.gate(run)
    msg = dict(id=run, key="request", text="PRIVATE_FIXTURE_MARKER")
    receipt = core.rpc("chat", **msg)
    audit.wait_for(lambda: core.rpc("conversation", id=run)["items"][0]["state"] == "answered")
    core.rpc("cancel", id=run)
    core.status(run, "cancelled")
    note = dict(project=first["project"], key="note", body="Keep this note in project A.")
    saved = core.rpc("save_note", **note)
    job = core.job("review", project=1, goal="sum")
    other = core.rpc("start", **job)["id"]
    core.approve(other)
    core.status(other, "awaiting_human")
    return first, msg, receipt, note, saved, job, other


def inspect(core, data):
    first, msg, receipt, note, saved, job, other = data
    require(core.rpc("health")["running"] == 0)
    require(core.rpc("team", name="Fixture") == first["team"])
    require(core.rpc("chat", **msg) == dict(receipt, replayed=True))
    require(core.rpc("save_note", **note) == dict(saved, replayed=True))
    require(core.rpc("memory", project=job["project"])["items"] == [])
    require(core.rpc("start", **job) == dict(id=other, replayed=True))
    conversation = core.rpc("conversation", id=msg["id"])
    require(len(conversation["items"]) == 1 and conversation["items"][0]["answer"])
    notes = core.rpc("memory", project=first["project"])["items"]
    require(len(notes) == 1 and notes[0]["digest"] == saved["digest"])
    events = core.events(other)
    require(events.count("tests_passed") == events.count("review_approved") == 1)
    ship = core.rpc("ship", id=other)
    require(ship["state"] == "pending_decision" and not ship["can_export"])
    require(ship["digest"] == core.rpc("changes", id=other)["digest"])
    # Compare full local observations. No journal rows or messages go in reports.
    view = [core.rpc("history"), core.rpc("snapshot", id=other), conversation, notes,
            ship, core.rpc("changes", id=other)["digest"]]
    return hashlib.sha256(json.dumps(view, sort_keys=True).encode()).digest()


def cap_writes():
    # Apply a per-process file limit only to a disposable migration subprocess.
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (1024, 1024))


def reject(core, expected, limited=False):
    require(not (core.state / "core.sock").exists())
    proc = subprocess.run([core.exe, "serve"], cwd=core.home, env=core.env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE, timeout=6, start_new_session=True,
                          preexec_fn=cap_writes if limited else None)
    require(proc.returncode > 0 and expected in proc.stderr.lower())
    require(not (core.state / "core.sock").exists())


def migrations(root, image, private):
    for case in ("upgrade", "failure", "limited"):
        with service(root, case, image) as core:
            with closing(sqlite3.connect(core.db)) as db:
                db.executescript(Path("tests/fixtures/v2.sql").read_text())
                job = core.job("old")
                db.execute("""INSERT INTO runs(key,project,job,status,phase,finished)
                           VALUES(?,?,?,'cancelled','plan',unixepoch())""",
                           (job["key"], job["project"], json.dumps(job)))
                db.execute("""INSERT INTO events(run_id,phase,agent,kind,message)
                           VALUES(1,'plan','Core','cancelled','old')""")
                if case == "failure":
                    db.execute("CREATE TABLE note_receipts(existing TEXT)")
                db.commit()
            before = rows(core.db, TABLES[:3])
            start = schema(core.db)
            require(start == 2)
            if case == "upgrade":
                core.boot()
                require(core.rpc("history")[0]["id"] == 1)
                core.stop()
                require(schema(core.db) == 3)
            else:
                reject(core, b"already exists" if case == "failure" else b"disk",
                       limited=case == "limited")
                # Reopen with SQLite to replay any surviving rollback journal.
                with closing(sqlite3.connect(core.db)) as db:
                    require(db.execute("PRAGMA user_version").fetchone() == (start,))
                    require(not db.execute("SELECT name FROM sqlite_master WHERE name IN "
                                           "('project_notes','memory_projects')").fetchall())
                require(schema(core.db) == start)
                if case == "failure":
                    # Preserve only the synthetic, failed copy for local inspection.
                    with closing(sqlite3.connect(core.db)) as src, \
                            closing(sqlite3.connect(private / "failed.sqlite3")) as dest:
                        src.backup(dest)
            require(rows(core.db, TABLES[:3]) == before)
    return start


def drill(root, image, private):
    private.mkdir(mode=0o700)
    saved = private / "original.sqlite3"
    with service(root, "old", image) as old:
        old.exe = root / "prior"
        data = seed(old)
        expected = inspect(old, data)
        old.stop()
        prior_schema = schema(old.db)
        original = sha(old.db)
        backup(old.db, saved)
        pinned = sha(saved)
        records = rows(saved)
        require(len(records["runs"]) == 2 and records["note_receipts"])
        with service(root, "new", image) as current:
            backup(saved, current.db)
            for _ in range(2):
                current.boot()
                require(inspect(current, data) == expected)
                current.stop()
            observed = schema(current.db)
            require(prior_schema == observed == 3 and rows(current.db) == records)
        with service(root, "future", image) as future:
            backup(saved, future.db)
            with closing(sqlite3.connect(future.db)) as db:
                db.execute(f"PRAGMA user_version={observed+1}")
            before = sha(future.db)
            reject(future, b"unsupported database version")
            require(sha(future.db) == before)
        with service(root, "corrupt", image) as bad:
            bad.db.write_bytes(saved.read_bytes()[:128])
            try:
                schema(bad.db)
            except sqlite3.DatabaseError:
                pass
            else:
                raise ValueError("corrupt backup accepted")
            reject(bad, b"malformed")
        start = migrations(root, image, private)
        with service(root, "rollback", image) as restored:
            restored.exe = root / "prior"
            require(sha(saved) == pinned and schema(saved) == prior_schema)
            backup(saved, restored.db)
            restored.boot()
            require(inspect(restored, data) == expected)
            restored.stop()
            require(schema(restored.db) == prior_schema and rows(restored.db) == records)
        require(sha(old.db) == original and sha(saved) == pinned and rows(old.db) == records)
        return dict(core=current.version, protocol=current.protocol, schema=observed,
                    old_schema=prior_schema, migration_from=start,
                    runs=len(records["runs"]), events=len(records["events"]),
                    restore_drill="passed", **dict.fromkeys(CHECKS, True))
