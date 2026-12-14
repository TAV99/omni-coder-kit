use super::*;

pub(super) fn summary(value: &Value) -> Value {
    if value.get("request_id").is_none() {
        return value.clone();
    }
    let mut out = json!({"request_id":value["request_id"],"version":value["version"]});
    if let Some(version) = value.get("graph_version") {
        out["graph_version"] = version.clone();
    }
    out
}

impl Store {
    pub fn replan_replay(&self, id: i64, p: &Value, propose: bool) -> Result<Option<Value>> {
        let keys: &[&str] = if propose {
            &["id", "key", "text"]
        } else {
            &["id", "request_id", "version", "decision", "key"]
        };
        ensure!(
            p.as_object()
                .is_some_and(|o| o.len() == keys.len() && keys.iter().all(|k| o.contains_key(*k))),
            "Unexpected replan fields"
        );
        let key = p["key"].as_str().context("Missing key")?;
        ensure!(label(key), "Invalid key");
        crate::context::check_text(key)?;
        let saved: Option<(String, String)> = self
            .0
            .query_row(
                "SELECT kind,message FROM events WHERE run_id=?1 AND agent='Human'
             AND kind IN ('replan_requested','replan_applied','replan_rejected')
             AND json_extract(message,'$.key_digest')=?2",
                (id, workspace::hash(key)),
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((kind, raw)) = saved else {
            return Ok(None);
        };
        let v: Value = serde_json::from_str(&raw)?;
        ensure!(
            (kind == "replan_requested") == propose
                && keys
                    .iter()
                    .filter(|&&k| k != "id" && k != "key")
                    .all(|&k| p[k] == v[k]),
            "Key already used for a different replan command"
        );
        let mut receipt =
            json!({"id":id,"accepted":true,"request_id":v["request_id"],"replayed":true});
        if !propose {
            receipt["graph_version"] = v["graph_version"].clone();
        }
        Ok(Some(receipt))
    }

    pub fn replan(&self, id: i64, p: &Value) -> Result<Value> {
        ensure!(
            p.as_object().is_some_and(|o| o.len() == 2),
            "Expected id and request_id"
        );
        let rid = p["request_id"].as_str().context("Missing request ID")?;
        let run = self.run(id)?;
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        self.replay(id, &team)?;
        let mut stmt=self.0.prepare(
            "SELECT kind,message FROM events WHERE run_id=?1 AND kind IN
             ('replan_requested','replan_proposed','replan_applied','replan_expired','replan_rejected')
             AND json_extract(message,'$.request_id')=?2 ORDER BY seq"
        )?;
        let mut rows = stmt.query((id, rid))?;
        let mut view = json!({"request_id":rid});
        let mut state = None;
        while let Some(row) = rows.next()? {
            let v: Value = serde_json::from_str(&row.get::<_, String>(1)?)?;
            state = Some(match row.get::<_, String>(0)?.as_str() {
                "replan_requested" => {
                    view["version"] = v["version"].clone();
                    "queued"
                }
                "replan_proposed" => {
                    view = v;
                    "pending"
                }
                "replan_applied" => "applied",
                "replan_rejected" => "rejected",
                _ => {
                    view["reason"] = v["reason"].clone();
                    "expired"
                }
            });
        }
        let state = state.context("Unknown structural request")?;
        view["state"] = json!(if matches!(state, "pending" | "queued")
            && !matches!(run["status"].as_str(), Some("running" | "paused"))
        {
            "expired"
        } else {
            state
        });
        view["id"] = json!(id);
        Ok(view)
    }

    // Validate the recorded base and proposal again while holding the writer
    // transaction. Every new node gets its own stable paging cursor.
    pub fn commit_replan(&self, id: i64, phase: &str, kind: &str, v: &Value) -> Result<()> {
        let tx = self.0.unchecked_transaction()?;
        let run = self.run(id)?;
        ensure!(
            run["status"] == "running" && run["structural_replans"] == true,
            "Inactive replan"
        );
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        let mut graph = self.replay(id, &team)?;
        let message = v.to_string();
        graph.record(&team, phase, "Human", kind, &message)?;
        tx.execute(
            "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,'Human',?3,?4)",
            (id, phase, kind, message),
        )?;
        if kind == "replan_applied" {
            for node in v["added"].as_array().context("Missing new task list")? {
                let declaration = json!({"id":node,"graph_version":v["graph_version"]});
                tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,'Core','task_declared',?3)",(id,phase,declaration.to_string()))?;
            }
        }
        tx.commit()?;
        Ok(())
    }
}
