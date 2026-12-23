//! The same reducer backs the live graph view and verifies persisted work at approval.
use super::*;
#[path = "replan_replay.rs"]
mod structural;

#[derive(Default)]
pub(crate) struct Replay {
    profile_review: Option<Value>,
    profile_gate: Option<Value>,
    profile_decisions: HashSet<u64>,
    profile_targets: Vec<String>,
    profile_human_last: bool,
    profile_human_round: Option<u64>,
    profile_failure: Option<&'static str>,
    profile_budget: crate::run_budget::Usage,
    profile_retry: bool,
    profile_test_retry: bool,
    run_id: i64,
    structural: bool,
    policy: Option<Policy>,
    requests: HashSet<String>,
    change: Option<Value>,
    preview: Option<(Value, Option<Graph>)>,
    last_wave: usize,
    quota_probes: HashSet<String>,
    quota_waits: HashSet<String>,
    steer_request: Option<Value>,
    steer_proposal: Option<Value>,
    steer_accepted: bool,
    plan: Option<Graph>,
    selections: Files,
    attempt: u64,
    state: BTreeMap<String, String>,
    waves: BTreeMap<String, usize>,
    task_attempts: BTreeMap<String, u64>,
    handoffs: Files,
    reasons: Files,
    digests: Files,
    shared: BTreeMap<String, Value>,
    merged: Option<String>,
    retry: bool,
    previous: BTreeMap<String, Checkpoint>,
    reused: Files,
    restored: Files,
    correction: bool,
    recovery_enabled: bool,
    quota: std::collections::BTreeSet<String>,
}
impl Replay {
    pub(crate) fn profile_correction_choice(&self) -> Option<Value> {
        let profile = self.policy.as_ref()?.autonomy?;
        if self.profile_human_last || self.profile_decisions.contains(&self.attempt) || !self.retry
        {
            return None;
        }
        correction_choice(
            profile,
            self.profile_review.as_ref()?,
            &self.plan.as_ref()?.tasks,
            self.attempt,
        )
    }
    fn profile_record(
        &mut self,
        team: &[Agent],
        phase: &str,
        actor: &str,
        kind: &str,
        text: &str,
    ) -> Result<()> {
        let profile = self.policy.as_ref().and_then(|p| p.autonomy);
        if kind == "correction_requested" && actor == "Core" {
            ensure!(
                profile.is_some(),
                "Core correction requires frozen autonomy"
            );
        }
        let Some(profile) = profile else {
            return Ok(());
        };
        match kind {
            "workspace_opened" => {
                if self.attempt > 0 && profile.corrects() {
                    ensure!(
                        !self
                            .profile_human_round
                            .is_some_and(|round| self.attempt > round),
                        "Human last round already used"
                    );
                    if self.profile_failure == Some("needs_fix") {
                        ensure!(
                            self.profile_decisions.contains(&self.attempt),
                            "Review correction requires a decision"
                        );
                    } else {
                        ensure!(
                            self.attempt <= 2 && !self.profile_human_last,
                            "Automatic correction limit"
                        );
                    }
                }
                if self.attempt > 0
                    && self.profile_failure == Some("test")
                    && self.policy.as_ref().and_then(|p| p.run_budget).is_some()
                {
                    ensure!(
                        self.profile_test_retry,
                        "Missing test retry budget reservation"
                    );
                }
                self.profile_test_retry = false;
                self.profile_review = None;
                self.profile_gate = None;
                self.profile_retry = false;
            }
            "needs_fix" => {
                ensure!(
                    phase == "check"
                        && team.iter().any(|a| a.role == "reviewer" && a.name == actor),
                    "Invalid NEEDS_FIX author"
                );
                self.profile_failure = Some("needs_fix");
            }
            "tests_failed" | "build_failed" => {
                ensure!(actor == "Core", "Invalid test retry author");
                self.profile_failure = Some("test");
            }
            "run_budget_reserved" => {
                ensure!(actor == "Core", "Invalid budget author");
                let value: Value = serde_json::from_str(text)?;
                if value["reason"] == "profile_correction" || value["reason"] == "test_correction" {
                    let limits = self
                        .policy
                        .as_ref()
                        .and_then(|p| p.run_budget)
                        .context("Unbudgeted reservation")?;
                    let before = self.profile_budget.report(limits)?;
                    ensure!(
                        !(self.profile_retry || self.profile_test_retry)
                            && value["calls_reserved"] == before["calls_reserved"]
                            && value["auto_retries_reserved"].as_u64()
                                == before["auto_retries_reserved"].as_u64().map(|n| n + 1),
                        "Invalid correction budget debit"
                    );
                }
                self.profile_budget
                    .observe(serde_json::from_value(value.clone())?);
                if let Some(limits) = self.policy.as_ref().and_then(|p| p.run_budget) {
                    self.profile_budget.report(limits)?;
                }
                if value["reason"] == "profile_correction" {
                    self.profile_retry = true;
                }
                if value["reason"] == "test_correction" {
                    self.profile_test_retry = true;
                }
            }
            "structured_review" => {
                ensure!(
                    phase == "check"
                        && team.iter().any(|a| a.role == "reviewer" && a.name == actor),
                    "Invalid review author"
                );
                self.profile_review = Some(serde_json::from_str(text)?);
            }
            "awaiting_input" | "correction_proposed" => {
                let gate: Value = serde_json::from_str(text)?;
                if gate["kind"] == "correction" {
                    ensure!(
                        actor == "Core" && gate["version"] == self.attempt,
                        "Invalid correction gate"
                    );
                    self.profile_gate = Some(gate);
                }
            }
            "correction_requested" => {
                let value: Value = serde_json::from_str(text)?;
                ensure!(
                    phase == "check"
                        && self.retry
                        && !self.profile_human_last
                        && !self.profile_decisions.contains(&self.attempt),
                    "Duplicate or out of order correction"
                );
                if actor == "Core" {
                    let expected = self
                        .profile_correction_choice()
                        .context("Unauthorized Core correction")?;
                    ensure!(
                        value == expected,
                        "Invalid profile correction targets or order"
                    );
                    ensure!(
                        self.policy.as_ref().and_then(|p| p.run_budget).is_none()
                            || self.profile_retry,
                        "Missing correction budget reservation"
                    );
                    self.profile_targets = serde_json::from_value(value["task_ids"].clone())?;
                    self.profile_retry = false;
                } else {
                    ensure!(
                        actor == "Human" && value.get("decided_by").is_none(),
                        "Invalid correction author"
                    );
                    let gate = self
                        .profile_gate
                        .as_ref()
                        .context("No human correction gate")?;
                    let findings = gate["findings"].as_array().context("Missing findings")?;
                    let selected = value["finding_ids"]
                        .as_array()
                        .context("Missing finding IDs")?;
                    let tasks = &self.plan.as_ref().context("Missing task graph")?.tasks;
                    let has_task = |id: &Value| tasks.iter().any(|t| *id == t.id);
                    let mut seen = HashSet::new();
                    ensure!(
                        has_task(&value["task_id"])
                            && value["version"] == self.attempt
                            && !selected.is_empty()
                            && selected.iter().all(|id| seen.insert(id)
                                && findings.iter().any(|f| f["id"] == *id
                                    && (f["task_id"] == value["task_id"]
                                        || !has_task(&f["task_id"])))),
                        "Invalid human correction"
                    );
                    self.profile_targets =
                        vec![value["task_id"].as_str().context("Missing task")?.into()];
                    self.profile_human_last = profile.corrects();
                    if profile.corrects() {
                        self.profile_human_round = Some(self.attempt);
                    }
                }
                self.profile_decisions.insert(self.attempt);
            }
            _ => {}
        }
        Ok(())
    }
    pub fn record(
        &mut self,
        team: &[Agent],
        phase: &str,
        worker: &str,
        kind: &str,
        text: &str,
    ) -> Result<()> {
        self.profile_record(team, phase, worker, kind, text)?;
        if kind.starts_with("replan_") {
            return self.structural_event(team, phase, worker, kind, serde_json::from_str(text)?);
        }
        if self.preview.is_some() {
            ensure!(
                !matches!(
                    kind,
                    "task_started"
                        | "task_completed"
                        | "graph_revised"
                        | "workspace_merged"
                        | "steer_requested"
                        | "workspace_opened"
                        | "quota_retry_claimed"
                        | "quota_wait_started"
                        | "cli_observation"
                ),
                "Pending structural proposal"
            );
        }
        if self.structural && matches!(kind, "quota_wait_started" | "quota_wait_ended") {
            let v: Value = serde_json::from_str(text)?;
            let id = v["wait_id"].as_str().context("Missing quota wait ID")?;
            ensure!(worker == "Core", "Invalid quota wait author");
            if kind == "quota_wait_started" {
                ensure!(
                    self.quota_waits.insert(id.to_owned()),
                    "Duplicate quota wait"
                );
            } else {
                ensure!(self.quota_waits.remove(id), "Unknown quota wait");
            }
        }
        if kind == "quota_retry_claimed" {
            let v: Value = serde_json::from_str(text)?;
            ensure!(worker == "Core", "Invalid quota claim author");
            let provider = v["provider"].as_str().context("Missing provider")?;
            self.quota.remove(provider);
            if let Some(graph) = &mut self.plan {
                graph.routing.exhausted.remove(provider);
            }
            if let Some(id) = v["task_id"].as_str() {
                ensure!(
                    v["role"] == "worker" && self.state.get(id).is_some_and(|s| s == "failed"),
                    "Invalid quota retry task"
                );
                self.quota_probes.insert(id.into());
            }
            return Ok(());
        }
        if kind == "quota_wait_ended" {
            let v: Value = serde_json::from_str(text)?;
            if matches!(v["state"].as_str(), Some("failed" | "aborted")) {
                let provider = v["provider"].as_str().context("Missing provider")?;
                self.quota.insert(provider.into());
                if let Some(graph) = &mut self.plan {
                    graph.routing.exhausted.insert(provider.into());
                }
                self.quota_probes.clear();
            }
            return Ok(());
        }
        if kind.starts_with("steer_") {
            let value: Value = serde_json::from_str(text)?;
            let graph = self.plan.as_mut().context("Missing graph for steering")?;
            match kind {
                "steer_requested" => {
                    let id = value["task_id"].as_str().context("Missing target")?;
                    ensure!(
                        worker == "Human"
                            && self.steer_request.is_none()
                            && self.change.is_none()
                            && self.state.get(id).is_some_and(|s| s == "queued")
                            && self.merged.is_none()
                            && self.task_attempts.get(id).copied().unwrap_or(0) == 0
                            && value["base_revision"] == graph.routing.revision
                            && graph
                                .tasks
                                .iter()
                                .any(|t| t.id == id && value["before"] == t.task)
                            && value["base_digest"] == graph.steer_base(),
                        "Invalid steering request"
                    );
                    self.steer_request = Some(value);
                }
                "steer_proposed" => {
                    let request = self.steer_request.as_ref().context("Missing request")?;
                    let mut hashed = value.clone();
                    hashed
                        .as_object_mut()
                        .context("Invalid proposal")?
                        .remove("proposal_digest");
                    ensure!(
                        team.iter().any(|a| a.role == "lead" && a.name == worker)
                            && value["request_id"] == request["request_id"]
                            && value["task_id"] == request["task_id"]
                            && value["before"] == request["before"]
                            && value["base_digest"] == graph.steer_base()
                            && value["proposal_digest"] == hash(hashed.to_string()),
                        "Invalid steering proposal"
                    );
                    self.steer_proposal = Some(value);
                }
                "steer_decided" => {
                    let proposal = self.steer_proposal.as_ref().context("Missing proposal")?;
                    ensure!(
                        worker == "Human"
                            && value["request_id"] == proposal["request_id"]
                            && value["version"] == proposal["version"]
                            && value["proposal_digest"] == proposal["proposal_digest"],
                        "Invalid steering decision"
                    );
                    match value["decision"].as_str() {
                        Some("accept") => self.steer_accepted = true,
                        Some("reject") => {
                            self.steer_request = None;
                            self.steer_proposal = None;
                        }
                        _ => bail!("Unknown steering decision"),
                    }
                }
                "steer_applied" => {
                    ensure!(
                        worker == "Core"
                            && self.steer_accepted
                            && self.steer_proposal.as_ref() == Some(&value),
                        "Unapproved steering apply"
                    );
                    let id = value["task_id"].as_str().context("Missing target")?;
                    ensure!(
                        self.state.get(id).is_some_and(|s| s == "queued"),
                        "Steering target already started"
                    );
                    let invalid = graph.invalidated(&[id.into()])?;
                    graph.steer_apply(&value)?;
                    self.previous.retain(|id, _| !invalid.contains(id));
                    self.steer_request = None;
                    self.steer_proposal = None;
                    self.steer_accepted = false;
                }
                "steer_expired" => {
                    ensure!(
                        worker == "Core"
                            && self
                                .steer_request
                                .as_ref()
                                .is_some_and(|r| r["request_id"] == value["request_id"]),
                        "Invalid expiration"
                    );
                    self.steer_request = None;
                    self.steer_proposal = None;
                    self.steer_accepted = false;
                }
                _ => bail!("Unknown steering event"),
            }
            return Ok(());
        }
        if kind == "cli_observation" {
            let observation: Value = serde_json::from_str(text)?;
            if observation["outcome"] == "quota" {
                self.quota.insert(
                    observation["provider"]
                        .as_str()
                        .context("Missing provider")?
                        .into(),
                );
            }
            return Ok(());
        }
        if kind == "recovery_selected" {
            let choice: Value = serde_json::from_str(text)?;
            ensure!(worker == "Human", "Invalid selection author");
            self.selections.insert(
                choice["task_id"].as_str().context("Missing task")?.into(),
                choice["worker"].as_str().context("Missing worker")?.into(),
            );
            return Ok(());
        }
        if kind == "task_graph" {
            ensure!(
                self.plan.is_none()
                    && phase == "plan"
                    && team.iter().any(|a| a.role == "lead" && a.name == worker),
                "Invalid graph author"
            );
            let mut plan = Graph::parse(text, team)?;
            plan.bind_policy(team, self.policy.as_ref())?;
            for (n, wave) in plan.waves()?.iter().enumerate() {
                for t in wave {
                    self.waves.insert(t.id.clone(), n + 1);
                    self.state.insert(t.id.clone(), "queued".into());
                }
            }
            self.plan = Some(plan);
            return Ok(());
        }
        if !matches!(
            kind,
            "assignment"
                | "workspace_opened"
                | "correction_plan"
                | "task_reused"
                | "graph_revised"
                | "task_started"
                | "task_completed"
                | "task_blocked"
                | "task_failed"
                | "file_overlap"
                | "conflict_detected"
                | "file_merged"
                | "workspace_merged"
                | "proposal"
                | "build_failed"
                | "tests_failed"
                | "needs_fix"
        ) {
            return Ok(());
        }
        let graph = self.plan.as_mut().context("Missing task graph")?;
        match kind {
            "assignment" => {
                ensure!(
                    graph.assignment(worker) == text,
                    "Assignment differs from the task graph"
                );
                return Ok(());
            }
            "proposal" => {
                ensure!(
                    self.merged.is_some() && !self.retry,
                    "Proposal precedes workspace merge"
                );
                return Ok(());
            }
            "build_failed" | "tests_failed" | "needs_fix" => {
                ensure!(self.merged.is_some() && !self.retry, "Unexpected retry");
                self.retry = true;
                return Ok(());
            }
            _ => {}
        }
        let value: Value = serde_json::from_str(text)?;
        let attempt = self.attempt + u64::from(kind == "workspace_opened");
        ensure!(
            phase == if attempt == 1 { "cook" } else { "fix" },
            "Unexpected graph phase"
        );
        if kind == "workspace_opened" {
            ensure!(
                worker == "Core"
                    && (self.attempt == 0 || self.retry)
                    && value["attempt"] == self.attempt + 1
                    && (self.attempt < 3
                        || self.attempt == 3
                            && self.profile_human_last
                            && self.profile_decisions.contains(&self.attempt)),
                "Invalid workspace attempt"
            );
            self.recovery_enabled = value.get("base").is_some();
            let base = value["base"].as_str().unwrap_or_default();
            ensure!(
                self.attempt == 0 || graph.base == base,
                "Workspace base changed"
            );
            graph.base = base.into();
            if let Some(restored) = value.get("restored") {
                ensure!(self.attempt == 0 && !base.is_empty(), "Unexpected restore");
                for (id, record) in restored.as_object().context("Invalid restore manifest")? {
                    let task = graph
                        .tasks
                        .iter()
                        .find(|t| &t.id == id)
                        .context("Unknown restored task")?;
                    let name = record["executor"]
                        .as_str()
                        .context("Missing restored executor")?
                        .to_owned();
                    ensure!(
                        graph.choices(task, team, false).contains(&name),
                        "Unauthorized restored executor"
                    );
                    if name != task.worker {
                        graph.routing.executors.insert(id.clone(), name);
                    }
                    self.restored.insert(
                        id.clone(),
                        record["digest"]
                            .as_str()
                            .context("Missing restored checksum")?
                            .into(),
                    );
                }
            }
            self.last_wave = 0;
            graph.routing.failures.clear();
            self.previous = std::mem::take(&mut graph.checkpoints);
            self.reused.clear();
            self.correction = false;
            self.attempt += 1;
            self.state.values_mut().for_each(|s| *s = "queued".into());
            for (n, wave) in graph.waves()?.iter().enumerate() {
                for task in wave {
                    self.waves.insert(task.id.clone(), n + 1);
                }
            }
            self.retry = false;
            self.shared.clear();
            self.digests.clear();
            self.handoffs.clear();
            self.reasons.clear();
            self.merged = None;
            return Ok(());
        }
        ensure!(
            self.attempt > 0 && self.merged.is_none(),
            "No open task workspace"
        );
        if kind == "correction_plan" {
            ensure!(
                self.attempt > 1
                    && !self.correction
                    && self.state.values().all(|s| s == "queued")
                    && team.iter().any(|a| a.role == "lead" && a.name == worker),
                "Invalid correction plan"
            );
            let roots: Vec<String> = serde_json::from_value(value["redo"].clone())?;
            ensure!(
                self.profile_targets.iter().all(|id| roots.contains(id)),
                "Correction omitted a selected target"
            );
            self.profile_targets.clear();
            let invalid = graph.invalidated(&roots)?;
            self.previous.retain(|id, _| !invalid.contains(id));
            self.correction = true;
            return Ok(());
        }
        if kind == "task_reused" {
            let id = value["id"].as_str().context("Missing reuse ID")?;
            let key = value["key"].as_str().context("Missing checkpoint key")?;
            ensure!(
                worker == "Core"
                    && self.state.get(id).is_some_and(|s| s == "running")
                    && ((self.attempt == 1 && self.restored.contains_key(id))
                        || (self.correction
                            && self.previous.get(id).is_some_and(|s| s.key == key)))
                    && graph.tasks.iter().find(|t| t.id == id).is_some_and(|t| t
                        .depends_on
                        .iter()
                        .all(|dep| self.reused.contains_key(dep)))
                    && self.reused.insert(id.into(), key.into()).is_none(),
                "Invalid task reuse"
            );
            return Ok(());
        }
        if kind == "graph_revised" {
            let authorized = if self.selections.is_empty() {
                team.iter().any(|a| a.role == "lead" && worker == a.name)
            } else {
                worker == "Human"
                    && value["changes"].as_array().is_some_and(|changes| {
                        changes.len() == self.selections.len()
                            && changes.iter().all(|d| {
                                d.get("depends_on").is_none()
                                    && d["id"]
                                        .as_str()
                                        .and_then(|id| self.selections.get(id))
                                        .is_some_and(|name| d["worker"] == *name)
                            })
                    })
            };
            self.selections.clear();
            ensure!(
                authorized
                    && self
                        .state
                        .values()
                        .all(|s| matches!(s.as_str(), "failed" | "queued" | "completed")),
                "Invalid recovery author or timing"
            );
            let mut done = HashSet::new();
            let mut failed = Files::new();
            let mut current = 0;
            for (id, status) in &self.state {
                match status.as_str() {
                    "completed" => {
                        done.insert(id.clone());
                    }
                    "failed" => {
                        failed.insert(id.clone(), self.reasons[id].clone());
                        current = self.waves[id];
                    }
                    _ => {}
                }
            }
            ensure!(
                self.waves
                    .iter()
                    .all(|(id, w)| *w > current || self.state[id] != "queued"),
                "Incomplete wave"
            );
            let rev: Revision = serde_json::from_value(value)?;
            graph.routing.exhausted.extend(self.quota.iter().cloned());
            *graph = graph.revised(team, &done, &failed, &rev)?;
            for (n, wave) in graph.remaining(&done)?.iter().enumerate() {
                for t in wave {
                    self.state.insert(t.id.clone(), "queued".into());
                    self.reasons.remove(&t.id);
                    self.waves.insert(t.id.clone(), current + n + 1);
                }
            }
            return Ok(());
        }
        if kind == "workspace_merged" {
            ensure!(
                worker == "Core"
                    && self.change.is_none()
                    && self.state.values().all(|s| s == "completed")
                    && value["files"] == self.digests.len(),
                "Incomplete workspace"
            );
            for path in team.iter().flat_map(|a| &a.shared_files) {
                ensure!(
                    self.shared
                        .get(path)
                        .is_some_and(|v| v["status"] == "resolved"),
                    "Unresolved file conflict"
                );
            }
            self.merged = Some(
                value["digest"]
                    .as_str()
                    .context("Missing workspace digest")?
                    .to_string(),
            );
            return Ok(());
        }
        if matches!(kind, "file_overlap" | "conflict_detected" | "file_merged") {
            let path = value["path"].as_str().context("Missing overlap path")?;
            let first = value["first"].as_str().context("Missing first ID")?;
            let second = value["second"].as_str().context("Missing second ID")?;
            ensure!(
                worker == "Core"
                    && self.state.get(first).is_some_and(|s| s == "completed")
                    && self.state.get(second).is_some_and(|s| s == "running")
                    && graph
                        .tasks
                        .iter()
                        .filter(|t| (t.id == first || t.id == second)
                            && t.writes.iter().any(|p| p == path))
                        .count()
                        == 2,
                "Unauthorized merge"
            );
            let previous = self.shared.get(path);
            let status = match kind {
                "file_overlap" => {
                    ensure!(previous.is_none(), "Duplicate overlap");
                    "overlap"
                }
                "conflict_detected" => {
                    ensure!(
                        previous.is_some_and(|v| v["status"] == "overlap"),
                        "Untracked conflict"
                    );
                    "conflict"
                }
                _ => {
                    ensure!(
                        previous.is_some_and(|v| (v["status"] == "overlap"
                            && value["method"] == "three_way")
                            || (v["status"] == "conflict" && value["method"] == "editor")),
                        "Invalid conflict resolution"
                    );
                    "resolved"
                }
            };
            let mut entry = value.clone();
            entry["status"] = json!(status);
            self.shared.insert(path.to_owned(), entry);
            return Ok(());
        }
        let id = value["id"].as_str().context("Missing task ID")?;
        let task = graph
            .tasks
            .iter()
            .find(|t| t.id == id && graph.executor(t) == worker)
            .context("Task owner mismatch")?;
        let old = &self.state[id];
        let state = match kind {
            "task_started" => {
                let wave = self.waves[id];
                self.last_wave = wave;
                ensure!(
                    (old == "queued" || (old == "failed" && self.quota_probes.remove(id)))
                        && value["wave"] == wave
                        && self
                            .waves
                            .iter()
                            .all(|(key, w)| *w >= wave || self.state[key] == "completed"),
                    "Task ran before dependencies"
                );
                *self.task_attempts.entry(id.into()).or_default() += 1;
                "running"
            }
            "task_failed" => {
                ensure!(old == "running", "Invalid failure");
                self.reused.remove(id);
                self.shared.retain(|_, v| v["second"] != id);
                if value["reason"] == "quota" {
                    let agent = team
                        .iter()
                        .find(|a| a.name == worker)
                        .context("No executor")?;
                    graph.routing.exhausted.insert(agent.provider.clone());
                }
                "failed"
            }
            "task_blocked" => {
                ensure!(old == "queued", "Invalid blocked task");
                "blocked"
            }
            "task_completed" => {
                ensure!(old == "running", "Unstarted task");
                let digests: Files = serde_json::from_value(value["files"].clone())?;
                ensure!(
                    digests.len() == task.writes.len(),
                    "Task evidence incomplete"
                );
                for path in &task.writes {
                    let digest = digests.get(path).context("Missing task output")?;
                    if self.digests.insert(path.clone(), digest.clone()).is_some() {
                        ensure!(
                            self.shared.get(path).is_some_and(
                                |v| v["status"] == "resolved" && v["digest"] == *digest
                            ),
                            "Missing shared-file resolution"
                        );
                    }
                }
                let summary = value["summary"].as_str().context("Missing task handoff")?;
                ensure!(!summary.trim().is_empty(), "Empty task handoff");
                let artifacts = self.policy.as_ref().is_some_and(|p| p.worker_artifacts);
                let unavailable = artifacts && value.get("artifact") == Some(&Value::Null);
                let staged =
                    !task.writes.is_empty() && self.policy.as_ref().is_some_and(Policy::worktrees);
                ensure!(
                    value.get("workspace").is_some() == staged
                        && value.get("workspace_digest").is_some() == staged
                        && (!staged || unavailable || value.get("checkpoint").is_some()),
                    WORKSPACE_FAILURE
                );
                if let Some(saved) = value.get("checkpoint") {
                    let checkpoint: Checkpoint = serde_json::from_value(saved.clone())?;
                    let output = TaskOutput::parse(
                        &serde_json::to_string(&checkpoint.output)?,
                        task,
                        artifacts,
                    )?;
                    ensure!(
                        checkpoint.key.len() == 64
                            && output.summary == summary
                            && output.files.iter().all(|file| digests[&file.path]
                                == hash(&file.content)
                                || self.shared.get(&file.path).is_some_and(
                                    |v| v["second"] == id && v["status"] == "resolved"
                                )),
                        "Checkpoint disagrees with task completion"
                    );
                    if staged {
                        let expected = if self.policy.as_ref().is_some_and(Policy::isolated) {
                            let executor = team
                                .iter()
                                .find(|a| a.name == worker)
                                .context(WORKSPACE_FAILURE)?;
                            Some(crate::worker::isolation::binding(
                                self.run_id,
                                self.attempt,
                                task,
                                executor,
                                &checkpoint.key,
                            )?)
                        } else {
                            None
                        };
                        worktree::verify(
                            &value,
                            &checkpoint,
                            self.reused.contains_key(id),
                            expected,
                        )?;
                    }
                    if let Some(key) = self.reused.get(id) {
                        if self.attempt == 1 {
                            ensure!(
                                self.restored.get(id)
                                    == Some(&hash(serde_json::to_vec(&checkpoint)?)),
                                "Changed restored checkpoint"
                            );
                        }
                        ensure!(
                            *key == checkpoint.key
                                && (self.attempt == 1
                                    || self.previous.get(id).is_some_and(|c| json!(c) == *saved)),
                            "Changed reused checkpoint"
                        );
                    }
                    graph.checkpoints.insert(id.into(), checkpoint);
                } else {
                    ensure!(
                        unavailable || !self.reused.contains_key(id),
                        "Missing reused output"
                    );
                    if unavailable {
                        self.restored.remove(id);
                        self.previous.remove(id);
                    }
                }
                self.handoffs.insert(id.into(), summary.into());
                "completed"
            }
            _ => unreachable!(),
        };
        if matches!(state, "failed" | "blocked") {
            self.reasons.insert(
                id.into(),
                value["reason"]
                    .as_str()
                    .context("Missing task failure reason")?
                    .into(),
            );
        }
        self.state.insert(id.into(), state.into());
        Ok(())
    }
    pub fn resume(self) -> Option<Box<Graph>> {
        let graph = self.plan?;
        if self.merged.is_some()
            || self.attempt != 1
            || graph.checkpoints.is_empty()
            || graph.base.is_empty()
        {
            return None;
        }
        Some(Self::reset_for_child(graph, self.policy.as_ref()))
    }

