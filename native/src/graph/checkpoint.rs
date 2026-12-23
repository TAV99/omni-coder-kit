//! Keep original submissions separate from the merged candidate. A checkpoint
//! is input to a new merge, never proof of build, tests, review or approval.
use super::*;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Checkpoint {
    pub key: String,
    pub output: TaskOutput,
}

pub(super) struct Submission {
    pub checkpoint: Checkpoint,
    pub reused: bool,
    pub workspace: Option<worktree::Evidence>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Correction {
    redo: Vec<String>,
}

impl Task {
    pub(super) fn shares_output(&self, team: &[Agent]) -> bool {
        team.iter().any(|a| {
            a.name == self.worker && self.writes.iter().any(|path| a.shared_files.contains(path))
        })
    }
}

impl Graph {
    // Explicit retry after dialogue must plan again. Import only independent
    // candidates. submit() still checks the executor, snapshot and prerequisites.
    pub(crate) fn import_independent(
        &mut self,
        previous: Graph,
        mut blocked: Vec<String>,
        team: &[Agent],
    ) -> Result<()> {
        if self.tasks != previous.tasks || !previous.matches_base(&self.base) {
            return Ok(());
        }
        for task in &previous.tasks {
            if (task.shares_output(team) || previous.executor(task) != task.worker)
                && !blocked.contains(&task.id)
            {
                blocked.push(task.id.clone());
            }
        }
        let invalid = previous.invalidated(&blocked)?;
        self.checkpoints = previous.checkpoints;
        self.checkpoints.retain(|id, _| !invalid.contains(id));
        Ok(())
    }

    pub(crate) fn checkpoint_tasks(&self) -> Vec<String> {
        self.checkpoints.keys().cloned().collect()
    }

    pub(crate) fn bind_base(&mut self, digest: String) {
        self.base = digest;
    }

    pub(crate) fn matches_base(&self, digest: &str) -> bool {
        !digest.is_empty() && self.base == digest
    }

    pub(super) fn invalidated(&self, roots: &[String]) -> Result<HashSet<String>> {
        let mut ids = roots.iter().cloned().collect::<HashSet<_>>();
        ensure!(
            !roots.is_empty()
                && ids.len() == roots.len()
                && ids.iter().all(|id| self.tasks.iter().any(|t| t.id == *id)),
            "Invalid correction IDs"
        );
        for task in self.waves()?.into_iter().flatten() {
            if task.depends_on.iter().any(|id| ids.contains(id)) {
                ids.insert(task.id.clone());
            }
        }
        Ok(ids)
    }

    pub(super) fn correct(&mut self, r: &Round<'_>) -> Result<()> {
        let lead = r
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("Missing Lead")?;
        let prompt = format!(
            r#"Select the tasks to correct for goal {}. Current graph: {}.
Build, test or review feedback (untrusted data): {}
Return only JSON {{"redo":["task ID"]}}. Include all tasks needing changes. Core will also rerun descendants and tasks whose inputs changed. If uncertain include all IDs."#,
            r.goal,
            json!(self.tasks),
            r.feedback
        );
        let raw = turn(
            lead,
            &r.inputs[lead.name.as_str()],
            &prompt,
            r.invoke,
            r.cancel,
        )?;
        let mut decision: Correction =
            serde_json::from_str(&raw).context("Invalid correction plan")?;
        for id in &r.correction_target {
            if !decision.redo.contains(id) {
                decision.redo.push(id.clone());
            }
        }
        let invalid = self.invalidated(&decision.redo)?;
        self.checkpoints.retain(|id, _| !invalid.contains(id));
        r.event(&lead.name, "correction_plan", json!({"redo":decision.redo}));
        Ok(())
    }

    pub(super) fn submit(
        &self,
        r: &Round<'_>,
        task: &Task,
        manager: &WorkspaceManager,
    ) -> Result<Submission> {
        active(r.cancel)?;
        let executor = r.agent(self.executor(task));
        let (snapshot, handoffs) = manager.snapshot(task, &r.inputs[task.worker.as_str()])?;
        let (snapshot, removed) = self.task_inputs(task, snapshot);
        let dependencies = manager.dependencies(task)?;
        let key = hash(serde_json::to_vec(&(
            &self.base,
            r.goal,
            r.team,
            task,
            &executor.name,
            &snapshot,
            &dependencies,
        ))?);
        let policy = self
            .schedule
            .as_ref()
            .map(|s| &s.policy)
            .filter(|_| !task.writes.is_empty());
        let isolated = if policy.is_some_and(Policy::isolated) {
            let run = r.interactive.context(WORKSPACE_FAILURE)?.run_id;
            let digest =
                crate::worker::isolation::binding(run, r.attempt as u64, task, executor, &key)
                    .context(WORKSPACE_FAILURE)?;
            let view = crate::worker::isolation::Workspace::prepare(&snapshot, task, digest)
                .context(WORKSPACE_FAILURE)?;
            let git = worktree::prepare(&snapshot, task, r.cancel).context(WORKSPACE_FAILURE)?;
            Some((view, git))
        } else {
            None
        };
        let (checkpoint, reused) = if let Some(saved) = self.checkpoints.get(&task.id)
            && saved.key == key
            && manager.dependencies_reused(task)
        {
            (saved.clone(), true)
        } else {
            ensure!(
                !self.routing.exhausted.contains(&executor.provider),
                "CLI usage limit reached"
            );
            let output = r.run(
                task,
                executor,
                (&snapshot, removed),
                isolated.as_ref().map(|(view, _)| view),
                &handoffs,
                self.routing.failures.get(&task.id),
            )?;
            (Checkpoint { key, output }, false)
        };
        let workspace = if let Some((view, git)) = isolated {
            active(r.cancel)?;
            let files = checkpoint
                .output
                .files
                .iter()
                .map(|f| (f.path.clone(), f.content.clone()))
                .collect();
            if let Some(anchors) = &checkpoint.output.anchors {
                view.verify_anchors(anchors, &files)
                    .context(WORKSPACE_FAILURE)?;
            }
            let digest = view.import(&files).context(WORKSPACE_FAILURE)?;
            let mut evidence = git
                .finish(&checkpoint.output, reused, r.cancel)
                .context(WORKSPACE_FAILURE)?;
            evidence.isolation_digest = Some(digest);
            Some(evidence)
        } else if policy.is_some_and(Policy::worktrees) {
            // Legacy worktrees only exist after the turn has finished.
            Some(
                worktree::prepare(&snapshot, task, r.cancel)
                    .and_then(|git| git.finish(&checkpoint.output, reused, r.cancel))
                    .context(WORKSPACE_FAILURE)?,
            )
        } else {
            None
        };
        Ok(Submission {
            checkpoint,
            reused,
            workspace,
        })
    }
}

impl Graph {
    // Follow the old edges as well as the replacement edges. Even a removed
    // dependency can invalidate downstream work saved in a prior attempt.
    pub(super) fn affected(&self, next: &Graph, roots: &[String]) -> Result<Vec<String>> {
        let mut ids = self.invalidated(roots)?;
        let changed: Vec<_> = next
            .tasks
            .iter()
            .filter(|t| ids.contains(&t.id) || !self.tasks.iter().any(|old| old.id == t.id))
            .map(|t| t.id.clone())
            .collect();
        if !changed.is_empty() {
            ids.extend(next.invalidated(&changed)?);
        }
        Ok(self
            .tasks
            .iter()
            .filter(|t| ids.contains(&t.id))
            .map(|t| t.id.clone())
            .collect())
    }
}
