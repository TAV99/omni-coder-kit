//! Typed, read-only chat history backed by the same transactional journal as
//! delivery. No provider diagnostics, message keys or unrelated events.
use super::*;
use crate::conversation::{MAX_MESSAGES, MAX_TEXT};
use std::collections::BTreeMap;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    pub id: i64,
    before: Option<u32>,
    through: Option<i64>,
    limit: Option<usize>,
}

#[derive(Serialize)]
struct Exchange {
    message_id: u32,
    question: String,
    answer: Option<String>,
    state: &'static str,
    phase: String,
    sent_at: i64,
    sent_seq: i64,
    delivered_at: Option<i64>,
    context_message_ids: Option<Vec<u32>>,
    answered_at: Option<i64>,
    updated_seq: i64,
}

impl Store {
    // Called under the same service lock as acceptance, even if the original
    // run has since closed. A replay never queues a second turn.
    pub fn chat_replay(&self, id: i64, params: &Value) -> Result<Option<Value>> {
        let key = params["key"].as_str().context("Expected a message key")?;
        let text = params["text"].as_str().context("Expected chat text")?;
        ensure!(
            params.as_object().is_some_and(|p| p.len() == 3) && label(key),
            "Invalid chat parameters"
        );
        crate::context::check_text(key)?;
        ensure!(
            !text.trim().is_empty() && text.len() <= MAX_TEXT && !text.contains('\0'),
            "Invalid chat text"
        );
        crate::context::check_text(text)?;
        let saved: Option<(u32, String)> = self
            .0
            .query_row(
                "SELECT json_extract(message,'$.message_id'), json_extract(message,'$.text')
             FROM events WHERE run_id=?1 AND kind='lead_message' AND agent='Human'
             AND json_extract(message,'$.key_digest')=?2",
                (id, workspace::hash(key)),
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((message_id, sent)) = saved {
            ensure!(sent == text, "Message key already used for different text");
            return Ok(Some(
                json!({"id":id,"message_id":message_id,"accepted":true,"replayed":true}),
            ));
        }
        Ok(None)
    }

    pub fn conversation(&self, q: Query, can_send: bool) -> Result<Value> {
        let limit = q.limit.unwrap_or(16);
        let before = q.before.unwrap_or(MAX_MESSAGES + 1);
        ensure!(
            (1..=32).contains(&limit) && before > 0,
            "Invalid conversation page"
        );
        let tx = self.0.unchecked_transaction()?;
        let (raw, status, upper): (String, String, i64) = tx
            .query_row(
                "SELECT job,status,(SELECT max(seq) FROM events WHERE run_id=runs.id)
             FROM runs WHERE id=?1",
                [q.id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        ensure!(job.interactive, "Not an interactive run");
        let lead = job
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("Missing Lead")?;
        let through = q.through.unwrap_or(upper);
        ensure!(
            (0..=upper).contains(&through),
            "Invalid conversation cursor"
        );
        let mut items = BTreeMap::<u32, Exchange>::new();
        let mut closed_at = None;
        {
            let mut stmt = tx.prepare(
                "SELECT seq,phase,agent,kind,message,at FROM events
                 WHERE run_id=?1 AND seq<=?2 AND kind IN (
                   'context_budget','lead_message','lead_delivered','lead_answer','lead_answer_failed',
                   'failed','cancelled','interrupted','awaiting_human')
                 ORDER BY seq",
            )?;
            let mut rows = stmt.query((q.id, through))?;
            while let Some(row) = rows.next()? {
                let kind: String = row.get(3)?;
                if kind == "context_budget" {
                    let budget: Value = serde_json::from_str(&row.get::<_, String>(4)?)?;
                    if let Some(id) = budget["message_id"].as_u64()
                        && let Some(item) = items.get_mut(&(id as u32))
                    {
                        ensure!(
                            row.get::<_, String>(2)? == "Core" && item.state == "delivered",
                            "Invalid advisory budget"
                        );
                        item.context_message_ids = Some(serde_json::from_value(
                            budget["included_message_ids"].clone(),
                        )?);
                        item.updated_seq = row.get(0)?;
                    }
                    continue;
                }
                if !kind.starts_with("lead_") {
                    closed_at = Some(row.get(0)?);
                    continue;
                }
                let msg: Value = serde_json::from_str(&row.get::<_, String>(4)?)?;
                let id: u32 = serde_json::from_value(msg["message_id"].clone())?;
                if id >= before {
                    continue;
                }
                let seq = row.get(0)?;
                let at = row.get(5)?;
                let actor: String = row.get(2)?;
                if kind == "lead_message" {
                    ensure!(
                        actor == "Human" && id > 0 && !items.contains_key(&id),
                        "Invalid Lead message"
                    );
                    items.insert(
                        id,
                        Exchange {
                            message_id: id,
                            question: msg["text"].as_str().context("Missing question")?.into(),
                            answer: None,
                            state: "queued",
                            phase: row.get(1)?,
                            sent_at: at,
                            sent_seq: seq,
                            delivered_at: None,
                            context_message_ids: None,
                            answered_at: None,
                            updated_seq: seq,
                        },
                    );
                    continue;
                }
                ensure!(actor == lead.name, "Invalid chat author");
                let item = items.get_mut(&id).context("Unknown chat message")?;
                item.updated_seq = seq;
                match kind.as_str() {
                    "lead_delivered" if item.state == "queued" => {
                        item.state = "delivered";
                        item.delivered_at = Some(at);
                        item.context_message_ids =
                            serde_json::from_value(msg["context_message_ids"].clone())?;
                    }
                    "lead_answer" | "lead_answer_failed" if item.state == "delivered" => {
                        item.state = if kind == "lead_answer" {
                            "answered"
                        } else {
                            "failed"
                        };
                        item.answered_at = Some(at);
                        item.answer = Some(msg["text"].as_str().context("Missing reply")?.into());
                    }
                    _ => anyhow::bail!("Invalid chat delivery sequence"),
                }
            }
        }
        tx.commit()?;
        let has_more = items.len() > limit;
        let mut page: Vec<_> = items.into_values().rev().take(limit).collect();
        page.reverse();
        if let Some(seq) = closed_at {
            for item in &mut page {
                if matches!(item.state, "queued" | "delivered") {
                    item.state = "undelivered";
                    item.updated_seq = seq;
                }
            }
        }
        let next_before = page.first().filter(|_| has_more).map(|e| e.message_id);
        Ok(
            json!({"id":q.id,"parent":job.parent,"goal":job.goal,"lead":lead.name,
            "status":status,"can_send":can_send && status=="running","max_messages":MAX_MESSAGES,
            "max_text_bytes":MAX_TEXT,"through_seq":through,"next_before":next_before,
            "has_more":has_more,"items":page}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conversation_replay_marks_unanswered_delivery_at_the_interruption_cursor() {
        let home = crate::private_scratch().unwrap();
        let project = crate::private_scratch().unwrap();
        let mut db = Store::open(home.path()).unwrap();
        let job:Job=serde_json::from_value(json!({"key":"thread","goal":"Check","project":project.path().canonicalize().unwrap(),"team":crate::default_team(),"interactive":true,"rehearsal":true})).unwrap();
        let Started::New(run) = db.start(job, true).unwrap() else {
            panic!()
        };
        let id = run.id;
        for n in 1..=2 {
            db.update(
                id,
                "plan",
                "Human",
                "lead_message",
                &json!({"message_id":n,"text":"question"}).to_string(),
            )
            .unwrap();
        }
        db.update(id, "plan", "Lead", "lead_delivered", r#"{"message_id":1}"#)
            .unwrap();
        let query = |through| Query {
            id,
            through,
            before: None,
            limit: None,
        };
        let before = db.conversation(query(None), true).unwrap();
        assert_eq!(before["items"][0]["state"], "delivered");
        assert_eq!(before["items"][1]["state"], "queued");
        drop(db);
        let db = Store::open(home.path()).unwrap();
        let stopped = db.conversation(query(None), false).unwrap();
        assert!(
            stopped["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["state"] == "undelivered"
                    && item["answer"].is_null()
                    && item["updated_seq"] == stopped["through_seq"])
        );
        assert_eq!(
            db.conversation(query(before["through_seq"].as_i64()), false)
                .unwrap()["items"],
            before["items"]
        );
    }
}
