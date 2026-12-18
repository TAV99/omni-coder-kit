//! Source-free agent cards. Historical views never grant live controls.
use super::*;
use std::collections::BTreeMap;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    id: i64,
    through: Option<i64>,
    after: Option<i64>,
    limit: Option<usize>,
}
#[derive(Serialize)]
struct Attempt {
    workspace_attempt: u64,
    task_attempt: u64,
    executor: String,
    state: String,
    reason: Option<String>,
    turn_id: Option<u64>,
    provider: Option<String>,
    model: Option<String>,
    configured_provider: Option<String>,
    configured_model: Option<String>,
    elapsed_ms: Option<u64>,
    reused: bool,
    started_seq: i64,
    finished_seq: Option<i64>,
    observations: Vec<Observation>,
}
#[derive(Serialize)]
struct Observation {
    seq: i64,
    provider: String,
    model: String,
    outcome: String,
    skipped: bool,
    elapsed_ms: u64,
}
#[derive(Serialize)]
struct Card {
    card_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    graph_version: Option<u64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    replaced_by: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    replaces: Vec<String>,
    role: String,
    task_id: Option<String>,
    owner: String,
    executor: String,
    status: String,
    wave: Option<u64>,
    depends_on: Vec<String>,
    reused: bool,
    first_seq: i64,
    attempts: Vec<Attempt>,
}
impl Card {
    fn new(id: &str, role: &str, owner: &str, seq: i64) -> Self {
        Self {
            card_id: format!("{role}:{id}"),
            graph_version: None,
            replaced_by: vec![],
            replaces: vec![],
            role: role.into(),
            task_id: (role == "worker").then(|| id.into()),
            owner: owner.into(),
            executor: owner.into(),
            status: "queued".into(),
            wave: None,
            depends_on: vec![],
            reused: false,
            first_seq: seq,
            attempts: vec![],
        }
    }
    fn start(&mut self, workspace: u64, seq: i64) {
        self.status = "running".into();
        self.reused = false;
        self.attempts.push(Attempt {
            workspace_attempt: workspace,
            task_attempt: self.attempts.len() as u64 + 1,
            executor: self.executor.clone(),
            state: "running".into(),
            reason: None,
            turn_id: None,
            provider: None,
            model: None,
            configured_provider: None,
            configured_model: None,
            elapsed_ms: None,
            reused: false,
            started_seq: seq,
            finished_seq: None,
            observations: vec![],
        });
    }
    fn finish(&mut self, state: &str, seq: i64) {
        self.status = state.into();
        if let Some(a) = self.attempts.last_mut() {
            a.state = state.into();
            a.finished_seq = Some(seq);
        }
    }
}
#[derive(Default)]
struct Cards {
    cards: BTreeMap<String, Card>,
    workspace: u64,
}
fn reason(value: &str) -> Option<String> {
    if crate::worker::providers::FAILURES
        .iter()
        .any(|(code, _)| value == *code)
    {
        return Some(value.into());
    }
    [
        "quota",
        "timeout",
        "invalid_output",
        "worker_error",
        "worker_context_limit",
        "run_call_limit",
        "auto_retry_limit",
        "workspace_failed",
        "cancelled",
        "stopped",
        "auth_required",
        "missing_cli",
        "model_unavailable",
        "provider_error",
        "incomplete",
        "refused",
    ]
    .contains(&value)
    .then(|| value.to_owned())
}
struct Event<'a> {
    seq: i64,
    phase: &'a str,
    actor: &'a str,
    kind: &'a str,
    text: &'a str,
}
impl Cards {
    fn worker(&mut self, id: &str, owner: &str, seq: i64) -> &mut Card {
        self.cards
            .entry(format!("worker:{id}"))
            .or_insert_with(|| Card::new(id, "worker", owner, seq))
    }
    fn record(&mut self, job: &Job, event: Event<'_>, graph: &crate::graph::Replay) -> Result<()> {
        let Event {
            seq,
            phase,
            actor,
            kind,
            text,
        } = event;
        let worker = job
            .team
            .iter()
            .find(|a| a.role == "worker" && a.name == actor);
        let reviewer = job
            .team
            .iter()
            .find(|a| a.role == "reviewer")
            .context("Missing reviewer")?;
        let parse = || serde_json::from_str::<Value>(text);
        match kind {
            "workspace_opened" => {
                self.workspace = parse()?["attempt"]
                    .as_u64()
                    .context("Missing workspace attempt")?;
            }
            "replan_applied" if job.structural_replans => {
                let change = parse()?;
                for (id, targets) in change["replaced"].as_object().context("Missing lineage")? {
                    let old = self
                        .cards
                        .get_mut(&format!("worker:{id}"))
                        .context("Missing predecessor card")?;
                    old.status = "replaced".into();
                    old.replaced_by = serde_json::from_value(targets.clone())?;
                }
            }
            "task_declared" if job.coordinated => {
                ensure!(
                    actor == "Core"
                        && (phase == "plan"
                            || job.structural_replans && matches!(phase, "cook" | "fix")),
                    "Invalid task declaration author"
                );
                let v = parse()?;
                let id = v["id"].as_str().context("Missing task ID")?;
                let view = graph.view(0, "running");
                let node = view["tasks"]
                    .as_array()
                    .context("Missing tasks")?
                    .iter()
                    .find(|t| t["id"] == id)
                    .context("Unknown task")?;
                let predecessors: Vec<_> = self
                    .cards
                    .values()
                    .filter(|c| c.replaced_by.iter().any(|n| n == id))
                    .filter_map(|c| c.task_id.clone())
                    .collect();
                let c = self.worker(id, node["worker"].as_str().context("Missing owner")?, seq);
                if job.structural_replans {
                    let version = view["graph_version"]
                        .as_u64()
                        .context("Missing graph version")?;
                    c.graph_version = Some(version);
                    if phase != "plan" {
                        ensure!(
                            v["graph_version"] == version && !predecessors.is_empty(),
                            "Invalid replacement card"
                        );
                        c.card_id = format!("worker:{id}:v{version}");
                        c.replaces = predecessors;
                    }
                }
            }
            "assignment" if !job.coordinated && worker.is_some() => {
                self.worker(actor, actor, seq);
            }
            "task_started" if job.coordinated => {
                let v = parse()?;
                let id = v["id"].as_str().context("Missing task")?;
                let nodes = graph.view(0, "running");
                let node = nodes["tasks"]
                    .as_array()
                    .context("Missing tasks")?
                    .iter()
                    .find(|t| t["id"] == id)
                    .context("Unknown task")?;
                let workspace = self.workspace;
                let c = self.worker(id, node["worker"].as_str().context("Missing owner")?, seq);
                c.executor = actor.into();
                c.start(workspace, seq);
            }
            "stage_started"
                if !job.coordinated && worker.is_some() && matches!(phase, "cook" | "fix") =>
            {
                let round = if phase == "cook" {
                    1
                } else {
                    self.cards
                        .get(&format!("worker:{actor}"))
                        .map_or(1, |c| c.attempts.len() as u64 + 1)
                };
                self.worker(actor, actor, seq).start(round, seq);
            }
            "stage_started" if actor == reviewer.name && phase == "check" => {
                let round = if job.coordinated {
                    self.workspace
                } else {
                    self.cards
                        .get("reviewer:review")
                        .map_or(1, |c| c.attempts.len() as u64 + 1)
                };
                self.cards
                    .entry("reviewer:review".into())
                    .or_insert_with(|| Card::new("review", "reviewer", actor, seq))
                    .start(round, seq);
            }
            "proposal_reused" if !job.coordinated => {
                let c = self.worker(actor, actor, seq);
                c.start(1, seq);
                c.reused = true;
                c.attempts.last_mut().unwrap().reused = true;
            }
            "proposal" if !job.coordinated && worker.is_some() => {
                self.worker(actor, actor, seq).finish("completed", seq);
            }
            "worker_failed" if !job.coordinated && worker.is_some() => {
                let c = self.worker(actor, actor, seq);
                c.finish("failed", seq);
                if let Some(a) = c.attempts.last_mut() {
                    a.reason = Some("worker_error".into());
                }
            }
            "task_reused" | "task_completed" | "task_failed" | "task_blocked"
                if job.coordinated =>
            {
                let v = parse()?;
                let id = v["id"].as_str().context("Missing task ID")?;
                if let Some(c) = self.cards.get_mut(&format!("worker:{id}")) {
                    match kind {
                        "task_reused" => {
                            c.reused = true;
                            if let Some(a) = c.attempts.last_mut() {
                                a.reused = true;
                                a.turn_id = None;
                                a.elapsed_ms = None;
                                a.provider = None;
                                a.model = None;
                            }
                        }
                        "task_completed" => c.finish("completed", seq),
                        "task_failed" => {
                            c.finish("failed", seq);
                            if let Some(a) = c.attempts.last_mut() {
                                a.reason = v["reason"].as_str().and_then(reason);
                            }
                        }
                        _ => c.status = "blocked".into(),
                    }
                }
            }
            "turn_started" | "turn_finished" => {
                let v = parse()?;
                let id = v["id"].as_str().context("Missing turn task")?;
                let executor = job
                    .team
                    .iter()
                    .find(|a| a.name == actor && a.role == "worker")
                    .context("Unknown executor")?;
                ensure!(
                    v["provider"] == executor.provider && v["model"] == executor.model,
                    "Invalid turn route"
                );
                if let Some(c) = self.cards.get_mut(&format!("worker:{id}"))
                    && let Some(a) = c.attempts.last_mut()
                    && !a.reused
                {
                    if kind == "turn_started" {
                        ensure!(
                            a.turn_id.is_none() && a.executor == actor,
                            "Invalid turn start"
                        );
                        let turn = v["turn_id"].as_u64().context("Missing turn ID")?;
                        ensure!(turn > 0, "Invalid turn ID");
                        a.turn_id = Some(turn);
                    } else if let Some(turn) = v["turn_id"].as_u64() {
                        ensure!(
                            a.turn_id == Some(turn) && a.executor == actor,
                            "Invalid turn finish"
                        );
                        a.elapsed_ms = v["elapsed_ms"].as_u64();
                    } else {
                        a.elapsed_ms = v["elapsed_ms"].as_u64();
                    }
                    // Turn events identify the executor's configured route.
                    a.provider = v["provider"].as_str().map(str::to_owned);
                    a.model = v["model"].as_str().map(str::to_owned);
                }
            }
            "cli_observation" => {
                let v = parse()?;
                let matches: Vec<_> = self
                    .cards
                    .iter()
                    .filter(|(_, c)| {
                        c.executor == actor
                            && c.status == "running"
                            && ((c.role == "reviewer" && phase == "check")
                                || (c.role == "worker" && matches!(phase, "cook" | "fix")))
                    })
                    .map(|(key, _)| key.clone())
                    .collect();
                // Older concurrent turns may share an executor. No attribution
                // is safer than claiming one task made a sibling's CLI call.
                if matches.len() == 1
                    && let Some(a) = self
                        .cards
                        .get_mut(&matches[0])
                        .and_then(|c| c.attempts.last_mut())
                {
                    let provider = v["provider"]
                        .as_str()
                        .context("Missing provider")?
                        .to_owned();
                    let model = v["model"].as_str().context("Missing model")?.to_owned();
                    a.provider = Some(provider.clone());
                    a.model = Some(model.clone());
                    a.reason = v["outcome"].as_str().and_then(reason);
                    a.observations.push(Observation {
                        seq,
                        provider,
                        model,
                        outcome: v["outcome"].as_str().context("Missing outcome")?.into(),
                        skipped: v["skipped"].as_bool().context("Missing skipped flag")?,
                        elapsed_ms: v["elapsed_ms"].as_u64().context("Missing duration")?,
                    });
                }
            }
            "review_approved" | "review_rejected" | "needs_fix" => {
                if let Some(c) = self.cards.get_mut("reviewer:review") {
                    c.finish(
                        match kind {
                            "review_approved" => "approved",
                            "review_rejected" => "rejected",
                            _ => "needs_fix",
                        },
                        seq,
                    );
                }
            }
            "failed" | "cancelled" | "interrupted" => {
                for c in self.cards.values_mut() {
                    if c.status == "running" || c.status == "queued" {
                        c.status = kind.into();
                    }
                    if let Some(a) = c.attempts.last_mut()
                        && a.state == "running"
                    {
                        a.state = kind.into();
                        a.finished_seq = Some(seq);
                    }
                }
            }
            _ => {}
        }
        for card in self.cards.values_mut() {
            if let Some(attempt) = card.attempts.last_mut()
                && let Some(agent) = job.team.iter().find(|a| a.name == attempt.executor)
            {
                attempt.configured_provider = Some(agent.provider.clone());
                attempt.configured_model = Some(agent.model.clone());
            }
        }
        if job.coordinated {
            let view = graph.view(0, "running");
            if let Some(nodes) = view["tasks"].as_array() {
                for node in nodes {
                    if let Some(id) = node["id"].as_str()
                        && let Some(c) = self.cards.get_mut(&format!("worker:{id}"))
                    {
                        c.executor = node["executor"]
                            .as_str()
                            .or(node["worker"].as_str())
                            .unwrap_or(&c.owner)
                            .into();
                        c.wave = node["wave"].as_u64();
                        c.depends_on = serde_json::from_value(node["depends_on"].clone())?;
                        // Preserve terminal run annotations handled above.
                        if !matches!(kind, "failed" | "cancelled" | "interrupted") {
                            c.status = node["status"].as_str().unwrap_or("queued").into();
                        }
                        c.reused = node["reused"].as_bool().unwrap_or(c.reused);
                    }
                }
            }
        }
        Ok(())
    }
}
impl Store {
    pub fn agents(&self, q: Query) -> Result<Value> {
        let tx = self.0.unchecked_transaction()?;
        let (raw,upper):(String,i64)=tx.query_row("SELECT job,(SELECT max(seq) FROM events WHERE run_id=runs.id) FROM runs WHERE id=?1",[q.id],|r|Ok((r.get(0)?,r.get(1)?))).context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        let through = q.through.unwrap_or(upper);
        let after = q.after.unwrap_or(0);
        let limit = q.limit.unwrap_or(16);
        ensure!(
            0 <= after && after <= through && through <= upper && (1..=16).contains(&limit),
            "Invalid agent cursor or limit"
        );
        let mut routes = crate::routes::RouteReplay::default();
        let mut graph = crate::graph::Replay::for_job(
            q.id,
            job.structural_replans,
            job.execution_policy.clone(),
        );
        let mut cards = Cards::default();
        {
            let mut stmt=tx.prepare("SELECT seq,phase,agent,kind,message FROM events WHERE run_id=?1 AND seq<=?2 ORDER BY seq")?;
            let mut rows = stmt.query((q.id, through))?;
            while let Some(r) = rows.next()? {
                let seq = r.get(0)?;
                let phase: String = r.get(1)?;
                let actor: String = r.get(2)?;
                let kind: String = r.get(3)?;
                let message: String = r.get(4)?;
                routes.record(&job.team, &actor, &kind, &message)?;
                if job.coordinated {
                    let hydrated;
                    let body = if artifacts::enabled(&job) && kind == "task_completed" {
                        hydrated = artifacts::load(&tx, seq, &message, false)?;
                        &hydrated
                    } else {
                        &message
                    };
                    graph.record(&job.team, &phase, &actor, &kind, body)?;
                }
                cards.record(
                    &job,
                    Event {
                        seq,
                        phase: &phase,
                        actor: &actor,
                        kind: &kind,
                        text: &message,
                    },
                    &graph,
                )?;
            }
        }
        tx.commit()?;
        let mut cards: Vec<_> = cards
            .cards
            .into_values()
            .filter(|c| c.first_seq > after)
            .collect();
        cards.sort_by_key(|c| c.first_seq);
        let more = cards.len() > limit;
        cards.truncate(limit);
        let next = cards.last().filter(|_| more).map(|c| c.first_seq);
        let lead = job
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("Missing Lead")?;
        Ok(
            json!({"id":q.id,"through_seq":through,"lead":lead.name,"cards":cards,"has_more":more,"next_after":next}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn p09_agents_replay() {
        let job:Job=serde_json::from_value(json!({"key":"legacy","project":"/private/tmp","goal":"private goal","team":crate::default_team(),"rehearsal":true})).unwrap();
        let mut cards = Cards::default();
        let graph = crate::graph::Replay::default();
        for (seq, phase, actor, kind, text) in [
            (1, "plan", "Backend", "assignment", "PRIVATE_SOURCE"),
            (2, "cook", "Backend", "stage_started", "PRIVATE_SOURCE"),
            (3, "cook", "Backend", "proposal", "PRIVATE_SOURCE"),
            (4, "check", "Review", "stage_started", "PRIVATE_SOURCE"),
            (5, "check", "Review", "review_approved", "PRIVATE_SOURCE"),
        ] {
            cards
                .record(
                    &job,
                    Event {
                        seq,
                        phase,
                        actor,
                        kind,
                        text,
                    },
                    &graph,
                )
                .unwrap();
        }
        let values = json!(cards.cards);
        assert_eq!(values["worker:Backend"]["status"], "completed");
        assert!(values["worker:Backend"]["attempts"][0]["turn_id"].is_null());
        assert_eq!(values["reviewer:review"]["status"], "approved");
        assert!(!values.to_string().contains("PRIVATE_SOURCE"));
    }
}