    // A second crash can interrupt the first wave before a restored output
    // has been emitted again. Accept only the exact checkpoint recorded by
    // the new workspace. Corrections have their own invalidation rules.
    pub fn missing_restores(&self) -> bool {
        self.attempt == 1
            && self.plan.as_ref().is_some_and(|graph| {
                self.restored
                    .keys()
                    .any(|id| !graph.checkpoints.contains_key(id))
            })
    }

    pub fn fill_restores(&mut self, prior: Self) -> Result<()> {
        ensure!(self.attempt == 1, "Cannot restore across a correction");
        let graph = self.plan.as_mut().context("Missing graph")?;
        if let Some(prior) = prior.recover() {
            for (id, saved) in prior.checkpoints {
                if let Some(expected) = self.restored.get(&id)
                    && hash(serde_json::to_vec(&saved)?) == *expected
                {
                    graph.checkpoints.entry(id).or_insert(saved);
                }
            }
        }
        Ok(())
    }

    // A crash may occur after a merge or during a correction. Only carry
    // previous outputs forward after the correction roots were invalidated.
    pub fn recover(self) -> Option<Box<Graph>> {
        let mut graph = self.plan?;
        if graph.base.is_empty() {
            return None;
        }
        if self.correction {
            for (id, saved) in self.previous {
                graph.checkpoints.entry(id).or_insert(saved);
            }
        }
        Some(Self::reset_for_child(graph, self.policy.as_ref()))
    }

