//! Private question history and durable answer receipts.
use super::*;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    id: i64,
    through: Option<i64>,
}
impl Store {
    pub fn questions(&self, q: Query) -> Result<Value> {
        let tx = self.0.unchecked_transaction()?;
        let upper: i64 = tx
            .query_row(
                "SELECT (SELECT max(seq) FROM events WHERE run_id=runs.id) FROM runs WHERE id=?1",
                [q.id],
                |r| r.get(0),
            )
            .context("Unknown run")?;
        let through = q.through.unwrap_or(upper);
        ensure!((0..=upper).contains(&through), "Invalid cursor");
        let mut groups = vec![];
        {
            let mut stmt=tx.prepare("SELECT seq,kind,message FROM events WHERE run_id=?1 AND seq<=?2 AND kind IN ('question_opened','question_answered','interrupted','cancelled','failed') ORDER BY seq")?;
            let mut rows = stmt.query((q.id, through))?;
            while let Some(row) = rows.next()? {
                let seq: i64 = row.get(0)?;
                let kind: String = row.get(1)?;
                if kind == "question_opened" {
                    let mut gate: Value = serde_json::from_str(&row.get::<_, String>(2)?)?;
                    gate["opened_seq"] = json!(seq);
                    gate["answered_seq"] = Value::Null;
                    gate["answers"] = Value::Null;
                    gate["state"] = json!("open");
                    groups.push(gate);
                } else if kind == "question_answered" {
                    let answer: Value = serde_json::from_str(&row.get::<_, String>(2)?)?;
                    let g = groups.last_mut().context("Missing question")?;
                    ensure!(
                        g["question_id"] == answer["question_id"]
                            && g["version"] == answer["version"]
                            && g["state"] == "open",
                        "Invalid recorded answer"
                    );
                    g["answers"] = answer["answers"].clone();
                    g["answered_seq"] = json!(seq);
                    g["state"] = json!("answered");
                } else if let Some(g) = groups.last_mut()
                    && g["state"] == "open"
                {
                    g["state"] = json!("interrupted");
                }
            }
        }
        tx.commit()?;
        Ok(json!({"id":q.id,"through_seq":through,"groups":groups}))
    }
    pub fn question_replay(&self, id: i64, p: &Value) -> Result<Option<Value>> {
        ensure!(
            p.as_object().is_some_and(|o| o.len() == 5
                && ["id", "question_id", "version", "key", "answers"]
                    .iter()
                    .all(|k| o.contains_key(*k))),
            "Invalid fields"
        );
        let key = p["key"].as_str().context("Missing key")?;
        ensure!(label(key), "Invalid key");
        crate::context::check_text(key)?;
        let saved:Option<String>=self.0.query_row("SELECT message FROM events WHERE run_id=?1 AND kind='question_answered' AND json_extract(message,'$.key_digest')=?2",(id,workspace::hash(key)),|r|r.get(0)).optional()?;
        if let Some(saved) = saved {
            let saved: Value = serde_json::from_str(&saved)?;
            ensure!(
                saved["question_id"] == p["question_id"] && saved["version"] == p["version"],
                "Key already used"
            );
            let gate:String=self.0.query_row("SELECT message FROM events WHERE run_id=?1 AND kind='question_opened' AND json_extract(message,'$.question_id')=?2",(id,p["question_id"].as_str()),|r|r.get(0))?;
            let gate: Value = serde_json::from_str(&gate)?;
            let answers =
                crate::questions::validate(&json!({"questions":gate["questions"]}), &p["answers"])?;
            ensure!(
                answers == saved["answers"],
                "Key already used for other answers"
            );
            return Ok(Some(crate::questions::receipt(&json!(id), p, true)));
        }
        Ok(None)
    }
}
