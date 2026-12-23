//! Only a reviewed job can bind a policy. The planner supplies the DAG, never its limits.
use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
enum Order {
    #[default]
    CriticalPath,
    TaskId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Policy {
    #[serde(default = "max_parallel")]
    max_parallel: usize,
    #[serde(default)]
    provider_limits: BTreeMap<String, usize>,
    #[serde(default)]
    order: Order,
    #[serde(default)]
    worker_context: WorkerContext,
    #[serde(default, skip_serializing_if = "Workspace::is_snapshot")]
    workspace: Workspace,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) max_worker_bytes: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) worker_tools: Option<crate::worker::providers::Policy>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) worker_artifacts: bool,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "crate::run_budget::Limits::present"
    )]
    pub(crate) run_budget: Option<crate::run_budget::Limits>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "Autonomy::present"
    )]
    pub(crate) autonomy: Option<Autonomy>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Autonomy {
    Strict,
    Balanced,
    TrustedLocal,
}
impl Autonomy {
    fn present<'de, D: serde::Deserializer<'de>>(
        d: D,
    ) -> std::result::Result<Option<Self>, D::Error> {
        Self::deserialize(d).map(Some)
    }
    pub(crate) fn corrects(self) -> bool {
        self != Self::Strict
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Workspace {
    #[default]
    Snapshot,
    GitWorktree,
    Isolated,
}

impl Workspace {
    fn is_snapshot(&self) -> bool {
        *self == Self::Snapshot
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum WorkerContext {
    #[default]
    Full,
    Task,
}

fn max_parallel() -> usize {
    4
}

const MIN_WORKER_BYTES: usize = 1024;

impl Policy {
    /// Called only for a new request, after validating the original mode and grants.
    /// Never change a saved job, an approved recovery or a deserialized policy.
    pub(crate) fn fresh(
        request: Option<Self>,
        team: &[Agent],
        pins: &crate::worker::providers::Pins,
    ) -> Result<Self> {
        let mut policy = match request {
            Some(policy) => policy,
            None => serde_json::from_value(json!({}))?,
        };
        policy.worker_context = WorkerContext::Task;
        policy.workspace = Workspace::Isolated;
        policy.worker_artifacts = true;
        policy.worker_tools = Some(pins.bind(team, policy.worker_tools)?);
        policy.validate()?;
        policy.validate_result()?;
        Ok(policy)
    }

    // Static field support only. Health must stay off the database, provider
    // and filesystem paths, even with a busy writer or no installed CLIs.
    pub(crate) fn worker_capabilities() -> Value {
        use crate::worker::{self, providers};
        let mut features = vec![
            "isolated_workspace",
            "worker_tools",
            "context_compaction",
            "worker_artifacts",
        ];
        if !providers::legacy() {
            features.push("isolated_default");
        }
        json!({
            "version": 1,
            "features": features,
            "providers": providers::CLIS,
            "limits": {
                "min_calls": providers::CALLS.start(),
                "max_calls": providers::CALLS.end(),
                "min_timeout_seconds": providers::TIMEOUT_SECONDS.start(),
                "max_timeout_seconds": providers::TIMEOUT_SECONDS.end(),
                "max_version_bytes": providers::VERSION_BYTES,
                "min_worker_bytes": MIN_WORKER_BYTES,
                "max_worker_bytes": crate::memory::CEILING,
                "default_editor_bytes": workspace::DEFAULT_EDITOR_BYTES,
                "artifact_file_bytes": worker::FILE_BYTES,
                "artifact_total_bytes": worker::TOTAL_BYTES,
                "max_event_bytes": crate::store::MAX_EVENT_BYTES,
                "max_review_bytes": super::manager::REVIEW_BYTES,
                "max_reply_bytes": crate::client::MAX_RESPONSE,
            }
        })
    }

    pub(super) fn task_context(&self, task: &Task) -> bool {
        !task.writes.is_empty() && self.worker_context == WorkerContext::Task
    }

    pub(crate) fn worktrees(&self) -> bool {
        self.workspace != Workspace::Snapshot
    }

    pub(super) fn isolated(&self) -> bool {
        self.workspace == Workspace::Isolated
    }

    pub(crate) fn validate_request(&self, fresh: bool) -> Result<()> {
        if fresh && self.autonomy.is_some() {
            let mut expanded = self.clone();
            expanded.workspace = Workspace::Isolated;
            expanded.worker_context = WorkerContext::Task;
            // fresh supplies the pinned tool policy before enabling artifacts.
            expanded.worker_artifacts = false;
            expanded.validate()
        } else {
            self.validate()
        }
    }

    pub(crate) fn validate_result(&self) -> Result<()> {
        ensure!(
            self.autonomy != Some(Autonomy::TrustedLocal) || self.isolated(),
            "trusted_local requires isolated workspaces"
        );
        Ok(())
    }

    pub(crate) fn validate(&self) -> Result<()> {
        if let Some(budget) = self.run_budget {
            budget.validate()?;
        }
        ensure!(
            !self.isolated() || self.worker_context == WorkerContext::Task,
            "Isolated workspaces require task context"
        );
        ensure!(
            (1..=4).contains(&self.max_parallel),
            "Expected 1–4 parallel tasks"
        );
        ensure!(
            self.max_worker_bytes
                .is_none_or(|n| (MIN_WORKER_BYTES..=crate::memory::CEILING).contains(&n)),
            "Worker byte limit must be 1024–262144"
        );
        ensure!(
            !self.worker_artifacts || self.worker_tools.is_some(),
            "Private artifacts require worker tools"
        );
        if let Some(tools) = &self.worker_tools {
            ensure!(
                self.isolated(),
                "Worker tools require isolated task workspaces"
            );
            tools.validate()?;
        }
        for (provider, n) in &self.provider_limits {
            ensure!(
                matches!(provider.as_str(), "codex" | "claude" | "agy") && (1..=4).contains(n),
                "Expected a known CLI and a limit of 1–4 tasks"
            );
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub(super) struct Schedule {
    pub(super) policy: Policy,
    providers: BTreeMap<String, String>,
}

impl Graph {
    // Keep skill material and handoffs intact. Read-only analyses retain their
    // original read grant. Only partition the inputs of multi-file editors.
    pub(super) fn task_inputs(&self, task: &Task, mut v: Value) -> (String, usize) {
        if self
            .schedule
            .as_ref()
            .is_none_or(|s| !s.policy.task_context(task))
        {
            return (v.to_string(), 0);
        }
        let full_len = v.to_string().len();
        if let Some(source) = v.get_mut("source").and_then(Value::as_object_mut) {
            source.retain(|path, _| task.writes.contains(path));
        }
        if let Some(pending) = v.get_mut("create_files").and_then(Value::as_array_mut) {
            pending.retain(|path| task.writes.iter().any(|w| path == w));
        }
        let compact = v.to_string();
        let removed = full_len.saturating_sub(compact.len());
        (compact, removed)
    }

    pub(crate) fn bind_policy(&mut self, team: &[Agent], policy: Option<&Policy>) -> Result<()> {
        self.schedule = if let Some(p) = policy {
            p.validate()?;
            p.validate_result()?;
            Some(Schedule {
                policy: p.clone(),
                providers: team
                    .iter()
                    .filter(|a| a.role == "worker")
                    .map(|a| (a.name.clone(), a.provider.clone()))
                    .collect(),
            })
        } else {
            None
        };
        Ok(())
    }

    // Longest chain including the task. Recompute after dependency rewrites.
    pub(super) fn depths(&self) -> BTreeMap<&str, usize> {
        let mut result: BTreeMap<_, usize> =
            self.tasks.iter().map(|t| (t.id.as_str(), 1)).collect();
        for _ in 1..self.tasks.len() {
            let mut changed = false;
            for task in &self.tasks {
                let depth = result[task.id.as_str()] + 1;
                for dep in &task.depends_on {
                    if let Some(rank) = result.get_mut(dep.as_str())
                        && *rank < depth
                    {
                        *rank = depth;
                        changed = true;
                    }
                }
            }
            if !changed {
                break;
            }
        }
        result
    }

    pub(super) fn select<'a>(
        &'a self,
        ready: &mut Vec<&'a Task>,
        depths: &BTreeMap<&str, usize>,
    ) -> Result<()> {
        let schedule = self.schedule.as_ref();
        let prioritize = schedule.is_some_and(|s| s.policy.order == Order::CriticalPath);
        ready.sort_by_key(|t| {
            (
                std::cmp::Reverse(if prioritize { depths[t.id.as_str()] } else { 0 }),
                &t.id,
            )
        });
        let mut workers = HashSet::new();
        let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
        let mut selected = Vec::new();
        for task in ready.iter().copied() {
            let executor = self.executor(task);
            if workers.contains(executor) {
                continue;
            }
            if let Some(s) = schedule {
                if selected.len() == s.policy.max_parallel {
                    break;
                }
                let provider = s
                    .providers
                    .get(executor)
                    .context("Missing executor provider")?;
                let used = counts.entry(provider).or_default();
                if s.policy
                    .provider_limits
                    .get(provider)
                    .is_some_and(|n| *used >= *n)
                {
                    continue;
                }
                *used += 1;
            }
            workers.insert(executor);
            selected.push(task);
        }
        // Prioritize wave membership while preserving deterministic merge order.
        selected.sort_by_key(|t| &t.id);
        *ready = selected;
        Ok(())
    }
}

#[cfg(test)]
mod autonomy_tests {
    use super::*;

    #[test]
    fn autonomy_01_legacy_policy_bytes_are_unchanged() {
        let policy: Policy = serde_json::from_str("{}").unwrap();
        assert_eq!(
            serde_json::to_string(&policy).unwrap(),
            r#"{"max_parallel":4,"provider_limits":{},"order":"critical_path","worker_context":"full"}"#
        );
    }

    fn accepts(profile: &str) {
        let value = json!({"autonomy":profile,"workspace":"isolated","worker_context":"task"});
        let policy: Policy = serde_json::from_value(value).expect("known autonomy profile");
        policy.validate().unwrap();
        assert_eq!(serde_json::to_value(policy).unwrap()["autonomy"], profile);
    }
    #[test]
    fn autonomy_01_accepts_strict() {
        accepts("strict");
    }
    #[test]
    fn autonomy_01_accepts_balanced() {
        accepts("balanced");
    }
    #[test]
    fn autonomy_01_accepts_trusted_local() {
        accepts("trusted_local");
    }
    #[test]
    fn autonomy_01_rejects_malformed_values() {
        for value in [
            Value::Null,
            json!("unknown"),
            json!(true),
            json!({}),
            json!([]),
            json!(2),
        ] {
            assert!(serde_json::from_value::<Policy>(json!({"autonomy":value})).is_err());
        }
    }

    #[test]
    fn autonomy_02_request_validation_defers_fields_that_fresh_expands() {
        let policy: Policy =
            serde_json::from_value(json!({"autonomy":"trusted_local","workspace":"isolated"}))
                .unwrap();
        policy.validate_request(true).unwrap();
        assert!(policy.validate_request(false).is_err());
        let policy: Policy = serde_json::from_value(json!({"autonomy":"trusted_local"})).unwrap();
        policy.validate_request(true).unwrap();
        assert!(
            policy
                .validate_result()
                .unwrap_err()
                .to_string()
                .contains("trusted_local requires isolated workspaces")
        );
    }
    #[test]
    fn autonomy_02_trusted_requires_resulting_isolated_policy() {
        for workspace in ["snapshot", "git_worktree"] {
            let policy: Policy =
                serde_json::from_value(json!({"autonomy":"trusted_local","workspace":workspace}))
                    .expect("profile must deserialize before semantic validation");
            assert!(
                policy
                    .validate_result()
                    .unwrap_err()
                    .to_string()
                    .contains("trusted_local requires isolated workspaces")
            );
        }
    }
}
