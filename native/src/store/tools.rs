//! Rebuild grants from the event journal. A receipt never authorizes another launch.
use super::*;
use crate::tools::{receipt, summary};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    pub id: i64,
    pub request_id: String,
}

#[derive(Default)]
pub(super) struct Replay {
    requests: Vec<Value>,
    results: Vec<Value>,
    approved: bool,
}

impl Replay {
    pub(super) fn record(&mut self, id: i64, agent: &str, kind: &str, mut v: Value) -> Result<()> {
        let busy = self.requests.last().is_some_and(|r| {
            matches!(r["state"].as_str(), Some("pending" | "allowed" | "running"))
        });
        ensure!(!self.approved, "Tool activity after plan approval");
        if matches!(kind, "session_plan" | "awaiting_input" | "plan_approved") {
            ensure!(!busy, "Unresolved tool grant");
            if kind == "plan_approved" {
                self.approved = true;
            } else {
                ensure!(
                    agent == "Core"
                        && if self.results.is_empty() {
                            v.get("tool_results").is_none()
                        } else {
                            v["tool_results"] == json!(self.results)
                        },
                    "Unverified tool-dependent plan"
                );
            }
            return Ok(());
        }
        if kind == "tool_requested" {
            let n = self.requests.len() + 1;
            let digest = v
                .as_object_mut()
                .context("Invalid request")?
                .remove("request_digest")
                .context("Missing request digest")?;
            ensure!(
                !busy
                    && n <= 3
                    && agent == "Core"
                    && v["id"] == id
                    && v["kind"] == "tool"
                    && v["role"] == "lead"
                    && v["access"] == "read_only"
                    && v["version"] == n
                    && v["request_id"] == format!("t{n}")
                    && digest == workspace::hash(v.to_string())
                    && v["argument_digest"] == workspace::hash(v["arguments"].to_string()),
                "Invalid tool request"
            );
            v["request_digest"] = digest;
            v["state"] = json!("pending");
            self.requests.push(v);
            return Ok(());
        }
        let r = self.requests.last_mut().context("No tool request")?;
        ensure!(
            r["request_id"] == v["request_id"]
                && r["version"] == v["version"]
                && r["request_digest"] == v["request_digest"],
            "Mismatched grant"
        );
        let next = match (kind, agent, r["state"].as_str()) {
            ("tool_decided", "Human", Some("pending")) if v["key_digest"].is_string() => {
                match v["decision"].as_str() {
                    Some("allow_once") => "allowed",
                    Some("deny") => "denied",
                    _ => anyhow::bail!("Invalid tool decision"),
                }
            }
            ("tool_decided", "Core", Some("pending")) if v["decision"] == "expired" => "expired",
            ("tool_started", "Core", Some("allowed")) => "running",
            ("tool_finished", "Core", Some("running")) => match v["state"].as_str() {
                Some("succeeded") => {
                    ensure!(
                        v["result_digest"].as_str().is_some_and(
                            |s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
                        ),
                        "Invalid result digest"
                    );
                    r["result_digest"] = v["result_digest"].clone();
                    self.results.push(json!({"request_id":r["request_id"],"adapter":r["adapter"],"request_digest":r["request_digest"],"result_digest":r["result_digest"]}));
                    "succeeded"
                }
                Some(state @ ("failed" | "expired" | "cancelled"))
                    if v.get("result_digest").is_none() =>
                {
                    state
                }
                _ => anyhow::bail!("Invalid tool outcome"),
            },
            _ => anyhow::bail!("Invalid tool transition"),
        };
        r["state"] = json!(next);
        Ok(())
    }
}

impl Store {
    fn tool_history(&self, id: i64, status: &Value) -> Result<Vec<Value>> {
        let mut replay = Replay::default();
        let mut stmt=self.0.prepare("SELECT agent,kind,message FROM events WHERE run_id=?1 AND kind IN ('tool_requested','tool_decided','tool_started','tool_finished') ORDER BY seq")?;
        let mut rows = stmt.query([id])?;
        while let Some(row) = rows.next()? {
            replay.record(
                id,
                &row.get::<_, String>(0)?,
                &row.get::<_, String>(1)?,
                serde_json::from_str(&row.get::<_, String>(2)?)?,
            )?;
        }
        if !matches!(status.as_str(), Some("running" | "paused" | "cancelling"))
            && let Some(r) = replay.requests.last_mut()
        {
            match r["state"].as_str() {
                Some("running") => r["state"] = json!("unknown"),
                Some("pending" | "allowed") => r["state"] = json!("expired"),
                _ => {}
            }
        }
        Ok(replay.requests)
    }