    fn reset_for_child(mut graph: Graph, policy: Option<&Policy>) -> Box<Graph> {
        // Advertise only a closed set of reusable tasks. Descendants of
        // missing receipts must not inherit handoffs from the interrupted run.
        if policy.is_some_and(|p| p.worker_artifacts) {
            let missing = graph
                .tasks
                .iter()
                .filter(|t| !graph.checkpoints.contains_key(&t.id))
                .map(|t| t.id.clone())
                .collect::<Vec<_>>();
            if !missing.is_empty() {
                match graph.invalidated(&missing) {
                    Ok(ids) => graph.checkpoints.retain(|id, _| !ids.contains(id)),
                    Err(_) => graph.checkpoints.clear(),
                }
            }
        }
        // An explicit retry is a new run. No quota assumptions or retry
        // counters cross the boundary. Revalidate every saved input on use.
        graph
            .routing
            .executors
            .retain(|id, _| graph.checkpoints.contains_key(id));
        graph.routing.revision = 0;
        graph.routing.exhausted.clear();
        graph.structure = Default::default();
        graph.routing.failures.clear();
        Box::new(graph)
    }

    pub fn verify(&self, changes: &Files) -> Result<()> {
        ensure!(
            !self.retry
                && self.change.is_none()
                && self.merged.as_deref() == Some(&hash(serde_json::to_vec(changes)?))
                && self.digests.len() == changes.len()
                && changes
                    .iter()
                    .all(|(p, s)| self.digests.get(p) == Some(&hash(s))),
            "Graph evidence does not match the tested workspace"
        );
        Ok(())
    }
    pub fn view(&self, id: i64, status: &str) -> Value {
        // Pre-recovery recordings have no workspace base. Preserve their wire shape.
        let topology = self.attempt == 0 || self.recovery_enabled;
        let depths = self
            .plan
            .as_ref()
            .filter(|_| self.policy.is_some())
            .map(Graph::depths);
        let tasks = self
            .plan
            .iter()
            .flat_map(|g| g.tasks.iter().map(move |t| (g, t)))
            .map(|(graph, t)| {
                let mut v = json!(t);
                if let Some(d) = &depths {
                    v["critical_depth"] = json!(d[t.id.as_str()]);
                }
                if self.recovery_enabled {
                    v["task_attempt"] =
                        json!(self.task_attempts.get(&t.id).copied().unwrap_or_default());
                    v["executor"] = json!(graph.executor(t));
                    v["reused"] = json!(self.reused.contains_key(&t.id));
                }
                let s = self.state[&t.id].as_str();
                let terminal = matches!(status, "failed" | "cancelled" | "interrupted");
                v["status"] = json!(if terminal && matches!(s, "running" | "queued") {
                    "blocked"
                } else {
                    s
                });
                v["wave"] = json!(self.waves[&t.id]);
                if topology {
                    v["blocked_by"] = json!(
                        t.depends_on
                            .iter()
                            .filter(|dep| self.state[*dep] != "completed")
                            .collect::<Vec<_>>()
                    );
                }
                v["summary"] = json!(self.handoffs.get(&t.id));
                if let Some(reason) = self.reasons.get(&t.id) {
                    v["reason"] = json!(reason);
                }
                v
            })
            .collect::<Vec<_>>();
        let mut view = json!({"id":id,"status":status,"attempt":self.attempt,"tasks":tasks,
            "shared_files":self.shared,"workspace_digest":self.merged});
        if let Some(policy) = &self.policy {
            view["execution_policy"] = json!(policy);
        }
        if self.structural
            && let Some(graph) = &self.plan
        {
            view["graph_version"] = json!(graph.graph_version());
        }
        if topology {
            let mut groups: BTreeMap<usize, Vec<&String>> = BTreeMap::new();
            for (task, wave) in &self.waves {
                groups.entry(*wave).or_default().push(task);
            }
            let waves = groups
                .into_iter()
                .map(|(wave, tasks)| json!({"wave":wave,"tasks":tasks}))
                .collect::<Vec<_>>();
            let edges = self
                .plan
                .iter()
                .flat_map(|g| g.tasks.iter())
                .flat_map(|t| t.depends_on.iter().map(|dep| json!({"from":dep,"to":t.id})))
                .collect::<Vec<_>>();
            view["edges"] = json!(edges);
            view["waves"] = json!(waves);
        }
        if self.recovery_enabled
            && let Some(graph) = &self.plan
        {
            view["revision"] = json!(graph.routing.revision);
            view["retries_remaining"] = json!(MAX_REVISIONS - graph.routing.revision);
            view["exhausted_providers"] = json!(
                graph
                    .routing
                    .exhausted
                    .union(&self.quota)
                    .collect::<Vec<_>>()
            );
        }
        view
    }
}

