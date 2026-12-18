//! Private pending bytes and their bounded public receipt commit in one WAL transaction.
use crate::{
    store::{Job, MAX_EVENT_BYTES},
    workspace::hash,
};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Value, json};

const MAX_PAYLOAD: usize = 6 * super::TOTAL_BYTES + 1024 * 1024;
const INVALID: &str = "Missing or invalid worker artifact";

pub(crate) fn enabled(job: &Job) -> bool {
    job.execution_policy
        .as_ref()
        .is_some_and(|p| p.worker_artifacts)
}

pub(crate) fn migrate(tx: &Transaction<'_>) -> Result<()> {
    // Additive to v3. Never delete a body referenced by a retained event.
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS worker_artifacts(
        seq INTEGER PRIMARY KEY REFERENCES events(seq) ON DELETE CASCADE,
        binding TEXT NOT NULL, payload BLOB NOT NULL);
        DELETE FROM worker_artifacts WHERE NOT EXISTS
          (SELECT 1 FROM events WHERE events.seq=worker_artifacts.seq);",
    )?;
    Ok(())
}

pub(crate) fn receipt(text: &str) -> Value {
    json!({"artifact":{"sha256":hash(text),"bytes":text.len()}})
}

fn binding(
    seq: i64,
    run: i64,
    phase: &str,
    agent: &str,
    kind: &str,
    header: &str,
) -> Result<String> {
    Ok(hash(serde_json::to_vec(&(
        "worker-artifact-v1",
        seq,
        run,
        phase,
        agent,
        kind,
        header,
    ))?))
}

pub(crate) fn publish(
    tx: &Transaction<'_>,
    id: i64,
    phase: &str,
    agent: &str,
    kind: &str,
    message: &str,
) -> Result<()> {
    let external=matches!(kind,"task_completed"|"proposal") && tx.query_row(
        "SELECT coalesce(json_extract(job,'$.execution_policy.worker_artifacts'),0) FROM runs WHERE id=?1",
        [id],|r|r.get::<_,bool>(0))?;
    let mut payload = None;
    let header;
    let message = if external {
        let (mut metadata, body) = if kind == "task_completed" {
            let mut event: Value = serde_json::from_str(message)?;
            let checkpoint = event
                .as_object_mut()
                .and_then(|m| m.remove("checkpoint"))
                .context(INVALID)?;
            (event, checkpoint.to_string())
        } else {
            (json!({}), message.to_owned())
        };
        ensure!(body.len() <= MAX_PAYLOAD, "Oversized worker artifact");
        metadata["artifact"] = receipt(&body)["artifact"].take();
        payload = Some(body);
        header = metadata.to_string();
        &header
    } else {
        message
    };
    ensure!(message.len() <= MAX_EVENT_BYTES, "Event too large");
    tx.execute(
        "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,?3,?4,?5)",
        params![id, phase, agent, kind, message],
    )?;
    if let Some(body) = payload {
        let seq = tx.last_insert_rowid();
        let digest = binding(seq, id, phase, agent, kind, message)?;
        tx.execute(
            "INSERT INTO worker_artifacts(seq,binding,payload) VALUES(?1,?2,?3)",
            params![seq, digest, body.as_bytes()],
        )?;
    }
    Ok(())
}

// The digest binds the journal coordinates and complete receipt, including the
// byte hash, grants, resulting file hashes and the task's isolation evidence.
pub(crate) fn load(db: &Connection, seq: i64, header: &str, recovering: bool) -> Result<String> {
    let mut event: Value = serde_json::from_str(header)?;
    ensure!(event.get("checkpoint").is_none(), INVALID);
    let row = db
        .query_row(
            "SELECT e.run_id,e.phase,e.agent,e.kind,a.binding,a.payload
        FROM worker_artifacts a JOIN events e ON e.seq=a.seq
        WHERE a.seq=?1 AND e.message=?2 AND length(a.payload)<=?3 AND typeof(a.payload)='blob'",
            params![seq, header, MAX_PAYLOAD as i64],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, Vec<u8>>(5)?,
                ))
            },
        )
        .optional()?;
    if let Some((id, phase, agent, kind, digest, bytes)) = row
        && binding(seq, id, &phase, &agent, &kind, header)? == digest
        && let Ok(body) = String::from_utf8(bytes)
        && receipt(&body)["artifact"] == event["artifact"]
    {
        if kind == "proposal" {
            return Ok(body);
        }
        ensure!(kind == "task_completed", INVALID);
        event["checkpoint"] = serde_json::from_str(&body)?;
        return Ok(event.to_string());
    }
    // Only recovery may replay a missing submission as historical progress.
    // No candidate is installed and its descendants must run again.
    ensure!(recovering, INVALID);
    event["artifact"] = Value::Null;
    Ok(event.to_string())
}
