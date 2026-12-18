"""Check W7 retention and restore through a disposable service and a stopped backup."""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3

import audit
import release as r
import restore


def journal(path):
    """Check every body against its event while the service is stopped."""
    r.require(r.schema(path) == 3)
    receipts = []
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        for seq, kind, message, binding, payload in db.execute("""
            SELECT e.seq, e.kind, e.message, a.binding, a.payload FROM events e
            LEFT JOIN worker_artifacts a ON a.seq=e.seq
            WHERE e.kind IN ('task_completed','proposal') ORDER BY e.seq"""):
            r.require(isinstance(payload, bytes) and "PRIVATE_PADDING" not in message)
            receipt = json.loads(message)["artifact"]
            r.require(receipt["bytes"] == len(payload) and len(payload) > 200_000)
            r.require(receipt["sha256"] == hashlib.sha256(payload).hexdigest())
            receipts.append((seq, kind, binding, receipt["sha256"], len(payload)))
        r.require(len(receipts) == db.execute("SELECT count(*) FROM worker_artifacts").fetchone()[0])
        for kind in ("task_completed", "proposal"):
            r.require(sum(row[1] == kind for row in receipts) == 4)
    return receipts


def space(db):
    wal = Path(str(db) + "-wal")
    return dict(db_bytes=db.stat().st_size, wal_bytes=wal.stat().st_size if wal.exists() else 0)


def drill(root, image):
    project = root / "large"
    project.mkdir(mode=0o700)
    sources = dict(audit.SOURCES)
    for name in ("a.js", "b.js"):
        sources[name] += "\n//PRIVATE_PADDING" + "đ" * 110000 + "\n"
    for name, text in sources.items():
        (project / name).write_text(text)
    policy = json.loads((r.ROOT / "examples/coordinate/worker-artifacts.json").read_text())
    backup = root / "artifacts.sqlite3"
    with r.service(root, "artifacts", image) as core:
        core.boot()
        sizes = [space(core.db)]
        runs = []
        for key in ("rejected", "pending"):
            job = core.job(key, goal="w5-w7-large")
            job.update(project=str(project), execution_policy=policy)
            run = core.rpc("start", **job)["id"]
            core.approve(run)
            core.status(run, "awaiting_human")
            digest = core.rpc("changes", id=run)["digest"]
            if key == "rejected":
                core.rpc("decide_candidate", id=run, digest=digest, accept=False)
                core.status(run, "rejected")
            runs.append(run)
            sizes.append(space(core.db))
        core.stop()
        rows = journal(core.db)
        original = r.sha(core.db)
        restore.backup(core.db, backup)
        pinned = r.sha(backup)
        r.require(journal(backup) == rows)
        with r.service(root, "restored", image) as copy:
            restore.backup(backup, copy.db)
            copy.boot()
            r.require(copy.rpc("ship", id=runs[0])["state"] == "rejected")
            r.require(copy.rpc("ship", id=runs[1])["state"] == "pending_decision")
            r.require(copy.rpc("changes", id=runs[1])["digest"] == digest)
            r.require(copy.rpc("start", **job) == dict(id=runs[1], replayed=True))
            r.require(not copy.pids() and len(copy.rpc("history")) == 2)
            copy.stop()
            r.require(journal(copy.db) == rows)
        r.require(r.sha(backup) == pinned and r.sha(core.db) == original)
    r.require({p.name: p.read_text() for p in project.iterdir()} == sources)
    return dict(existing_editor_bytes=sum(len(sources[n].encode()) for n in ("a.js", "b.js")),
                runs=2, retained=len(rows), private_bytes=sum(row[-1] for row in rows),
                live_samples=sizes, stopped_bytes=backup.stat().st_size,
                rejected_preserved=True, pending_preserved=True, replay_without_calls=True)