#[cfg(test)]
mod autonomy_tests {
    use super::*;

    fn boundary(profile: &str) -> (Vec<Agent>, Replay, Value) {
        let mut team = crate::default_team();
        for (i, path) in [(1, "a.js"), (2, "b.js")] {
            team[i].permission = "edit".into();
            team[i].scope = path.into();
        }
        let policy: Policy = serde_json::from_value(
            json!({"autonomy":profile,"workspace":"isolated","worker_context":"task"}),
        )
        .unwrap();
        let mut replay = Replay::for_job(1, true, Some(policy));
        let tasks = json!({"tasks":[{"id":"a","task":"a","worker":"Backend","writes":["a.js"],"depends_on":[]},{"id":"b","task":"b","worker":"Frontend","writes":["b.js"],"depends_on":[]}]});
        replay
            .record(&team, "plan", "Lead", "task_graph", &tasks.to_string())
            .unwrap();
        replay.attempt = 1;
        replay.merged = Some("merged".into());
        let review = json!({"verdict":"NEEDS_FIX","findings":[{"id":"F1","task_id":"a","severity":"must_fix"},{"id":"F2","task_id":"b","severity":"must_fix"}]});
        replay
            .record(
                &team,
                "check",
                "Review",
                "structured_review",
                &review.to_string(),
            )
            .unwrap();
        replay
            .record(&team, "check", "Review", "needs_fix", "both")
            .unwrap();
        let decision = json!({"decided_by":"profile","profile":profile,"round":1,"version":1,"task_ids":["a","b"],"finding_ids":["F1","F2"]});
        (team, replay, decision)
    }
    #[test]
    fn assign_findings_replay_preserves_target_rules() {
        for profile in ["strict", "balanced", "trusted_local"] {
            for target in ["a", "b"] {
                let (team, mut replay, _) = boundary(profile);
                let gate = json!({"kind":"correction","version":1,"findings":[
                    {"id":"F1","task_id":""},{"id":"F2","task_id":"b"}]});
                replay
                    .record(&team, "check", "Core", "awaiting_input", &gate.to_string())
                    .unwrap();
                let valid = json!({"version":1,"task_id":target,"finding_ids":["F1"],"note":"Explicit target"});
                // Invalid rows must not consume the open decision.
                for (field, value) in [
                    ("task_id", json!("unknown")),
                    ("finding_ids", json!(["unknown"])),
                    ("finding_ids", json!(["F1", "F1"])),
                    ("version", json!(0)),
                ] {
                    let mut bad = valid.clone();
                    bad[field] = value;
                    assert!(
                        replay
                            .record(
                                &team,
                                "check",
                                "Human",
                                "correction_requested",
                                &bad.to_string()
                            )
                            .is_err()
                    );
                }
                let mut forged = valid.clone();
                forged["task_id"] = json!("a");
                forged["finding_ids"] = json!(["F2"]);
                assert!(
                    replay
                        .record(
                            &team,
                            "check",
                            "Human",
                            "correction_requested",
                            &forged.to_string()
                        )
                        .is_err()
                );
                replay
                    .record(
                        &team,
                        "check",
                        "Human",
                        "correction_requested",
                        &valid.to_string(),
                    )
                    .expect("replay accepts explicit orphan assignment");
                assert_eq!(replay.profile_targets, vec![target]);
                assert!(
                    replay
                        .record(
                            &team,
                            "check",
                            "Human",
                            "correction_requested",
                            &valid.to_string()
                        )
                        .is_err()
                );
            }
        }
    }

