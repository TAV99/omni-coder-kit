use super::*;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    pub id: i64,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Policy {
    pub id: i64,
    pub key: String,
    pub max_wait_seconds: u64,
}
impl Store {
    pub fn quota_policy(&mut self, p: &Policy, active: bool) -> Result<Value> {
        ensure!(
            label(&p.key) && p.max_wait_seconds <= 86400,
            "Invalid quota policy"
        );
        crate::context::check_text(&p.key)?;
        let tx = self.0.transaction()?;
        let saved:Option<i64>=tx.query_row("SELECT json_extract(message,'$.max_wait_seconds') FROM events WHERE run_id=?1 AND kind='quota_policy_changed' AND json_extract(message,'$.key_digest')=?2",(p.id,workspace::hash(&p.key)),|r|r.get(0)).optional()?;
        if let Some(limit) = saved {
            ensure!(
                limit == p.max_wait_seconds as i64,
                "Key already used for other policy"
            );
            return Ok(json!({"id":p.id,"accepted":true,"replayed":true,"max_wait_seconds":limit}));
        }
        // Existing receipts replay after settlement, but a new policy
        // requires a live controller even if SQLite still says running.
        ensure!(active, "Inactive run");
        let (raw, status, phase): (String, String, String) = tx
            .query_row(
                "SELECT job,status,phase FROM runs WHERE id=?1",
                [p.id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        ensure!(
            matches!(status.as_str(), "running" | "paused")
                && !job.allow_paid
                && job.team.iter().all(|a| a.connection == "cli"),
            "Policy requires an active CLI-only run"
        );
        tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,'Human','quota_policy_changed',?3)",(p.id,phase,json!({"key_digest":workspace::hash(&p.key),"max_wait_seconds":p.max_wait_seconds}).to_string()))?;
        tx.commit()?;
        Ok(
            json!({"id":p.id,"accepted":true,"replayed":false,"max_wait_seconds":p.max_wait_seconds}),
        )
    }
    pub fn quota(&self, id: i64) -> Result<Value> {
        let tx = self.0.unchecked_transaction()?;
        let status: String = tx
            .query_row("SELECT status FROM runs WHERE id=?1", [id], |r| r.get(0))
            .context("Unknown run")?;
        let mut limit = 0;
        let mut observations = std::collections::BTreeMap::new();
        let mut waits = std::collections::BTreeMap::<String, Value>::new();
        {
            let mut stmt=tx.prepare("SELECT kind,message FROM events WHERE run_id=?1 AND kind IN ('quota_policy_changed','quota_observed','quota_wait_started','quota_retry_claimed','quota_wait_ended') ORDER BY seq")?;
            let mut rows = stmt.query([id])?;
            while let Some(row) = rows.next()? {
                let kind: String = row.get(0)?;
                let v: Value = serde_json::from_str(&row.get::<_, String>(1)?)?;
                match kind.as_str() {
                    "quota_policy_changed" => {
                        limit = v["max_wait_seconds"].as_u64().context("Missing policy")?
                    }
                    "quota_observed" => {
                        observations.insert(
                            v["provider"]
                                .as_str()
                                .context("Missing provider")?
                                .to_owned(),
                            v,
                        );
                    }
                    "quota_wait_started" => {
                        let mut v = v;
                        v["state"] = json!("waiting");
                        waits.insert(v["wait_id"].as_str().context("Missing wait ID")?.into(), v);
                    }
                    _ => {
                        if let Some(w) =
                            waits.get_mut(v["wait_id"].as_str().context("Missing wait ID")?)
                        {
                            w["state"] = if kind == "quota_retry_claimed" {
                                json!("claimed")
                            } else {
                                v["state"].clone()
                            };
                            w["remaining_retries"] = json!(0);
                        }
                    }
                }
            }
        }
        if !matches!(status.as_str(), "running" | "paused") {
            for w in waits.values_mut() {
                if matches!(w["state"].as_str(), Some("waiting" | "claimed")) {
                    w["state"] = json!(if status == "interrupted" {
                        "interrupted"
                    } else {
                        "aborted"
                    });
                }
            }
        }
        tx.commit()?;
        Ok(
            json!({"id":id,"status":status,"max_wait_seconds":limit,"active":matches!(status.as_str(),"running"|"paused") && limit>0,"observations":observations.into_values().collect::<Vec<_>>(),"waits":waits.into_values().collect::<Vec<_>>()}),
        )
    }
}
