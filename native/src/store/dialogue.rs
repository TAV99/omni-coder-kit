//! Private worker dialogue and durable receipts. Only live turns can accept a new answer.
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    id: i64,
    task_id: Option<String>,
    through: Option<i64>,
}
impl Store {
    pub fn worker_dialogue(&self, q: Query) -> Result<Value> {
        let upper: i64 = self
            .0
            .query_row(
                "SELECT (SELECT max(seq) FROM events WHERE run_id=runs.id) FROM runs WHERE id=?1",
                [q.id],
                |r| r.get(0),
            )
            .context("Unknown run")?;
        let through = q.through.unwrap_or(upper);
        ensure!((0..=upper).contains(&through), "Invalid cursor");
        let mut stmt=self.0.prepare("SELECT seq,kind,agent,message FROM events WHERE run_id=?1 AND seq<=?2
            AND kind IN ('worker_question','worker_peer_checked','worker_lead_answer','worker_escalated','worker_answer') ORDER BY seq")?;
        let mut rows = stmt.query((q.id, through))?;
        let mut items = vec![];
        while let Some(r) = rows.next()? {
            let mut v: Value = serde_json::from_str(&r.get::<_, String>(3)?)?;
            if q.task_id.as_ref().is_some_and(|id| v["task_id"] != *id) {
                continue;
            }
            let obj = v.as_object_mut().context("Invalid worker event")?;
            obj.remove("key_digest");
            obj.remove("input_digest");
            v["seq"] = json!(r.get::<_, i64>(0)?);
            v["kind"] = json!(r.get::<_, String>(1)?);
            v["agent"] = json!(r.get::<_, String>(2)?);
            items.push(v);
        }
        Ok(json!({"id":q.id,"through_seq":through,"items":items}))
    }
    pub fn worker_replay(&self, id: i64, p: &Value) -> Result<Option<Value>> {
        let key = p["key"].as_str().context("Expected answer key")?;
        ensure!(label(key), "Invalid key");
        crate::context::check_text(key)?;
        let saved:Option<String>=self.0.query_row("SELECT json_extract(message,'$.input_digest') FROM events WHERE run_id=?1 AND kind='worker_answer' AND json_extract(message,'$.key_digest')=?2",
             (id,workspace::hash(key)),|r|r.get(0)).optional()?;
        if let Some(digest) = saved {
            ensure!(
                digest == workspace::hash(serde_json::to_vec(p)?),
                "Worker answer key already used"
            );
            return Ok(Some(crate::interaction::Interaction::worker_receipt(
                p, true,
            )));
        }
        Ok(None)
    }
}
