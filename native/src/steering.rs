//! A pending edit is reserved under the same mutex as wave dispatch.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashSet};
#[derive(Default)]
pub(crate) struct Steering {
    pub pending: Option<Value>,
    pub busy: bool,
    pub started: HashSet<String>,
    pub tasks: BTreeMap<String, String>,
    pub base: String,
    pub revision: u64,
    count: u32,
    pub graph_version: u64,
    pub replan_open: bool,
    replans: u64,
}
impl Steering {
    pub fn queue(
        &mut self,
        p: &Value,
        save: impl FnOnce(&str, &Value) -> Result<()>,
    ) -> Result<Value> {
        ensure!(!self.busy, "Another change is pending");
        let task = p["task_id"].as_str().context("Missing task")?;
        ensure!(!self.started.contains(task), "Task already started");
        let before = self.tasks.get(task).context("Task is not eligible")?;
        let id = format!("s{}", self.count + 1);
        let request = json!({"request_id":id,"version":1,"task_id":task,"text":p["text"],"before":before,"base_digest":self.base,"base_revision":self.revision,"key_digest":crate::workspace::hash(p["key"].as_str().context("Missing key")?)});
        save("steer_requested", &request)?;
        self.count += 1;
        self.busy = true;
        self.pending = Some(request);
        Ok(json!({"id":p["id"],"request_id":id,"accepted":true,"replayed":false}))
    }
}
pub(crate) fn fields(p: &Value, keys: &[&str]) -> Result<()> {
    ensure!(
        p.as_object()
            .is_some_and(|o| o.len() == keys.len() && keys.iter().all(|k| o.contains_key(*k))),
        "Unexpected steering fields"
    );
    let key = p["key"].as_str().context("Missing key")?;
    ensure!(crate::label(key), "Invalid key");
    crate::context::check_text(key)
}
pub(crate) fn instruction(text: &str, limit: usize) -> Result<()> {
    ensure!(
        !text.trim().is_empty() && text.len() <= limit && !text.contains('\0'),
        "Invalid instruction"
    );
    crate::context::check_text(text)
}

impl Steering {
    pub fn replan_request(&mut self, text: &str, key: Option<&str>) -> Result<Value> {
        ensure!(
            !self.busy && self.graph_version > 0 && self.graph_version < 3,
            "Structural change unavailable"
        );
        instruction(text, 2048)?;
        self.replans += 1;
        let mut request = json!({"request_id":format!("r{}",self.replans),"version":self.graph_version,"text":text});
        if let Some(key) = key {
            request["key_digest"] = json!(crate::workspace::hash(key));
        }
        Ok(request)
    }

    pub fn propose(&mut self, p: &Value, save: impl FnOnce(&Value) -> Result<()>) -> Result<Value> {
        ensure!(self.replan_open, "No pending wave to change");
        let request = self.replan_request(
            p["text"].as_str().context("Expected text")?,
            Some(p["key"].as_str().context("Missing key")?),
        )?;
        save(&request)?;
        let receipt = json!({"id":p["id"],"request_id":request["request_id"],"accepted":true,"replayed":false});
        self.pending = Some(request);
        self.busy = true;
        Ok(receipt)
    }
}
