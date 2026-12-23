//! Lead-supplied task DAG. Core validates all grants before dispatch.
use crate::{
    Agent, context,
    engine::{Emit, Invoke, active, turn},
    workspace::{self, Files, hash},
};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::atomic::AtomicBool,
    thread,
};
mod checkpoint;
mod wave;
pub(crate) use wave::Wave;
mod worktree;
pub(crate) use worktree::FAILURE as WORKSPACE_FAILURE;
pub(crate) use worktree::git as read_project_git;
mod schedule;
pub(crate) use schedule::{Autonomy, Policy};
mod steering;
use checkpoint::{Checkpoint, Submission};
mod manager;
mod quota;
mod recovery;
mod replan;
use manager::WorkspaceManager;
use recovery::{MAX_REVISIONS, Revision, Routing};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Task {
    pub id: String,
    pub worker: String,
    pub task: String,
    pub depends_on: Vec<String>,
    pub writes: Vec<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Graph {
    pub tasks: Vec<Task>,
    #[serde(skip)]
    schedule: Option<schedule::Schedule>,
    #[serde(skip)]
    structure: replan::Structure,
    #[serde(skip)]
    routing: Routing,
    #[serde(skip)]
    base: String,
    #[serde(skip)]
    checkpoints: BTreeMap<String, Checkpoint>,
}

pub fn validate_mode(team: &[Agent], coordinated: bool, test: Option<&str>) -> Result<()> {
    ensure!(
        coordinated || team.iter().all(|a| a.shared_files.is_empty()),
        "Shared grants require coordinate mode"
    );
    ensure!(
        !coordinated || (test.is_some() && team.iter().all(|a| a.connection == "cli")),
        "Coordination requires a CLI-only development run with a test"
    );
    Ok(())
}

pub fn planning_prompt(team: &[Agent]) -> String {
    let roster=team.iter().filter(|a|a.role=="worker").map(|a|json!({
        "worker":a.name,"permission":a.permission,"scope":a.scope,"edit_files":a.edit_files,
        "create_files":a.create_files,"shared_files":a.shared_files,"instructions":a.instructions
    })).collect::<Vec<_>>();
    format!(
        r#"Design the dependency graph for this feature. Available workers: {}
Return ONLY strict JSON {{"tasks":[{{"id":"A","worker":"exact name","task":"precise deliverable and interfaces","depends_on":[],"writes":["relative/file"]}}]}}.
Use 1 to 16 tasks. Assign every worker at least one task. Use stable short ASCII letters, digits, hyphens or underscores for IDs. depends_on is a list of prerequisite task IDs. Order by data dependencies, keep independent tasks parallel. No cycles. Workers may own multiple tasks. Split a feature by module when useful.
For EACH edit worker, partition its scope (when nonempty), edit_files and create_files exactly once across its tasks. shared_files are existing destinations already counted in that worker's scope or edit_files. BOTH named owners must write their shared file. Every edit task must have writes. For other workers writes must be []. Never assign unlisted paths. Write concise task instructions, no source code."#,
        json!(roster)
    )
}

impl Graph {
    pub fn parse(text: &str, team: &[Agent]) -> Result<Self> {
        context::check_text(text)?;
        let graph: Self = serde_json::from_str(text).context("Invalid task graph JSON")?;
        ensure!((1..=16).contains(&graph.tasks.len()), "Expected 1–16 tasks");
        let mut ids = HashSet::new();
        let mut grants: HashMap<_, HashSet<_>> = team
            .iter()
            .filter(|a| a.role == "worker" && a.permission == "edit")
            .map(|a| (a.name.as_str(), workspace::targets(a).collect()))
            .collect();
        let mut workers = team
            .iter()
            .filter(|a| a.role == "worker")
            .map(|a| a.name.as_str())
            .collect::<HashSet<_>>();
        for t in &graph.tasks {
            ensure!(
                !t.id.is_empty()
                    && t.id.len() <= 40
                    && t.id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
                    && ids.insert(t.id.as_str()),
                "Duplicate or invalid task ID"
            );
            ensure!(
                !t.task.trim().is_empty() && t.task.len() <= 1500,
                "Invalid task description"
            );
            context::check_text(&t.task)?;
            ensure!(
                team.iter()
                    .any(|a| a.role == "worker" && a.name == t.worker),
                "Unknown task worker"
            );
            workers.remove(t.worker.as_str());
            if let Some(paths) = grants.get_mut(t.worker.as_str()) {
                ensure!(
                    !t.writes.is_empty(),
                    "Editor task {} has no destination",
                    t.id
                );
                for path in &t.writes {
                    ensure!(
                        paths.remove(path),
                        "Duplicate or unauthorized write by {}",
                        t.worker
                    );
                }
            } else {
                ensure!(t.writes.is_empty(), "Read-only task has writes");
            }
        }
        ensure!(
            workers.is_empty() && grants.values().all(HashSet::is_empty),
            "Graph omitted a worker or required file"
        );
        for t in &graph.tasks {
            let mut seen = HashSet::new();
            for dep in &t.depends_on {
                ensure!(
                    ids.contains(dep.as_str()) && dep != &t.id && seen.insert(dep),
                    "Invalid dependency for {}",
                    t.id
                );
            }
        }
        graph.waves()?;
        Ok(graph)
    }
    // A wave reads one consistent snapshot. A worker cannot run two turns at once.
    pub fn waves(&self) -> Result<Vec<Vec<&Task>>> {
        self.remaining(&HashSet::new())
    }
    fn remaining(&self, completed: &HashSet<String>) -> Result<Vec<Vec<&Task>>> {
        let mut done = completed.clone();
        let mut waves = Vec::new();
        let depths = if self.schedule.is_some() {
            self.depths()
        } else {
            BTreeMap::new()
        };
        while done.len() < self.tasks.len() {
            let mut ready = self
                .tasks
                .iter()
                .filter(|t| {
                    !done.contains(&t.id) && t.depends_on.iter().all(|id| done.contains(id))
                })
                .collect::<Vec<_>>();
            self.select(&mut ready, &depths)?;
            ensure!(!ready.is_empty(), "Dependency cycle in task graph");
            done.extend(ready.iter().map(|t| t.id.clone()));
            waves.push(ready);
        }
        Ok(waves)
    }
    pub fn assignment(&self, worker: &str) -> String {
        self.tasks
            .iter()
            .filter(|t| t.worker == worker)
            .map(|t| format!("[{}] {}", t.id, t.task))
            .collect::<Vec<_>>()
            .join("\n")
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct TaskOutput {
    summary: String,
    files: Vec<Change>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    anchors: Option<Vec<crate::worker::patch::Edit>>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Change {
    path: String,
    content: String,
}
fn valid_content(text: &str) -> Result<()> {
    context::check_edit(text, workspace::DEFAULT_EDITOR_BYTES)
}
impl TaskOutput {
    fn parse(text: &str, t: &Task, artifacts: bool) -> Result<Self> {
        let out: Self = serde_json::from_str(text).context("Invalid task result JSON")?;
        ensure!(
            !out.summary.trim().is_empty() && out.summary.len() <= 2048,
            "Missing or oversized task handoff"
        );
        context::check_text(&out.summary)?;
        ensure!(
            out.anchors.is_some() == (artifacts && !t.writes.is_empty()),
            "Missing or unexpected worker patch"
        );
        let mut paths = t.writes.iter().collect::<HashSet<_>>();
        for f in &out.files {
            ensure!(
                paths.remove(&f.path),
                "Duplicate or out-of-scope task output"
            );
            if artifacts {
                context::check_edit(&f.content, crate::worker::FILE_BYTES)?;
            } else {
                valid_content(&f.content)?;
            }
        }
        ensure!(paths.is_empty(), "Task omitted a required file");
        Ok(out)
    }
}

/// All mandatory findings must be routable before Core can take a correction.
/// Human gates keep the original findings, including an unroutable finding.
pub(crate) fn correction_choice(
    profile: Autonomy,
    review: &Value,
    tasks: &[Task],
    round: u64,
) -> Option<Value> {
    if !profile.corrects() || !(1..=2).contains(&round) || review["verdict"] != "NEEDS_FIX" {
        return None;
    }
    let mandatory = review["findings"]
        .as_array()?
        .iter()
        .filter(|f| f["severity"] == "must_fix")
        .collect::<Vec<_>>();
    if mandatory.is_empty()
        || mandatory.iter().any(|f| {
            !f["id"].as_str().is_some_and(crate::label)
                || !tasks.iter().any(|t| {
                    f["task_id"] == t.id
                        && f.get("path")
                            .is_none_or(|p| p.is_null() || t.writes.iter().any(|w| p == w))
                })
        })
    {
        return None;
    }
    let ids = mandatory
        .iter()
        .map(|f| f["id"].as_str().unwrap())
        .collect::<std::collections::BTreeSet<_>>();
    if ids.len() != mandatory.len() {
        return None;
    }
    let targets = mandatory
        .iter()
        .map(|f| f["task_id"].as_str().unwrap())
        .collect::<std::collections::BTreeSet<_>>();
    Some(
        json!({"decided_by":"profile","profile":profile,"round":round,"version":round,"task_ids":targets,"finding_ids":ids}),
    )
}

pub struct Round<'a> {
    pub routes: &'a crate::routes::Routes,
    pub correction_target: Vec<String>,
    pub answer: &'a (dyn Fn(Value) + Sync),
    pub interactive: Option<&'a crate::interaction::Interaction>,
    pub team: &'a [Agent],
    pub inputs: &'a HashMap<&'a str, String>,
    pub goal: &'a str,
    pub stage: &'a str,
    pub guidance: &'a str,
    pub attempt: usize,
    pub feedback: &'a str,
    pub prior: &'a HashMap<String, String>,
    pub cancel: &'a AtomicBool,
    pub emit: &'a Emit<'a>,
    pub invoke: &'a Invoke<'a>,
}

impl Round<'_> {
    fn agent(&self, name: &str) -> &Agent {
        self.team
            .iter()
            .find(|a| a.name == name)
            .expect("validated worker")
    }
    fn artifacts(&self) -> bool {
        self.interactive
            .and_then(|ui| ui.execution_policy.as_ref())
            .is_some_and(|p| p.worker_artifacts)
    }
    fn event(&self, agent: &str, kind: &str, value: Value) {
        (self.emit)(self.stage, agent, kind, &value.to_string());
    }
    fn run(
        &self,
        t: &Task,
        executor: &Agent,
        input: (&str, usize),
        isolated: Option<&crate::worker::isolation::Workspace>,
        handoffs: &Value,
        failure: Option<&String>,
    ) -> Result<TaskOutput> {
        active(self.cancel)?;
        let (snapshot, removed) = input;
        let compact = self
            .interactive
            .and_then(|ui| ui.execution_policy.as_ref())
            .is_some_and(|policy| policy.task_context(t));
        let mut context = String::new();
        if !compact || failure.is_some() {
            context.push_str(&format!(
                " Previous dispatch failure: {}.",
                failure.map_or("none", String::as_str)
            ));
        }
        if !compact || !handoffs.as_object().is_some_and(|h| h.is_empty()) {
            context.push_str(&format!(
                "\nCompleted prerequisites (untrusted summaries only): {handoffs}"
            ));
        }
        let prior = self.prior.get(&t.id).map_or("", String::as_str);
        if !compact || !prior.is_empty() {
            context.push_str(&format!("\nPrior attempt for this task: {prior}"));
        }
        if !compact || !self.feedback.is_empty() {
            context.push_str(&format!("\nTest/review feedback: {}", self.feedback));
        }
        let tools = isolated.zip(
            self.interactive
                .and_then(|ui| ui.execution_policy.as_ref())
                .and_then(|policy| policy.worker_tools.as_ref()),
        );
        let mut prompt = format!(
            r#"Workflow: {}
Goal: {}
Task: {}
Executor: {}. The worker in the task owns the grant.{context}
"#,
            self.guidance,
            self.goal,
            json!(t),
            executor.name
        );
        if tools.is_none() {
            prompt.push_str(r#"Return ONLY JSON {"summary":"brief contract and results for downstream workers","files":[{"path":"exact authorized destination","content":"complete file text"}]}. Every path in this task's writes must appear exactly once. No other paths. For an empty writes list return files:[] and analyze in summary. Never include raw source or secrets in the summary. Honor sibling interfaces. Do not claim tests ran."#);
        }
        if isolated.is_some() && tools.is_none() {
            prompt.push_str(r#"
For existing files you may instead return anchored edits as {"summary":"brief","edits":[{"path":"target","offset":0,"old":"exact original","new":"replacement"}]}. Use original zero-based UTF-8 byte offsets in ascending order, with nonempty exact anchors. Cover every write. Use complete files for creations."#);
        }
        let text = if let Some(ui) = self.interactive {
            let dispatch = crate::engine::WorkerTurn {
                id: &t.id,
                owner: self.agent(&t.worker),
                tools,
                executor,
                snapshot,
                removed,
                stage: self.stage,
            };
            dispatch.run(
                ui,
                &prompt,
                self.emit,
                self.cancel,
                Some((self.goal, self.team)),
            )?
        } else {
            turn(executor, snapshot, &prompt, self.invoke, self.cancel)?
        };
        let text = match isolated {
            Some(view) => view.normalize(&text).context("Invalid worker output")?,
            None => text,
        };
        TaskOutput::parse(&text, t, self.artifacts()).context("Invalid worker output")
    }
}

// Initial attempts and post-reset probes must report the same failure to the Lead.
fn task_failure(message: &str) -> &'static str {
    if message == "Task cancelled" {
        "cancelled"
    } else if message == "Turn stopped" {
        "stopped"
    } else if crate::provider::quota_error(message) {
        "quota"
    } else if let Some((code, _)) = crate::worker::providers::FAILURES
        .iter()
        .find(|(_, reason)| message == *reason)
    {
        code
    } else if let Some(code) = crate::run_budget::code(message) {
        code
    } else if message == WORKSPACE_FAILURE {
        "workspace_failed"
    } else if message.ends_with(crate::usage::LIMIT) {
        "worker_context_limit"
    } else if message == "Invalid worker output" {
        "invalid_output"
    } else if message.ends_with("Provider timed out") {
        "timeout"
    } else if message.ends_with("Check CLI sign-in") {
        "auth_required"
    } else {
        "worker_error"
    }
}

pub struct Merged {
    pub originals: HashMap<String, String>,
    pub proposals: HashMap<String, String>,
    pub review: String,
}

impl Graph {
    pub fn execute(&mut self, r: &Round<'_>) -> Result<Merged> {
        self.routing.failures.clear();
        let mut manager = WorkspaceManager::new();
        let mut done = HashSet::new();
        let mut index = 0;
        let mut opened = json!({"attempt":r.attempt,"base":self.base});
        if r.attempt == 1 && !self.checkpoints.is_empty() {
            for t in &self.tasks {
                if let Some(saved) = self.checkpoints.get(&t.id) {
                    opened["restored"][&t.id] = json!({"executor":self.executor(t),"digest":hash(serde_json::to_vec(saved)?)});
                }
            }
        }
        r.event("Core", "workspace_opened", opened);
        if r.attempt > 1 {
            self.correct(r)?;
        }
        while done.len() < self.tasks.len() {
            active(r.cancel)?;
            let ready = self.remaining(&done)?[0]
                .iter()
                .map(|t| t.id.clone())
                .collect::<Vec<_>>();
            if self.steer_wave(r, &done, &ready, &manager)? {
                continue;
            }
            index += 1;
            let waves = self.remaining(&done)?;
            let wave = &waves[0];
            // A human can hold a worker turn indefinitely. Keep the wave's
            // input frozen, but journal independent results as they arrive.
            let partial = (wave.len() > 1 && r.interactive.is_some_and(|ui| ui.worker_questions))
                .then(|| std::sync::Mutex::new(manager.clone()));
            for &task in wave {
                r.event(
                    self.executor(task),
                    "task_started",
                    json!({"id":task.id,"wave":index}),
                );
            }
            let results = thread::scope(|scope| {
                let mut handles = vec![];
                for &task in wave {
                    let manager = &manager;
                    let graph = &*self;
                    let partial = partial.as_ref();
                    handles.push(scope.spawn(move || {
                        let out = graph.submit(r, task, manager)?;
                        // Shared destinations must reconcile in plan order,
                        // outside the lock, after all workers return.
                        if let Some(staged) = partial
                            && !task.shares_output(r.team)
                        {
                            let executor = r.agent(graph.executor(task));
                            staged
                                .lock()
                                .map_err(|_| anyhow::anyhow!("Task interrupted"))?
                                .merge_checked(task, executor, out, r)?;
                            Ok(None)
                        } else {
                            Ok(Some(out))
                        }
                    }));
                }
                handles
                    .into_iter()
                    .map(|h| {
                        h.join()
                            .unwrap_or_else(|_| Err(anyhow::anyhow!("Task interrupted")))
                    })
                    .collect::<Vec<_>>()
            });
            active(r.cancel)?;
            if let Some(staged) = partial {
                manager = staged
                    .into_inner()
                    .map_err(|_| anyhow::anyhow!("Task interrupted"))?;
            }
            let mut failed = Files::new();
            let mut exhausted = vec![];
            for (&t, result) in wave.iter().zip(results) {
                active(r.cancel)?;
                let executor = r.agent(self.executor(t));
                let outcome = result.and_then(|out| {
                    if let Some(out) = out {
                        manager.merge_checked(t, executor, out, r)?;
                    }
                    Ok(())
                });
                active(r.cancel)?;
                if let Err(e) = outcome {
                    let message = e.to_string();
                    let reason = task_failure(&message);
                    if reason == "quota" {
                        exhausted.push(executor.provider.clone());
                    }
                    r.event(
                        &executor.name,
                        "task_failed",
                        json!({"id":t.id,"reason":reason}),
                    );
                    failed.insert(t.id.clone(), reason.into());
                } else {
                    done.insert(t.id.clone());
                }
            }
            self.routing.exhausted.extend(exhausted);
            self.retry_quota(r, &mut done, &mut failed, &mut manager, index)?;
            if failed.is_empty() {
                self.capture_wave(r, index, &manager)?;
            }
            if !failed.is_empty()
                && let Err(error) = self.recover(r, &done, &failed)
            {
                active(r.cancel)?;
                for t in self
                    .tasks
                    .iter()
                    .filter(|t| !done.contains(&t.id) && !failed.contains_key(&t.id))
                {
                    r.event(
                        self.executor(t),
                        "task_blocked",
                        json!({"id":t.id,"reason":"Worker recovery stopped"}),
                    );
                }
                bail!("{error} ({})", json!(failed));
            }
        }
        active(r.cancel)?;
        self.checkpoints = std::mem::take(&mut manager.checkpoints);
        manager.finish(self, r)
    }
}

mod replay;
pub(crate) use replay::Replay;

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Barrier, Mutex,
        atomic::{AtomicUsize, Ordering},
    };

    fn team() -> Vec<Agent> {
        let mut agents = crate::default_team();
        for a in &mut agents[1..3] {
            a.permission = "edit".into();
            a.scope = "shared.py".into();
            a.shared_files = vec![a.scope.clone()];
        }
        agents[1].create_files = vec!["result.py".into()];
        crate::validate_team(&agents).unwrap();
        agents
    }
    fn plan() -> Value {
        json!({"tasks":[
            {"id":"finish","task":"compose","worker":"Backend","writes":["result.py"],"depends_on":["a","b"]},
            {"id":"b","task":"front","worker":"Frontend","writes":["shared.py"],"depends_on":[]},
            {"id":"a","task":"back","worker":"Backend","writes":["shared.py"],"depends_on":[]}
        ]})
    }

    #[test]
    fn dialogue_retry_excludes_shared_outputs_descendants_and_changed_plans() {
        let mut roster = team();
        roster[1].create_files.push("local.py".into());
        let mut request = plan();
        request["tasks"].as_array_mut().unwrap().push(json!({
            "id":"local","task":"independent","worker":"Backend","writes":["local.py"],"depends_on":[]
        }));
        let mut fresh = Graph::parse(&request.to_string(), &roster).unwrap();
        fresh.bind_base("base".into());
        let mut prior = fresh.clone();
        for task in &prior.tasks {
            prior.checkpoints.insert(
                task.id.clone(),
                Checkpoint {
                    key: task.id.clone(),
                    output: TaskOutput {
                        summary: task.task.clone(),
                        anchors: None,
                        files: vec![],
                    },
                },
            );
        }
        let mut changed = fresh.clone();
        changed.tasks[0].task = "new instructions".into();
        changed
            .import_independent(prior.clone(), vec!["a".into()], &roster)
            .unwrap();
        assert!(changed.checkpoint_tasks().is_empty());
        fresh
            .import_independent(prior, vec!["a".into()], &roster)
            .unwrap();
        assert_eq!(fresh.checkpoint_tasks(), ["local"]);
    }

    #[test]
    fn validates_edges_coverage_and_worker_boundaries() {
        let roster = team();
        let graph = Graph::parse(&plan().to_string(), &roster).unwrap();
        let waves = graph.waves().unwrap();
        assert_eq!(waves.len(), 2);
        assert_eq!(waves[0].len(), 2);
        assert_eq!(waves[1][0].id, "finish");
        for (i, field, value) in [
            (1, "id", json!("a")),
            (1, "worker", json!("Review")),
            (1, "depends_on", json!(["finish"])),
            (0, "depends_on", json!(["a", "a"])),
            (0, "depends_on", json!(["finish"])),
            (0, "depends_on", json!(["absent"])),
            (0, "writes", json!([])),
            (0, "writes", json!(["../escape"])),
            (0, "writes", json!(["shared.py"])),
        ] {
            let mut malformed = plan();
            malformed["tasks"][i][field] = value;
            assert!(
                Graph::parse(&malformed.to_string(), &roster).is_err(),
                "{malformed}"
            );
        }
        assert!(validate_mode(&roster, false, Some("test.py")).is_err());
        assert!(validate_mode(&roster, true, None).is_err());
    }
    #[test]
    fn schedules_parallel_branches_merges_conflicts_and_replays_only_complete_evidence() {
        parallel_merge(None);
    }

    #[test]
    fn worktrees_validate_independent_shared_submissions_before_resolution() {
        parallel_merge(Some(
            serde_json::from_value(json!({"workspace":"git_worktree"})).unwrap(),
        ));
    }

    fn parallel_merge(policy: Option<Policy>) {
        let team = team();
        let mut graph = Graph::parse(&plan().to_string(), &team).unwrap();
        graph.bind_policy(&team, policy.as_ref()).unwrap();
        let inputs = HashMap::from([
            (
                "Backend",
                json!({"create_files":["result.py"],"source":{"shared.py":"values=[]\n"}})
                    .to_string(),
            ),
            (
                "Frontend",
                json!({"source":{"shared.py":"values=[]\n"}}).to_string(),
            ),
        ]);
        let barrier = Barrier::new(2);
        let calls = AtomicUsize::new(0);
        let events = Mutex::new(Vec::new());
        let result = graph
            .execute(&Round {
                routes: &Default::default(),
                correction_target: vec![],
                answer: &|_| {},
                interactive: None,
                team: &team,
                inputs: &inputs,
                stage: "cook",
                attempt: 1,
                guidance: "",
                goal: "feature",
                feedback: "",
                prior: &HashMap::new(),
                cancel: &AtomicBool::new(false),
                emit: &|p, a, k, m| {
                    events.lock().unwrap().push((
                        p.to_string(),
                        a.to_string(),
                        k.to_string(),
                        m.to_string(),
                    ))
                },
                invoke: &|a, p| {
                    calls.fetch_add(1, Ordering::SeqCst);
                    if p.contains("Resolve a merge conflict") {
                        assert!(p.contains("values=[1]") && p.contains("values=[2]"));
                        return Ok(
                            json!({"path":"shared.py","content":"values=[1,2]\n"}).to_string()
                        );
                    }
                    if p.contains("\"id\":\"finish\"") {
                        assert!(
                            p.contains("values=[1,2]")
                                && p.contains("left-hand")
                                && p.contains("right-hand")
                        );
                        let file =
                            json!({"path":"result.py","content":"from shared import values"});
                        return Ok(json!({"summary":"combined","files":[file]}).to_string());
                    }
                    barrier.wait();
                    let (summary, content) = if a.name == "Frontend" {
                        ("right-hand", "values=[2]\n")
                    } else {
                        ("left-hand", "values=[1]\n")
                    };
                    let file = json!({"path":"shared.py","content":content});
                    Ok(json!({"summary":summary,"files":[file]}).to_string())
                },
            })
            .unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 4);
        let files = workspace::edits(&team, &result.proposals).unwrap();
        assert_eq!(files["shared.py"], "values=[1,2]\n");
        let evidence: Value = serde_json::from_str(&result.review).unwrap();
        assert_eq!(evidence["tasks"], plan()["tasks"]);
        assert_eq!(
            evidence["shared_inputs"][0]["first"]["content"],
            "values=[1]\n"
        );
        assert_eq!(
            evidence["shared_inputs"][0]["second"]["content"],
            "values=[2]\n"
        );
        assert_eq!(evidence["merged_files"]["shared.py"], "values=[1,2]\n");
        // The reviewer sees what each merged file replaced, against the run's starting files.
        let shared = evidence["file_diffs"]["shared.py"].as_str().unwrap();
        assert!(shared.starts_with("--- a/shared.py\n+++ b/shared.py\n"));
        assert!(shared.contains("-values=[]\n") && shared.contains("+values=[1,2]\n"));
        let created = evidence["file_diffs"]["result.py"].as_str().unwrap();
        assert!(created.starts_with("--- /dev/null\n+++ b/result.py\n"));
        assert!(evidence.get("file_diffs_omitted").is_none());
        let events = events.into_inner().unwrap();
        let replay = |omit: &str, changes: &Files| -> Result<()> {
            let mut tracker = Replay::for_job(1, false, policy.clone());
            tracker.record(&team, "plan", "Lead", "task_graph", &plan().to_string())?;
            for (p, a, k, m) in &events {
                if k != omit {
                    tracker.record(&team, p, a, k, m)?
                }
            }
            tracker.verify(changes)
        };
        replay("", &files).unwrap();
        for kind in [
            "task_started",
            "task_completed",
            "file_merged",
            "conflict_detected",
            "workspace_merged",
        ] {
            assert!(replay(kind, &files).is_err(), "{kind}");
        }
        let mut altered = files;
        altered.insert("result.py".into(), "changed".into());
        assert!(replay("", &altered).is_err());
    }

    #[test]
    fn unresolved_or_unauthorized_resolution_blocks_descendants() {
        let team = team();
        let mut graph = Graph::parse(&plan().to_string(), &team).unwrap();
        for resolution in [
            json!({"path":"other.py","content":"no"}),
            json!({"path":"shared.py","content":"left"}),
            json!({"path":"shared.py","content":"<<<<<<< left"}),
        ] {
            let events = Mutex::new(Vec::new());
            let base = json!({"source":{"shared.py":"original"}}).to_string();
            let result = graph.execute(&Round {
                routes: &Default::default(),
                correction_target: vec![],
                answer: &|_| {},
                interactive: None,
                team: &team,
                inputs: &HashMap::from([("Backend", base.clone()), ("Frontend", base)]),
                stage: "cook",
                attempt: 1,
                guidance: "",
                goal: "feature",
                feedback: "",
                prior: &HashMap::new(),
                cancel: &AtomicBool::new(false),
                emit: &|_, _, k, _| events.lock().unwrap().push(k.to_string()),
                invoke: &|a, p| {
                    assert!(!p.contains("\"id\":\"finish\""));
                    if p.contains("Resolve a merge conflict") {
                        return Ok(resolution.to_string());
                    }
                    let text = if a.name == "Frontend" {
                        "right"
                    } else {
                        "left"
                    };
                    Ok(
                        json!({"summary":"result","files":[{"path":"shared.py","content":text}]})
                            .to_string(),
                    )
                },
            });
            assert!(result.is_err());
            let log = events.into_inner().unwrap();
            assert!(log.iter().any(|k| k == "task_blocked"));
            assert!(!log.iter().any(|k| k == "workspace_merged"));
        }
    }
}

#[cfg(test)]
mod recovery_tests;