    #[test]
    fn autonomy_04_correction_author_profile_order_targets_and_cap() {
        for (field, bad) in [
            ("round", json!(0)),
            ("round", json!(2)),
            ("round", json!(3)),
            ("profile", json!("trusted_local")),
            ("task_ids", json!(["a"])),
            ("finding_ids", json!(["F1"])),
        ] {
            let (team, mut replay, mut decision) = boundary("balanced");
            decision[field] = bad;
            assert!(
                replay
                    .record(
                        &team,
                        "check",
                        "Core",
                        "correction_requested",
                        &decision.to_string()
                    )
                    .is_err(),
                "{field}"
            );
        }
        let (team, mut replay, decision) = boundary("balanced");
        replay
            .record(
                &team,
                "check",
                "Core",
                "correction_requested",
                &decision.to_string(),
            )
            .unwrap();
        assert!(
            replay
                .record(
                    &team,
                    "check",
                    "Core",
                    "correction_requested",
                    &decision.to_string()
                )
                .is_err()
        );
        let (team, mut replay, decision) = boundary("strict");
        assert!(
            replay
                .record(
                    &team,
                    "check",
                    "Core",
                    "correction_requested",
                    &decision.to_string()
                )
                .is_err()
        );
    }
    #[test]
    fn autonomy_04_core_replan_cannot_widen_or_change_workers_or_reviewer() {
        let (team, replay, _) = boundary("trusted_local");
        let old = replay.plan.unwrap();
        assert!(old.profile_replan_allowed(&old, &team, &team));
        let mut wider = old.clone();
        wider.tasks[0].writes.push("extra.js".into());
        assert!(!old.profile_replan_allowed(&wider, &team, &team));
        let mut changed = old.clone();
        changed.tasks[0].worker = "Frontend".into();
        assert!(!old.profile_replan_allowed(&changed, &team, &team));
        let mut reviewer = team.clone();
        reviewer[3].provider = "claude".into();
        assert!(!old.profile_replan_allowed(&old, &team, &reviewer));
        for profile in ["strict", "balanced"] {
            let (team, replay, _) = boundary(profile);
            let g = replay.plan.unwrap();
            assert!(!g.profile_replan_allowed(&g, &team, &team));
        }
    }

