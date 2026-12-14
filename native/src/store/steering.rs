use super::*;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PreviewQuery {
    pub id: i64,
    pub message_id: u32,
}
impl Store {
    pub fn steering_replay(&self, id: i64, p: &Value, kind: &str) -> Result<Option<Value>> {
        let saved:Option<String>=self.0.query_row("SELECT message FROM events WHERE run_id=?1 AND kind=?2 AND json_extract(message,'$.key_digest')=?3",(id,kind,workspace::hash(p["key"].as_str().context("Missing key")?)),|r|r.get(0)).optional()?;
        if let Some(saved) = saved {
            let saved: Value = serde_json::from_str(&saved)?;
            let keys = if kind == "steer_requested" {
                vec!["task_id", "text"]
            } else {
                vec!["request_id", "version", "decision"]
            };
            ensure!(
                keys.iter().all(|key| saved[*key] == p[*key]),
                "Key already used for different steering input"
            );
            return Ok(Some(
                json!({"id":id,"request_id":saved["request_id"],"accepted":true,"replayed":true}),
            ));
        }
        Ok(None)
    }
    pub fn reply_preview(&self, q: PreviewQuery, live: Option<Value>) -> Result<Value> {
        let status: String = self
            .0
            .query_row("SELECT status FROM runs WHERE id=?1", [q.id], |r| r.get(0))
            .context("Unknown run")?;
        ensure!(q.message_id > 0, "Invalid message ID");
        ensure!(self.0.prepare("SELECT 1 FROM events WHERE run_id=?1 AND kind='lead_message' AND json_extract(message,'$.message_id')=?2")?.exists((q.id,q.message_id))?,"Unknown message");
        let final_reply:Option<(String,String)>=self.0.query_row("SELECT kind,message FROM events WHERE run_id=?1 AND kind IN ('lead_answer','lead_answer_failed') AND json_extract(message,'$.message_id')=?2",(q.id,q.message_id),|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        let mut value = live
            .unwrap_or_else(|| json!({"generation":0,"revision":0,"state":"waiting","text":""}));
        if let Some((kind, message)) = final_reply {
            let text: Value = serde_json::from_str(&message)?;
            value["state"] = json!(if kind == "lead_answer" {
                "final"
            } else {
                "discarded"
            });
            let text = if kind == "lead_answer" {
                text["text"].as_str().context("Missing reply")?
            } else {
                ""
            };
            let mut end = text.len().min(16384);
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            value["text"] = json!(&text[..end]);
        } else if matches!(
            status.as_str(),
            "cancelled"
                | "cancelling"
                | "interrupted"
                | "failed"
                | "awaiting_human"
                | "rejected"
                | "integrated"
        ) {
            value["state"] = json!("discarded");
            value["text"] = json!("");
        }
        value["id"] = json!(q.id);
        value["message_id"] = json!(q.message_id);
        Ok(value)
    }
}
