//! Project-scoped, explicitly reviewed notes. Receipts never contain note text.
use super::*;
use crate::memory::{Note, Selection, Source};
use crate::workspace::hash;
use std::os::unix::fs::MetadataExt;

pub(super) fn migrate(tx: &Connection) -> Result<()> {
    tx.execute_batch("
        CREATE TABLE memory_projects(project TEXT PRIMARY KEY, identity TEXT NOT NULL);
        CREATE TABLE project_notes(
            id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL REFERENCES memory_projects(project),
            version INTEGER NOT NULL CHECK(version>0), body TEXT NOT NULL, digest TEXT NOT NULL,
            origin_run INTEGER REFERENCES runs(id), updated_at INTEGER NOT NULL);
        CREATE INDEX notes_by_project ON project_notes(project,id);
        CREATE TABLE note_receipts(
            project TEXT NOT NULL REFERENCES memory_projects(project), key_digest TEXT NOT NULL,
            request_digest TEXT NOT NULL, note_id INTEGER NOT NULL, result_version INTEGER NOT NULL,
            result_digest TEXT, operation TEXT NOT NULL, PRIMARY KEY(project,key_digest));")?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    project: String,
    before: Option<i64>,
    limit: Option<usize>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Save {
    project: String,
    key: String,
    body: String,
    origin_run: Option<i64>,
    id: Option<i64>,
    version: Option<i64>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Forget {
    project: String,
    key: String,
    id: i64,
    version: i64,
}

pub(crate) enum Mutation {
    Save(Save),
    Forget(Forget),
}

// A replacement directory at a previously registered path must not inherit its notes.
pub(super) fn project_identity(db: &Connection, project: &str) -> Result<String> {
    let path = Path::new(project);
    ensure!(
        path.is_absolute() && path.canonicalize()?.as_os_str() == path.as_os_str(),
        "Expected a canonical project path"
    );
    let metadata = path.metadata()?;
    ensure!(metadata.is_dir(), "Expected a project directory");
    let identity = format!("{}:{}", metadata.dev(), metadata.ino());
    let saved: Option<String> = db
        .query_row(
            "SELECT identity FROM memory_projects WHERE project=?1",
            [project],
            |r| r.get(0),
        )
        .optional()?;
    ensure!(
        saved.is_none_or(|s| s == identity),
        "Project directory changed"
    );
    Ok(identity)
}

fn validate_body(body: &str) -> Result<()> {
    ensure!(
        !body.trim().is_empty() && body.len() <= 2048 && !body.contains('\0'),
        "Note must contain 1–2048 UTF-8 bytes"
    );
    crate::context::check_text(body)
}

impl Store {
    pub fn memory(&self, q: Query) -> Result<Value> {
        let limit = q.limit.unwrap_or(16);
        let before = q.before.unwrap_or(i64::MAX);
        ensure!(
            before > 0 && (1..=32).contains(&limit),
            "Invalid note cursor or limit"
        );
        project_identity(&self.0, &q.project)?;
        let mut stmt = self.0.prepare(
            "SELECT id,version,body,digest,origin_run,updated_at FROM project_notes
            WHERE project=?1 AND id<?2 ORDER BY id DESC LIMIT ?3",
        )?;
        let mut items=stmt.query_map((&q.project,before,limit as i64+1),|r|Ok(json!({
            "id":r.get::<_,i64>(0)?,"version":r.get::<_,i64>(1)?,"body":r.get::<_,String>(2)?,
            "digest":r.get::<_,String>(3)?,"origin_run":r.get::<_,Option<i64>>(4)?,"updated_at":r.get::<_,i64>(5)?
        })))?.collect::<rusqlite::Result<Vec<_>>>()?;
        let more = items.len() > limit;
        items.truncate(limit);
        let next = items.last().filter(|_| more).map(|v| &v["id"]);
        Ok(json!({"project":q.project,"items":items,"has_more":more,"next_before":next}))
    }

    pub fn mutate_note(&mut self, change: Mutation) -> Result<Value> {
        let (project, key, op, raw) = match &change {
            Mutation::Save(q) => (&q.project, &q.key, "save", serde_json::to_vec(q)?),
            Mutation::Forget(q) => (&q.project, &q.key, "forget", serde_json::to_vec(q)?),
        };
        ensure!(label(key), "Invalid note key");
        crate::context::check_text(key)?;
        let key = hash(key);
        let digest = hash(serde_json::to_vec(&(op, hash(raw)))?);
        let tx = self.0.transaction()?;
        let identity = project_identity(&tx, project)?;
        let receipt = |id: i64, version: i64, result: Option<String>, replayed: bool| {
            json!({
                "id":id,"version":version,"digest":result,"operation":op,"replayed":replayed
            })
        };
        let saved = tx
            .query_row(
                "SELECT request_digest,note_id,result_version,result_digest FROM note_receipts
            WHERE project=?1 AND key_digest=?2",
                (project, &key),
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, Option<String>>(3)?,
                    ))
                },
            )
            .optional()?;
        if let Some((prior, id, version, result)) = saved {
            ensure!(
                prior == digest,
                "Note key already used for a different request"
            );
            return Ok(receipt(id, version, result, true));
        }
        tx.execute(
            "INSERT OR IGNORE INTO memory_projects VALUES(?1,?2)",
            (project, identity),
        )?;
        let (id, version, result) = match &change {
            Mutation::Save(q) => {
                validate_body(&q.body)?;
                if let Some(run) = q.origin_run {
                    ensure!(
                        tx.prepare("SELECT 1 FROM runs WHERE id=?1 AND project=?2")?
                            .exists((run, project))?,
                        "Invalid project origin"
                    );
                }
                let body_digest = hash(&q.body);
                let (id, version) = match (q.id, q.version) {
                    (None, None) => {
                        tx.execute("INSERT INTO project_notes(project,version,body,digest,origin_run,updated_at)
                        VALUES(?1,1,?2,?3,?4,unixepoch())",(project,&q.body,&body_digest,q.origin_run))?;
                        (tx.last_insert_rowid(), 1)
                    }
                    (Some(id), Some(version)) => {
                        ensure!(tx.execute("UPDATE project_notes SET body=?4,digest=?5,origin_run=?6,
                            version=version+1,updated_at=unixepoch() WHERE id=?1 AND project=?2 AND version=?3",
                            (id,project,version,&q.body,&body_digest,q.origin_run))?==1,"Stale or unknown note");
                        (id, version + 1)
                    }
                    _ => anyhow::bail!("Provide note ID and version together"),
                };
                (id, version, Some(body_digest))
            }
            Mutation::Forget(q) => {
                ensure!(
                    tx.execute(
                        "DELETE FROM project_notes WHERE id=?1 AND project=?2 AND version=?3",
                        (q.id, project, q.version)
                    )? == 1,
                    "Stale or unknown note"
                );
                (q.id, q.version, None)
            }
        };
        tx.execute("INSERT INTO note_receipts(project,key_digest,request_digest,note_id,result_version,result_digest,operation)
            VALUES(?1,?2,?3,?4,?5,?6,?7)",(project,key,digest,id,version,&result,op))?;
        tx.commit()?;
        Ok(receipt(id, version, result, false))
    }
}

pub(crate) fn read_selection(source: Source<'_>) -> Result<Vec<Note>> {
    let mut db = Connection::open_with_flags(
        source.home.join("core.sqlite3"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    let tx = db.transaction()?;
    resolve(&tx, source.project, source.selections)
}

pub(super) fn resolve(db: &Connection, project: &Path, refs: &[Selection]) -> Result<Vec<Note>> {
    if refs.is_empty() {
        return Ok(vec![]);
    }
    ensure!(refs.len() <= 8, "Select at most eight notes");
    let project = project.to_str().context("Expected UTF-8 project path")?;
    project_identity(db, project)?;
    let mut seen = std::collections::HashSet::new();
    let mut stmt = db.prepare(
        "SELECT body FROM project_notes WHERE project=?1 AND id=?2 AND version=?3 AND digest=?4",
    )?;
    refs.iter()
        .map(|n| {
            ensure!(seen.insert(n.id), "Duplicate note selection");
            let body: String = stmt
                .query_row((project, n.id, n.version, &n.digest), |r| r.get(0))
                .optional()?
                .context("Unknown or stale note selection")?;
            validate_body(&body)?;
            ensure!(hash(&body) == n.digest, "Invalid note digest");
            Ok((n.clone(), body))
        })
        .collect()
}

impl Store {
    pub fn context_budget(&self, id: i64) -> Result<Value> {
        let run = self.run(id)?;
        let last:Option<(String,String,i64)>=self.0.query_row(
            "SELECT phase,message,seq FROM events WHERE run_id=?1 AND agent='Core' AND kind='context_budget' ORDER BY seq DESC LIMIT 1",
            [id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let mut view = if let Some((phase, message, seq)) = last {
            let mut v: Value = serde_json::from_str(&message)?;
            v["phase"] = json!(phase);
            v["seq"] = json!(seq);
            v
        } else {
            json!({"status":"unavailable"})
        };
        view["id"] = json!(id);
        view["lead_notes"] = run.get("lead_notes").cloned().unwrap_or_else(|| json!([]));
        Ok(view)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn version(db: &Connection) -> i64 {
        db.pragma_query_value(None, "user_version", |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn p14_memory_migration() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let home = tmp.path();
        let file = home.join("core.sqlite3");
        let db = Connection::open(&file)?;
        db.execute_batch("CREATE TABLE teams(name TEXT PRIMARY KEY, team TEXT NOT NULL);
            CREATE TABLE runs(id INTEGER PRIMARY KEY,key TEXT UNIQUE,project TEXT,job TEXT,parent INTEGER,status TEXT,phase TEXT,output TEXT,error TEXT,started INTEGER,finished INTEGER);
            CREATE TABLE events(seq INTEGER PRIMARY KEY,run_id INTEGER REFERENCES runs(id),phase TEXT,agent TEXT,message TEXT,at INTEGER,kind TEXT);
            CREATE UNIQUE INDEX active_project ON runs(project) WHERE status IN ('running','paused','cancelling');
            INSERT INTO teams VALUES('Saved','[]');
            INSERT INTO runs(id,key,project,job,status,phase,output) VALUES
            (1,'old','/demo','{\"key\":\"old\"}','awaiting_human','accept','unchanged'),
            (2,'pending','/demo','{}','running','plan',NULL);
            INSERT INTO events VALUES(1,1,'test','Core','{\"digest\":\"prior\"}',1,'tests_passed');
            PRAGMA user_version=2;")?;
        let backup = tempfile::tempdir()?;
        db.execute(
            "VACUUM INTO ?1",
            [backup.path().join("core.sqlite3").to_str().unwrap()],
        )?;
        // Force a failure part way through DDL. Nothing should be committed.
        db.execute_batch("CREATE TABLE note_receipts(x INTEGER)")?;
        assert!(Store::open(home).is_err());
        assert_eq!(version(&db), 2);
        assert!(db.prepare("SELECT * FROM project_notes").is_err());
        assert_eq!(
            db.query_row("SELECT status FROM runs WHERE id=2", [], |r| r
                .get::<_, String>(0))?,
            "running"
        );
        db.execute_batch("DROP TABLE note_receipts")?;
        drop(db);
        for folder in [home, backup.path()] {
            for _ in 0..2 {
                let Store(db) = Store::open(folder)?;
                assert_eq!(version(&db), 3);
                for sql in [
                    "SELECT count(*) FROM teams WHERE name='Saved' AND team='[]'",
                    "SELECT count(*) FROM runs WHERE job='{\"key\":\"old\"}' AND output='unchanged'",
                    "SELECT count(*) FROM events WHERE run_id=1 AND message='{\"digest\":\"prior\"}'",
                    "SELECT count(*) FROM events WHERE run_id=2 AND kind='interrupted'",
                ] {
                    assert_eq!(db.query_row(sql, [], |r| r.get::<_, i64>(0))?, 1);
                }
                assert_eq!(
                    db.query_row("SELECT count(*) FROM pragma_foreign_key_check", [], |r| r
                        .get::<_, i64>(
                        0
                    ))?,
                    0
                );
                assert_eq!(
                    db.query_row("SELECT count(*) FROM project_notes", [], |r| r
                        .get::<_, i64>(0))?,
                    0
                );
            }
        }
        let fresh = tempfile::tempdir()?;
        let Store(db) = Store::open(fresh.path())?;
        assert_eq!(version(&db), 3);
        db.pragma_update(None, "user_version", 4)?;
        assert!(Store::open(fresh.path()).is_err());
        assert_eq!(version(&db), 4);
        Ok(())
    }
}