    #[test]
    fn autonomy_04_round_cannot_start_without_decision_or_after_human_last() {
        let (team, mut replay, _) = boundary("balanced");
        assert!(
            replay
                .record(&team, "fix", "Core", "workspace_opened", r#"{"attempt":2}"#)
                .is_err(),
            "review correction without a decision"
        );
        let (team, mut replay, _) = boundary("balanced");
        let gate = json!({"kind":"correction","version":1,"findings":replay.profile_review.as_ref().unwrap()["findings"]});
        replay
            .record(&team, "check", "Core", "awaiting_input", &gate.to_string())
            .unwrap();
        replay
            .record(
                &team,
                "check",
                "Human",
                "correction_requested",
                r#"{"version":1,"task_id":"a","finding_ids":["F1"],"note":"last"}"#,
            )
            .unwrap();
        replay
            .record(&team, "fix", "Core", "workspace_opened", r#"{"attempt":2}"#)
            .unwrap();
        replay.merged = Some("merged".into());
        replay
            .record(&team, "test", "Core", "tests_failed", "failed")
            .unwrap();
        assert!(
            replay
                .record(&team, "fix", "Core", "workspace_opened", r#"{"attempt":3}"#)
                .is_err(),
            "second retry after the human last round"
        );
    }
    #[test]
    fn autonomy_04_test_retry_requires_its_budget_debit() {
        let (team, mut replay, _) = boundary("balanced");
        replay.policy.as_mut().unwrap().run_budget =
            Some(serde_json::from_value(json!({"max_calls":20,"max_auto_retries":0})).unwrap());
        replay.retry = false;
        replay
            .record(&team, "test", "Core", "tests_failed", "bad test")
            .unwrap();
        assert!(
            replay
                .record(&team, "fix", "Core", "workspace_opened", r#"{"attempt":2}"#)
                .is_err()
        );
        let (team, mut replay, _) = boundary("balanced");
        assert!(
            replay
                .record(&team, "check", "Human", "needs_fix", "forged review")
                .is_err()
        );
    }
    #[test]
    fn autonomy_04_budget_requires_exactly_one_new_debit() {
        let (team, mut replay, decision) = boundary("balanced");
        replay.policy.as_mut().unwrap().run_budget =
            Some(serde_json::from_value(json!({"max_calls":20,"max_auto_retries":2})).unwrap());
        let bad =
            json!({"reason":"profile_correction","calls_reserved":0,"auto_retries_reserved":0});
        let result = replay.record(
            &team,
            "check",
            "Core",
            "run_budget_reserved",
            &bad.to_string(),
        );
        assert!(
            result.is_err()
                || replay
                    .record(
                        &team,
                        "check",
                        "Core",
                        "correction_requested",
                        &decision.to_string()
                    )
                    .is_err(),
            "zero debit authorized correction"
        );
    }
    #[test]
    fn autonomy_04_selected_roots_cannot_be_omitted_by_lead() {
        let (team, mut replay, decision) = boundary("balanced");
        replay
            .record(
                &team,
                "check",
                "Core",
                "correction_requested",
                &decision.to_string(),
            )
            .unwrap();
        replay
            .record(&team, "fix", "Core", "workspace_opened", r#"{"attempt":2}"#)
            .unwrap();
        assert!(
            replay
                .record(&team, "fix", "Lead", "correction_plan", r#"{"redo":["a"]}"#)
                .is_err()
        );
    }
    #[test]
    fn autonomy_04_rejects_core_correction_without_frozen_profile() {
        let mut replay = Replay::for_job(1, false, None);
        assert!(
            replay
                .record(
                    &crate::default_team(),
                    "check",
                    "Core",
                    "correction_requested",
                    &json!({"decided_by":"profile","profile":"balanced","round":1,"version":1,
                "task_ids":["a"],"finding_ids":["F1"]})
                    .to_string()
                )
                .is_err(),
            "Core cannot authorize its own correction without a frozen profile"
        );
    }
}
