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

impl Policy {
    pub(super) fn task_context(&self, task: &Task) -> bool {
        !task.writes.is_empty() && self.worker_context == WorkerContext::Task
    }

    pub(crate) fn worktrees(&self) -> bool {
        self.workspace != Workspace::Snapshot
    }

    pub(super) fn isolated(&self) -> bool {
        self.workspace == Workspace::Isolated
    }

    pub(crate) fn validate(&self) -> Result<()> {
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
                .is_none_or(|n| (1024..=crate::memory::CEILING).contains(&n)),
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
