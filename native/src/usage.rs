//! Measure text at the CLI boundary. Never persist prompts or responses here.
use crate::worker::budget::Compaction;
use crate::{Agent, engine::Emit, interaction::Interaction, provider::cli_input};
use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy)]
pub(crate) struct Dispatch<'a> {
    pub task: &'a str,
    pub turn: u64,
    pub removed: usize,
    pub compaction: Option<&'a Compaction>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Sample {
    pub provider: String,
    pub model: String,
    pub role: String,
    pub task_id: Option<String>,
    pub turn_id: Option<u64>,
    pub status: String,
    pub input_bytes: usize,
    pub serialized_bytes: usize,
    pub output_bytes: Option<usize>,
    pub removed_context_bytes: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compaction: Option<Compaction>,
}

pub(crate) struct Meter<'a> {
    pub ui: Option<&'a Interaction>,
    pub phase: &'a str,
    pub emit: &'a Emit<'a>,
    pub dispatch: Option<Dispatch<'a>>,
}

pub(crate) const LIMIT: &str = "Worker prompt exceeds the reviewed input limit";
impl Meter<'_> {
    fn sample(&self, a: &Agent, prompt: &str) -> Sample {
        let compaction = self.dispatch.and_then(|d| d.compaction);
        Sample {
            provider: a.provider.clone(),
            model: a.model.clone(),
            role: a.role.clone(),
            task_id: self.dispatch.map(|d| d.task.into()),
            turn_id: self.dispatch.map(|d| d.turn),
            status: "blocked".into(),
            input_bytes: prompt.len(),
            serialized_bytes: cli_input(&a.provider, prompt).len(),
            output_bytes: None,
            removed_context_bytes: self.dispatch.map_or(0, |d| d.removed)
                + compaction.map_or(0, |c| c.original_input_bytes - prompt.len()),
            compaction: compaction.cloned(),
        }
    }

    fn record(&self, a: &Agent, sample: &Sample) {
        (self.emit)(
            self.phase,
            &a.name,
            "cli_usage",
            &serde_json::to_string(sample).expect("CLI byte counters"),
        );
    }

    pub fn with_compaction<'a>(&'a self, compaction: Option<&'a Compaction>) -> Meter<'a> {
        Meter {
            dispatch: self.dispatch.map(|d| Dispatch { compaction, ..d }),
            ..*self
        }
    }

    pub fn worker_limit(&self) -> Option<usize> {
        let policy = self.ui?.execution_policy.as_ref()?;
        policy
            .max_worker_bytes
            .or_else(|| policy.worker_tools.as_ref().map(|_| crate::memory::CEILING))
    }

    // Check before entering a route. A local refusal should neither trigger
    // provider recovery nor consume a quota retry.
    pub fn check_worker(&self, a: &Agent, prompt: &str) -> Result<()> {
        if a.role == "worker"
            && let Some(limit) = self.worker_limit()
            && (prompt.len() > limit || cli_input(&a.provider, prompt).len() > limit)
        {
            self.record(a, &self.sample(a, prompt));
            bail!(LIMIT);
        }
        if a.role == "worker"
            && let Some(ui) = self.ui
            && let Err(error) = ui.routes.budget.check_call(self.phase, self.emit)
        {
            self.record(a, &self.sample(a, prompt));
            return Err(error);
        }
        Ok(())
    }

    pub fn invoke(
        &self,
        a: &Agent,
        prompt: &str,
        call: impl FnOnce() -> Result<String>,
    ) -> Result<String> {
        if self.ui.is_none_or(|u| u.execution_policy.is_none()) {
            return call();
        }
        let mut sample = self.sample(a, prompt);
        if let Some(ui) = self.ui
            && let Err(e) = ui.routes.budget.call(self.phase, self.emit)
        {
            self.record(a, &sample);
            return Err(e);
        }
        let output = call();
        sample.status = if output.is_ok() { "response" } else { "error" }.into();
        sample.output_bytes = output.as_ref().ok().map(String::len);
        self.record(a, &sample);
        output
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn execution_limit_includes_cli_envelope() {
        let mut ui = Interaction::default();
        ui.execution_policy =
            Some(serde_json::from_value(serde_json::json!({"max_worker_bytes":1024})).unwrap());
        let record = std::sync::Mutex::new(Vec::new());
        let emit = |_: &str, _: &str, _: &str, m: &str| {
            record
                .lock()
                .unwrap()
                .push(serde_json::from_str::<Sample>(m).unwrap())
        };
        let meter = Meter {
            ui: Some(&ui),
            phase: "cook",
            emit: &emit,
            dispatch: None,
        };
        let text = "\"".repeat(800);
        let team = crate::default_team();
        assert!(meter.check_worker(&team[1], &text).is_ok());
        assert!(meter.check_worker(&team[2], &text).is_err());
        let log = record.into_inner().unwrap();
        assert_eq!(log.len(), 1);
        assert_eq!(log[0].status, "blocked");
        assert_eq!(log[0].input_bytes, 800);
        assert_eq!(log[0].serialized_bytes, cli_input("agy", &text).len());
    }
}