    pub fn tool_summaries(&self, id: i64, status: &Value) -> Result<Vec<Value>> {
        Ok(self.tool_history(id, status)?.iter().map(summary).collect())
    }

    pub fn tool_request(&self, q: Query) -> Result<Value> {
        let run = self.run(q.id)?;
        self.tool_history(q.id, &run["status"])?
            .into_iter()
            .find(|r| r["request_id"] == q.request_id)
            .context("Unknown tool request")
    }

    pub fn tool_replay(&self, id: i64, p: &Value) -> Result<Option<Value>> {
        ensure!(
            p.as_object().is_some_and(|o| o.len() == 5)
                && p["request_id"].is_string()
                && p["version"].is_u64()
                && matches!(p["decision"].as_str(), Some("allow_once" | "deny")),
            "Invalid tool decision"
        );
        let key = p["key"].as_str().context("Missing key")?;
        ensure!(label(key), "Invalid key");
        crate::context::check_text(key)?;
        let saved:Option<String>=self.0.query_row("SELECT message FROM events WHERE run_id=?1 AND agent='Human' AND kind='tool_decided' AND json_extract(message,'$.key_digest')=?2",(id,workspace::hash(key)),|r|r.get(0)).optional()?;
        if let Some(saved) = saved {
            let v: Value = serde_json::from_str(&saved)?;
            ensure!(
                ["request_id", "version", "decision"]
                    .iter()
                    .all(|&k| v[k] == p[k]),
                "Key already used for another decision"
            );
            return Ok(Some(receipt(p, true)));
        }
        Ok(None)
    }
}

// Only settlement knows the engine has stopped. If cancellation beat publication
// of a claimed call, close it in the same transaction as the run. Startup never
// synthesizes a finish after a crash.
pub(super) fn finish_cancelled(tx: &Connection, id: i64) -> Result<()> {
    tx.execute("INSERT INTO events(run_id,phase,agent,kind,message)
        SELECT run_id,'plan','Core','tool_finished',json_set(message,'$.state','cancelled')
        FROM events WHERE run_id=?1 AND kind='tool_started'
        AND seq=(SELECT max(seq) FROM events WHERE run_id=?1 AND kind IN ('tool_started','tool_finished'))",[id])?;
    Ok(())
}

#[test]
fn p12_tool_replay_requires_exact_grant_and_digest() -> Result<()> {
    let mut replay = Replay::default();
    let mut gate = json!({"id":1,"kind":"tool","role":"lead","request_id":"t1","version":1,"adapter":"docs","access":"read_only","arguments":{},"argument_digest":workspace::hash("{}")});
    let digest = workspace::hash(gate.to_string());
    gate["request_digest"] = json!(digest);
    let mut event = json!({"request_id":"t1","version":1,"request_digest":digest});
    replay.record(1, "Core", "tool_requested", gate)?;
    assert!(
        replay
            .record(1, "Core", "tool_started", event.clone())
            .is_err()
    );
    let mut decision = event.clone();
    decision["decision"] = json!("allow_once");
    decision["key_digest"] = json!(workspace::hash("key"));
    assert!(
        replay
            .record(1, "Lead", "tool_decided", decision.clone())
            .is_err()
    );
    replay.record(1, "Human", "tool_decided", decision)?;
    replay.record(1, "Core", "tool_started", event.clone())?;
    assert!(
        replay
            .record(1, "Core", "tool_started", event.clone())
            .is_err()
    );
    assert!(replay.record(1, "Core", "session_plan", json!({})).is_err());
    event["state"] = json!("succeeded");
    event["result_digest"] = json!(workspace::hash("text"));
    replay.record(1, "Core", "tool_finished", event)?;
    assert!(replay.record(1, "Core", "session_plan", json!({})).is_err());
    replay.record(
        1,
        "Core",
        "session_plan",
        json!({"tool_results":replay.results}),
    )?;
    Ok(())
}
