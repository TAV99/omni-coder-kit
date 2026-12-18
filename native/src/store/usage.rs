//! Report recorded attempts. An interrupted or skipped call has no inferred cost.
use super::*;
use crate::usage::Sample;
use std::collections::BTreeMap;

#[derive(Default, Serialize)]
struct Totals {
    calls: u64,
    errors: u64,
    blocked: u64,
    input_bytes: u64,
    serialized_bytes: u64,
    output_bytes: u64,
    estimated_input_tokens: u64,
    estimated_output_tokens: u64,
    removed_context_bytes: u64,
}
impl Totals {
    fn add(&mut self, s: &Sample) {
        if s.status == "blocked" {
            self.blocked += 1;
            return;
        }
        self.calls += 1;
        self.errors += u64::from(s.status == "error");
        self.input_bytes += s.input_bytes as u64;
        self.serialized_bytes += s.serialized_bytes as u64;
        let output = s.output_bytes.unwrap_or_default();
        self.output_bytes += output as u64;
        self.estimated_input_tokens += s.input_bytes.div_ceil(4) as u64;
        self.estimated_output_tokens += output.div_ceil(4) as u64;
        self.removed_context_bytes += s.removed_context_bytes as u64;
    }
}

impl Store {
    pub fn execution_report(&self, id: i64) -> Result<Value> {
        let run = self.run(id)?;
        let mut attempts = vec![];
        let mut by_role = BTreeMap::<String, Totals>::new();
        let mut by_provider = BTreeMap::<String, Totals>::new();
        let mut by_task = BTreeMap::<String, Totals>::new();
        let mut totals = Totals::default();
        let mut reused = 0;
        let mut budget = crate::run_budget::Usage::default();
        let mut stmt = self.0.prepare(
            "SELECT seq,phase,agent,kind,message FROM events
            WHERE run_id=?1 AND kind IN ('cli_usage','task_reused','run_budget_reserved') ORDER BY seq",
        )?;
        let mut rows = stmt.query([id])?;
        while let Some(r) = rows.next()? {
            match r.get::<_, String>(3)?.as_str() {
                "task_reused" => {
                    reused += 1;
                    continue;
                }
                "run_budget_reserved" => {
                    budget.observe(serde_json::from_str(&r.get::<_, String>(4)?)?);
                    continue;
                }
                _ => {}
            }
            let sample: Sample = serde_json::from_str(&r.get::<_, String>(4)?)?;
            totals.add(&sample);
            if let Some(task) = &sample.task_id {
                by_task.entry(task.clone()).or_default().add(&sample);
            }
            by_role.entry(sample.role.clone()).or_default().add(&sample);
            by_provider
                .entry(sample.provider.clone())
                .or_default()
                .add(&sample);
            let mut item = json!(sample);
            item["seq"] = json!(r.get::<_, i64>(0)?);
            item["phase"] = json!(r.get::<_, String>(1)?);
            item["agent"] = json!(r.get::<_, String>(2)?);
            attempts.push(item);
        }
        let mut report = json!({"id":id,"enabled":run["execution_policy"].is_object(),"execution_policy":run["execution_policy"],
            "estimator":"utf8_bytes_div_4_ceiling","totals":totals,"by_role":by_role,
            "by_provider":by_provider,"by_task":by_task,"reused_tasks":reused,"attempts":attempts});
        if let Some(limits) = run["execution_policy"].get("run_budget") {
            report["run_budget"] = budget.report(serde_json::from_value(limits.clone())?)?;
        }
        Ok(report)
    }
}
