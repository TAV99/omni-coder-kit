-- Disposable pre-memory journal. Jobs and canonical paths are supplied by the test.
PRAGMA user_version=2;
CREATE TABLE teams(name TEXT PRIMARY KEY, team TEXT NOT NULL);
CREATE TABLE runs(
    id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, project TEXT NOT NULL, job TEXT NOT NULL,
    status TEXT NOT NULL, phase TEXT NOT NULL, output TEXT, error TEXT,
    started INTEGER NOT NULL DEFAULT(unixepoch()), finished INTEGER, parent INTEGER REFERENCES runs(id)
);
CREATE TABLE events(
    seq INTEGER PRIMARY KEY, run_id INTEGER NOT NULL REFERENCES runs(id), phase TEXT NOT NULL,
    agent TEXT NOT NULL, message TEXT NOT NULL, at INTEGER NOT NULL DEFAULT(unixepoch()),
    kind TEXT NOT NULL DEFAULT 'activity'
);
CREATE UNIQUE INDEX active_project ON runs(project) WHERE status IN ('running','paused','cancelling');
