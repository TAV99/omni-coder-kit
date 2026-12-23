//! The UI never opens the database. Core serializes mutations and event appends.
use crate::{Agent, label, validate_team, worker::artifacts, workspace};
mod activity;
mod agents;
mod conversation;
mod dialogue;
pub(crate) mod discovery;
pub(crate) mod memory;
mod questions;
pub(crate) mod quota;
mod replan;
#[cfg(test)]
pub(crate) use replan::autonomy_tests::replan as autonomy_replan_fixture;
mod session;
pub(crate) mod steering;
pub(crate) mod tools;
mod usage;
mod workspaces;
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Job {
    pub key: String,
    pub project: PathBuf,
    pub goal: String,
    pub team: Vec<Agent>,
    pub rehearsal: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub coordinated: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub interactive: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub interactive_questions: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub worker_questions: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_policy: Option<crate::graph::Policy>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub local_tools: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub structural_replans: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lead_notes: Vec<crate::memory::Selection>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub manual_recovery: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub test: Option<String>,
    #[serde(default)]
    pub allow_paid: bool,
    #[serde(default)]
    pub parent: Option<i64>,
    #[serde(default)]
    pub share_handoff: bool,
}
pub(crate) struct Launch {
    pub id: i64,
    pub job: Job,
    pub handoff: String,
    pub resume: Option<Box<crate::engine::Resume>>,
}
enum Editing<'a> {
    Preserve,
    Fresh(Option<&'a crate::worker::providers::Pins>),
}

pub(crate) enum Started {
    Probe(Vec<Agent>),
    Existing(i64),
    New(Box<Launch>),
}

pub(crate) struct Store(Connection);
pub(crate) const MAX_EVENT_BYTES: usize = 65536;
const INTERRUPTED: &str =
    "Service stopped before the previous run finished. Review the activity before retrying.";

const SETTLEMENT_FAILED: &str =
    "Could not persist the final result. Review activity before recovery.";

// Schema v3 stores only a terminal message. Match Core-owned forms, including
// old journals, without searching arbitrary diagnostics for provider keywords.
fn run_error_code(status: &str, error: &str) -> Option<&'static str> {
    match (status, error) {
        ("interrupted", INTERRUPTED) => return Some("service_interrupted"),
        ("interrupted", SETTLEMENT_FAILED) => return Some("settlement_failed"),
        ("failed", _) => (),
        _ => return None,
    }
    if let Some(code) = crate::run_budget::code(error) {
        return Some(code);
    }
    if let Some((role, cause)) = error.split_once(" failed: ")
        && label(role)
    {
        return match cause {
            "Check CLI sign-in" => Some("auth_required"),
            "CLI usage limit reached"
            | "CLI usage limit reached earlier in this run"
            | "CLI usage limit reached. Check the account reset time"
            | "Codex CLI usage limit reached"
            | "AGY CLI usage limit reached"
            | "Claude CLI usage limit reached. Check the account reset time"
            | "Provider quota or rate limit reached" => Some("quota_exhausted"),
            _ => None,
        };
    }
    // Graph::execute appends the final wave's task IDs and failure reasons.
    // Earlier recovered failures are not the cause of the terminal state.
    let (cause, failures) = error.strip_suffix(')')?.split_once(" (")?;
    let failures: std::collections::BTreeMap<String, String> =
        serde_json::from_str(failures).ok()?;
    if failures.is_empty() {
        return None;
    }
    if let Some(code) = crate::run_budget::code(cause) {
        return Some(code);
    }
    if cause == crate::graph::WORKSPACE_FAILURE
        && failures.values().any(|v| v == "workspace_failed")
    {
        return Some("workspace_failed");
    }
    if cause == crate::usage::LIMIT && failures.values().any(|v| v == "worker_context_limit") {
        return Some("worker_context_limit");
    }
    for (code, message) in crate::worker::providers::FAILURES {
        if cause == message && failures.values().any(|v| v == code) {
            return Some(code);
        }
    }
    if cause == "Worker recovery budget exhausted" {
        return Some("recovery_exhausted");
    }
    if cause.starts_with("Check CLI sign-in for ")
        && cause.ends_with(", then retry the run")
        && failures.values().any(|reason| reason == "auth_required")
    {
        return Some("auth_required");
    }
    let task = cause.strip_prefix("No authorized CLI worker available for ")?;
    if !label(task) {
        return None;
    }
    Some(
        if failures.get(task).is_some_and(|reason| reason == "quota") {
            "quota_exhausted"
        } else {
            "no_authorized_worker"
        },
    )
}

#[derive(Debug)]
pub(crate) struct NoCapacity;

impl std::fmt::Display for NoCapacity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Service is busy")
    }
}
impl std::error::Error for NoCapacity {}

// Replay the authoritative assignments, proposals and decision inside the
// settlement transaction. Never use the phase name as proof of review.
pub(crate) fn reviewed_output(
    tx: &Connection,
    id: i64,
) -> Result<(String, Option<workspace::Evidence>, workspace::Files)> {
    let raw: String = tx.query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))?;
    let job: Job = serde_json::from_str(&raw)?;
    crate::validate_recorded_team(&job.team)?;
    crate::graph::validate_mode(&job.team, job.coordinated, job.test.as_deref())?;
    workspace::validate_mode(
        &job.team,
        job.test.as_deref(),
        job.rehearsal,
        job.allow_paid,
    )?;
    let reviewer = &job
        .team
        .iter()
        .find(|a| a.role == "reviewer")
        .context("No reviewer")?
        .name;
    let workers = job
        .team
        .iter()
        .filter(|a| a.role == "worker")
        .map(|a| a.name.as_str())
        .collect::<Vec<_>>();
    let mut tools = tools::Replay::default();
    let mut routes = crate::routes::RouteReplay::default();
    let mut awaiting = None;
    let mut approved = None;
    let mut assignments = Vec::new();
    let mut proposals = std::collections::HashMap::new();
    let mut graph =
        crate::graph::Replay::for_job(id, job.structural_replans, job.execution_policy.clone());
    let mut verdict = None;
    let mut proof: Option<workspace::Evidence> = None;
    let mut changes = workspace::Files::new();
    let mut corrections = 0;
    let mut build_digest = None;
    let mut expected_phase = "cook";
    let mut stmt =
        tx.prepare("SELECT phase,agent,kind,message,seq FROM events WHERE run_id=?1 ORDER BY seq")?;
    let mut rows = stmt.query([id])?;
    while let Some(row) = rows.next()? {
        let phase: String = row.get(0)?;
        let agent: String = row.get(1)?;
        let kind: String = row.get(2)?;
        let message: String = row.get(3)?;
        let message =
            if artifacts::enabled(&job) && matches!(kind.as_str(), "proposal" | "task_completed") {
                artifacts::load(tx, row.get(4)?, &message, false)?
            } else {
                message
            };
        routes.record(&job.team, &agent, &kind, &message)?;
        if kind.starts_with("tool_")
            || job.local_tools
                && phase == "plan"
                && matches!(
                    kind.as_str(),
                    "session_plan" | "awaiting_input" | "plan_approved"
                )
        {
            ensure!(
                job.local_tools && job.interactive && phase == "plan",
                "Unexpected tool record"
            );
            tools.record(id, &agent, &kind, serde_json::from_str(&message)?)?;
        }
        if job.interactive && phase == "plan" {
            match kind.as_str() {
                "awaiting_input" => {
                    let gate: Value = serde_json::from_str(&message)?;
                    ensure!(
                        agent == "Core" && gate["kind"] == "plan" && approved.is_none(),
                        "Invalid plan gate"
                    );
                    ensure!(
                        gate.get("execution_policy").cloned()
                            == job.execution_policy.as_ref().map(|p| json!(p)),
                        "Plan policy differs from job"
                    );
                    awaiting = Some(gate);
                }
                "plan_approved" => {
                    let decision: Value = serde_json::from_str(&message)?;
                    let gate = awaiting.take().context("No proposed plan")?;
                    ensure!(
                        agent == "Human" && decision["version"] == gate["version"],
                        "Approval does not match plan"
                    );
                    approved = Some(gate["tasks"].clone());
                }
                "plan_change_requested" => awaiting = None,
                "task_graph" => {
                    let plan: Value = serde_json::from_str(&message)?;
                    ensure!(
                        approved.as_ref() == Some(&plan["tasks"]),
                        "Unapproved graph"
                    );
                }
                "assignment" => {
                    let tasks = approved
                        .as_ref()
                        .and_then(Value::as_array)
                        .context("Missing plan approval")?;
                    ensure!(
                        job.coordinated
                            || tasks
                                .iter()
                                .any(|t| t["worker"] == agent && t["task"] == message),
                        "Unapproved assignment"
                    );
                }
                _ => {}
            }
        }
        if job.coordinated {
            graph.record(&job.team, &phase, &agent, &kind, &message)?;
        }
        match kind.as_str() {
            "assignment" => {
                ensure!(
                    phase == "plan"
                        && expected_phase == "cook"
                        && proposals.is_empty()
                        && !message.trim().is_empty()
                        && workers.contains(&agent.as_str())
                        && !assignments.iter().any(|(name, _)| name == &agent),
                    "Invalid assignment"
                );
                assignments.push((agent, message));
            }
            "proposal" => {
                ensure!(
                    verdict.is_none()
                        && phase == expected_phase
                        && workers.contains(&agent.as_str())
                        && !message.trim().is_empty(),
                    "Unexpected proposal"
                );
                ensure!(
                    proposals.insert(agent, message).is_none(),
                    "Duplicate proposal"
                );
            }
            "build_passed" => {
                ensure!(
                    agent == "Core"
                        && phase == "build"
                        && verdict.is_none()
                        && proof.is_none()
                        && build_digest.is_none()
                        && proposals.len() == workers.len()
                        && job
                            .test
                            .as_ref()
                            .is_some_and(|t| !workspace::configs(t).is_empty()),
                    "Unexpected build evidence"
                );
                build_digest = Some(message);
            }
            "tests_passed" | "tests_failed" | "build_failed" => {
                let test = job.test.as_deref().context("Unexpected test evidence")?;
                ensure!(
                    agent == "Core"
                        && phase
                            == if kind == "build_failed" {
                                "build"
                            } else {
                                "test"
                            }
                        && verdict.is_none()
                        && proof.is_none()
                        && proposals.len() == workers.len()
                        && assignments.len() == workers.len(),
                    "Unexpected test result"
                );
                if kind != "tests_passed" {
                    build_digest = None;
                    corrections += 1;
                    ensure!(
                        corrections
                            <= if job
                                .execution_policy
                                .as_ref()
                                .and_then(|p| p.autonomy)
                                .is_some_and(crate::graph::Autonomy::corrects)
                            {
                                3
                            } else {
                                2
                            },
                        "Test correction limit"
                    );
                    proposals.clear();
                    expected_phase = "fix";
                } else {
                    let evidence: workspace::Evidence = serde_json::from_str(&message)?;
                    if !workspace::configs(test).is_empty() {
                        ensure!(
                            build_digest.take().as_ref() == Some(&evidence.digest),
                            "Missing matching build evidence"
                        );
                    }
                    changes =
                        workspace::edits_for(&job.team, &proposals, artifacts::enabled(&job))?;
                    if job.coordinated {
                        graph.verify(&changes)?;
                    }
                    workspace::check_creation_grants(&job.team, &evidence.base)?;
                    evidence.verify(&changes, test)?;
                    proof = Some(evidence);
                }
            }
            "review_approved" | "needs_fix" | "review_rejected" => {
                if !job.rehearsal {
                    routes.verify_review(&job.team)?;
                }
                ensure!(
                    job.test.is_none() || proof.is_some(),
                    "No passing tests for this candidate"
                );
                ensure!(
                    verdict.is_none()
                        && phase == "check"
                        && &agent == reviewer
                        && proposals.len() == workers.len()
                        && assignments.len() == workers.len()
                        && !message.trim().is_empty(),
                    "Review evidence does not match this task"
                );
                if kind == "needs_fix" {
                    corrections += 1;
                    ensure!(
                        corrections
                            <= if job
                                .execution_policy
                                .as_ref()
                                .and_then(|p| p.autonomy)
                                .is_some_and(crate::graph::Autonomy::corrects)
                            {
                                3
                            } else if job.test.is_some() {
                                2
                            } else {
                                1
                            },
                        "Review correction limit"
                    );
                    proof = None;
                    proposals.clear();
                    expected_phase = "fix";
                } else {
                    ensure!(kind == "review_approved", "Review is unresolved");
                    verdict = Some(message);
                }
            }
            _ => {}
        }
    }
    let notes = verdict.context("Missing independent review")?;
    let mut parts = vec![if job.rehearsal {
        "Rehearsal".to_owned()
    } else if job.test.is_some() {
        "Tested changes".to_owned()
    } else {
        "Proposals".to_owned()
    }];
    for (name, mut task) in assignments {
        if let Some(effective) = graph.replacement_graph() {
            task = effective.assignment(&name);
        }
        let text = proposals.get(&name).context("Missing worker output")?;
        let result = if artifacts::enabled(&job) {
            artifacts::receipt(text).to_string()
        } else {
            text.clone()
        };
        parts.push(format!("## {name} — {task}\n{result}"));
    }
    parts.push(format!("## Review by {reviewer}\n{notes}"));
    Ok((parts.join("\n\n"), proof, changes))
}

impl Store {
    pub fn open(home: &Path) -> Result<Self> {
        let mut db = Connection::open(home.join("core.sqlite3"))?;
        let version: i64 = db.pragma_query_value(None, "user_version", |r| r.get(0))?;
        ensure!(version <= 3, "Unsupported database version {version}");
        db.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;",
        )?;
        let tx = db.transaction()?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS teams(name TEXT PRIMARY KEY, team TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS runs(
       id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, project TEXT NOT NULL, job TEXT NOT NULL,
       status TEXT NOT NULL, phase TEXT NOT NULL, output TEXT, error TEXT, started INTEGER NOT NULL DEFAULT(unixepoch()),
       finished INTEGER, parent INTEGER REFERENCES runs(id));

    CREATE TABLE IF NOT EXISTS mcp_calls(
        run_id INTEGER NOT NULL REFERENCES runs(id), ordinal INTEGER NOT NULL,
        role TEXT NOT NULL, server_id TEXT NOT NULL, operation TEXT NOT NULL,
        mode TEXT NOT NULL, state TEXT NOT NULL, started INTEGER NOT NULL DEFAULT(unixepoch()),
        PRIMARY KEY(run_id,ordinal));
    CREATE TABLE IF NOT EXISTS worker_requests(
        run_id INTEGER PRIMARY KEY REFERENCES runs(id), digest TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS events(
       seq INTEGER PRIMARY KEY, run_id INTEGER NOT NULL REFERENCES runs(id), phase TEXT NOT NULL, agent TEXT NOT NULL,
       message TEXT NOT NULL, at INTEGER NOT NULL DEFAULT(unixepoch()));
    CREATE INDEX IF NOT EXISTS project_history ON runs(project,id);
    CREATE INDEX IF NOT EXISTS run_events ON events(run_id,seq);")?;
        if version < 2 {
            tx.execute_batch("ALTER TABLE events ADD COLUMN kind TEXT NOT NULL DEFAULT 'activity';
            DROP INDEX IF EXISTS active_project;
            CREATE UNIQUE INDEX active_project ON runs(project) WHERE status IN ('running','paused','cancelling');")?;
        }
        if version < 3 {
            memory::migrate(&tx)?;
        }
        tx.execute(
            "UPDATE mcp_calls SET state='interrupted' WHERE state IN ('pending','running')",
            [],
        )?;
        discovery::migrate(&tx)?;
        artifacts::migrate(&tx)?;
        tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) SELECT id,phase,'Core','interrupted',?1 FROM runs WHERE status IN ('running','paused','cancelling')",[INTERRUPTED])?;
        tx.execute("UPDATE runs SET status='interrupted', error=?1,finished=unixepoch() WHERE status IN ('running','paused','cancelling')",[INTERRUPTED])?;
        if version < 3 {
            tx.pragma_update(None, "user_version", 3)?;
        }
        tx.commit()?;
        // Bound steady-state writer contention. Startup migrations retain
        // SQLite's longer default wait before clients can connect.
        db.busy_timeout(std::time::Duration::from_millis(500))?;
        Ok(Self(db))
    }

    pub fn save(&self, name: &str, team: &[Agent]) -> Result<()> {
        ensure!(label(name), "Invalid team name");
        crate::context::check_text(name)?;
        validate_team(team)?;
        self.0.execute(
            "INSERT INTO teams VALUES(?1,?2) ON CONFLICT(name) DO UPDATE SET team=excluded.team",
            params![name, serde_json::to_string(team)?],
        )?;
        Ok(())
    }
    pub fn team(&self, name: &str) -> Result<Vec<Agent>> {
        let raw: String = self
            .0
            .query_row("SELECT team FROM teams WHERE name=?1", [name], |r| r.get(0))
            .context("Unknown preset")?;
        Ok(serde_json::from_str(&raw)?)
    }
    pub fn teams(&self) -> Result<Vec<String>> {
        let mut stmt = self
            .0
            .prepare("SELECT name FROM teams ORDER BY name LIMIT 500")?;
        Ok(stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }
    #[cfg(test)]
    pub fn start(&mut self, job: Job, capacity: bool) -> Result<Started> {
        self.start_with_session(job, capacity, None, None, Editing::Preserve)
    }

    pub(crate) fn start_request(
        &mut self,
        job: Job,
        capacity: bool,
        pins: Option<&crate::worker::providers::Pins>,
    ) -> Result<Started> {
        let mode = if job.test.is_some() && !crate::worker::providers::legacy() {
            Editing::Fresh(pins)
        } else {
            Editing::Preserve
        };
        self.start_with_session(job, capacity, None, None, mode)
    }

    fn start_with_session(
        &mut self,
        mut job: Job,
        capacity: bool,
        session: Option<(i64, Box<crate::engine::Resume>)>,
        link: Option<discovery::Step>,
        editing: Editing<'_>,
    ) -> Result<Started> {
        let profiled = job
            .execution_policy
            .as_ref()
            .is_some_and(|p| p.autonomy.is_some());
        let expands = profiled && matches!(&editing, Editing::Fresh(_));
        if profiled {
            ensure!(
                !job.rehearsal && (expands || job.interactive && job.coordinated),
                "Autonomy requires live interactive coordination after expansion"
            );
        }
        ensure!(
            !job.allow_paid || job.team.iter().all(|a| a.fallback_clis.is_empty()),
            "Role recovery requires CLI-only execution"
        );
        ensure!(
            !job.interactive || (!job.allow_paid && job.team.iter().all(|a| a.connection == "cli")),
            "Interactive runs require CLI only"
        );
        if let Some(policy) = &job.execution_policy {
            ensure!(
                policy.autonomy.is_some() || (job.interactive && job.coordinated && !job.rehearsal),
                "Execution policy requires live interactive coordination"
            );
            policy.validate_request(expands)?;
        }
        ensure!(
            !job.worker_questions || (job.interactive && job.coordinated && !job.rehearsal),
            "Worker questions require live interactive coordination"
        );
        ensure!(
            !job.manual_recovery || expands || job.interactive && job.coordinated,
            "Manual recovery requires interactive coordination"
        );
        ensure!(
            !job.interactive_questions || expands || job.interactive,
            "Questions require interactive CLI mode"
        );
        ensure!(
            !job.local_tools || job.interactive && !job.rehearsal,
            "Local tools require live interactive CLI mode"
        );
        ensure!(
            !job.structural_replans || job.interactive && job.coordinated,
            "Structural replans require interactive coordination"
        );
        crate::context::check_text(&job.key)?;
        crate::context::check_text(&job.goal)?;
        ensure!(
            label(&job.key),
            "Provide a unique request key using letters, numbers, spaces, _ or -"
        );
        ensure!(
            job.lead_notes.is_empty()
                || (!job.rehearsal
                    && !job.allow_paid
                    && job.team.iter().all(|a| a.connection == "cli")),
            "Lead notes require live CLI-only execution"
        );
        let mut raw = serde_json::to_string(&job)?;
        let existing: Option<(i64, String)> = self
            .0
            .query_row("SELECT id,job FROM runs WHERE key=?1", [&job.key], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()?;
        if let Some((id, saved)) = existing {
            let recovered = self
                .0
                .prepare("SELECT 1 FROM events WHERE run_id=?1 AND kind='session_recovered'")?
                .exists([id])?;
            let original: Option<String> = self
                .0
                .query_row(
                    "SELECT digest FROM worker_requests WHERE run_id=?1",
                    [id],
                    |r| r.get(0),
                )
                .optional()?;
            let same =
                original.map_or_else(|| raw == saved, |digest| workspace::hash(&raw) == digest);
            ensure!(
                link.is_none() && session.is_none() && !recovered && same,
                "Request key already used for different input"
            );
            return Ok(Started::Existing(id));
        }
        ensure!(capacity, NoCapacity);
        ensure!(
            !job.goal.trim().is_empty() && job.goal.len() <= 8192 && !job.goal.contains('\0'),
            "Goal must contain 1–8192 bytes of text"
        );
        ensure!(
            job.project.is_absolute()
                && job.project.is_dir()
                && job.project.canonicalize()?.as_os_str() == job.project.as_os_str(),
            "Use a canonical absolute project directory"
        );
        validate_team(&job.team)?;
        crate::graph::validate_mode(&job.team, job.coordinated || expands, job.test.as_deref())?;
        workspace::validate_mode(
            &job.team,
            job.test.as_deref(),
            job.rehearsal,
            job.allow_paid,
        )?;
        ensure!(
            job.rehearsal || job.allow_paid || !job.team.iter().any(|a| a.connection == "api"),
            "Paid API use requires explicit consent on each run"
        );
        let profile = job.execution_policy.as_ref().and_then(|p| p.autonomy);
        let mut request_digest = profile.map(|_| workspace::hash(&raw));
        if let Editing::Fresh(check) = editing {
            let Some(pins) = check else {
                return Ok(Started::Probe(job.team));
            };
            request_digest = Some(workspace::hash(&raw));
            job.execution_policy = Some(crate::graph::Policy::fresh(
                job.execution_policy,
                &job.team,
                pins,
            )?);
            job.interactive = true;
            job.coordinated = true;
            raw = serde_json::to_string(&job)?;
        }
        if let Some(profile) = profile {
            ensure!(
                job.interactive && job.coordinated && !job.rehearsal,
                "Autonomy requires live interactive coordination after expansion"
            );
            job.execution_policy.as_ref().unwrap().validate_result()?;
            if profile == crate::graph::Autonomy::Strict {
                job.manual_recovery = true;
                job.interactive_questions = true;
            }
            raw = serde_json::to_string(&job)?;
        }
        let mut handoff = String::new();
        let source = session.as_ref().map(|(id, _)| *id);
        let mut resume = session.map(|(_, resume)| resume);
        if let Some(parent) = job.parent {
            let (prior, status): (String, String) = self
                .0
                .query_row("SELECT job,status FROM runs WHERE id=?1", [parent], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .context("Missing parent run")?;
            let prev: Job = serde_json::from_str(&prior)?;
            ensure!(
                prev.project == job.project
                    && prev.goal == job.goal
                    && prev.rehearsal == job.rehearsal
                    && prev.test == job.test
                    && prev.coordinated == job.coordinated,
                "Retry must retain project, goal and mode"
            );
            ensure!(
                matches!(status.as_str(), "cancelled" | "failed" | "interrupted"),
                "Only stopped or failed runs can be retried"
            );
            if job.share_handoff {
                handoff = self.handoff(parent)?;
            } else if resume.is_none()
                && job.coordinated
                && prev.team == job.team
                && prev.execution_policy == job.execution_policy
                && prev.lead_notes == job.lead_notes
                && !prev.share_handoff
                && !self
                    .0
                    .prepare("SELECT 1 FROM events WHERE run_id=?1 AND kind IN ('steer_requested','tool_requested','replan_applied')")?
                    .exists([parent])?
            {
                resume = self.retry_material(parent, &status, &prev, &job)?;
            }
        } else {
            ensure!(!job.share_handoff, "Handoff requires a parent run");
        }
        let tx = self.0.transaction()?;
        memory::resolve(&tx, &job.project, &job.lead_notes)?;
        tx.execute("INSERT INTO runs(key,project,job,parent,status,phase) VALUES(?1,?2,?3,?4,'running','think')",
        params![job.key,job.project.to_str(),raw,job.parent]).context("Cannot start another run on this project while one is active")?;
        let id = tx.last_insert_rowid();
        if let Some(digest) = request_digest {
            tx.execute(
                "INSERT INTO worker_requests(run_id,digest) VALUES(?1,?2)",
                (id, digest),
            )?;
        }
        let mode = if job.rehearsal {
            "Local rehearsal. No providers called."
        } else {
            "Live provider run. Team and permissions locked for this run."
        };
        tx.execute(
            "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'think','Core','started',?2)",
            (id, mode),
        )?;
        if !job.lead_notes.is_empty() {
            tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'think','Core','lead_notes_selected',?2)",
                (id,json!({"lead_notes":job.lead_notes}).to_string()))?;
        }
        if job.share_handoff {
            tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'think','Core','handoff','Previous activity shared with the new Lead by request.')",[id])?;
        }
        if let Some(source) = source {
            let mut receipt = json!({"parent":job.parent,"source":source});
            if let Some(point) = resume.as_ref().and_then(|r| r.rewind.as_ref()) {
                receipt["wave"] = json!(point);
            }
            tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'think','Core','session_recovered',?2)",
                (id,receipt.to_string()))?;
        }
        if let Some(step) = link {
            step.link(&tx, id)?;
        }
        tx.commit()?;
        Ok(Started::New(Box::new(Launch {
            id,
            job,
            handoff,
            resume,
        })))
    }

    pub fn handoff(&self, id: i64) -> Result<String> {
        let mut stmt = self.0.prepare(
            "SELECT phase,agent,message FROM events WHERE run_id=?1 AND NOT (kind='replan_requested' AND CASE WHEN json_valid(message) THEN json_extract(message,'$.request_id') IS NOT NULL ELSE 0 END) AND kind NOT IN ('cli_usage','run_budget_reserved','run_budget_blocked','worker_question','worker_lead_answer','worker_peer_checked','worker_escalated','worker_answer','context_budget','lead_notes_selected','replan_proposed','replan_expired','replan_applied','replan_rejected','tool_requested','tool_decided','tool_started','tool_finished','quota_policy_changed','quota_observed','quota_wait_started','quota_wait_ended','quota_retry_claimed','steer_requested','steer_proposed','steer_decided','steer_applied','steer_expired','question_opened','question_answered','lead_message','lead_delivered','lead_answer','lead_answer_failed','session_plan','session_recovered','task_completed','skills_resolved','git_prepared','git_committed','github_pending','github_verified','github_observed','github_refresh_failed') ORDER BY seq DESC LIMIT 12",
        )?;
        let mut rows = stmt.query([id])?;
        let mut items = vec![];
        while let Some(row) = rows.next()? {
            let message: String = row.get(2)?;
            let item = format!(
                "[{} / {}] {}",
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                message.chars().take(380).collect::<String>()
            );
            if items.iter().map(String::len).sum::<usize>() + item.len() > 8100 {
                break;
            }
            items.push(item);
        }
        ensure!(!items.is_empty(), "No handoff found");
        items.reverse();
        Ok(items.join("\n"))
    }

    pub fn update(
        &mut self,
        id: i64,
        phase: &str,
        agent: &str,
        kind: &str,
        message: &str,
    ) -> Result<()> {
        let tx = self.0.transaction()?;
        ensure!(
            tx.execute(
                "UPDATE runs SET phase=?2 WHERE id=?1 AND status='running'",
                (id, phase)
            )? == 1,
            "Run no longer active"
        );
        let profiled_gate = kind == "awaiting_input"
            && serde_json::from_str::<Value>(message).is_ok_and(|v| v["kind"] == "correction")
            && tx
                .query_row("SELECT job FROM runs WHERE id=?1", [id], |r| {
                    r.get::<_, String>(0)
                })
                .ok()
                .and_then(|s| serde_json::from_str::<Job>(&s).ok())
                .and_then(|j| j.execution_policy)
                .and_then(|p| p.autonomy)
                .is_some_and(crate::graph::Autonomy::corrects);
        artifacts::publish(
            &tx,
            id,
            phase,
            agent,
            if profiled_gate {
                "correction_proposed"
            } else {
                kind
            },
            message,
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn pause(&mut self, id: i64, paused: bool) -> Result<()> {
        let (old, new, kind) = if paused {
            ("running", "paused", "paused")
        } else {
            ("paused", "running", "resumed")
        };
        let tx = self.0.transaction()?;
        ensure!(
            tx.execute(
                "UPDATE runs SET status=?2 WHERE id=?1 AND status=?3",
                (id, new, old)
            )? == 1,
            "Invalid pause transition"
        );
        tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) SELECT id,phase,'Core',?2,?2 FROM runs WHERE id=?1",(id,kind))?;
        tx.commit()?;
        Ok(())
    }

    pub fn cancel(&mut self, id: i64) -> Result<()> {
        let tx = self.0.transaction()?;
        ensure!(
            tx.execute(
                "UPDATE runs SET status='cancelling' WHERE id=?1 AND status IN ('running','paused')",
                [id]
            )? == 1,
            "Run is not running"
        );
        tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) SELECT id,phase,'Core','cancelling','Cancellation requested' FROM runs WHERE id=?1",[id])?;
        tx.commit()?;
        Ok(())
    }

    // A COMMIT error may have an uncertain outcome. Never replace an
    // already terminal run or emit a second terminal event.
    pub fn interrupt_unsettled(&mut self, id: i64) -> Result<()> {
        let tx = self
            .0
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let message = SETTLEMENT_FAILED;
        if tx.execute(
            "UPDATE runs SET status='interrupted',error=?2,finished=unixepoch()
            WHERE id=?1 AND status IN ('running','paused','cancelling')",
            params![id, message],
        )? == 1
        {
            tx.execute(
                "INSERT INTO events(run_id,phase,agent,kind,message)
                SELECT id,phase,'Core','interrupted',?2 FROM runs WHERE id=?1",
                params![id, message],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn finish(&mut self, id: i64, result: Result<String>) -> Result<()> {
        let tx = self.0.transaction()?;
        let (status, phase): (String, String) =
            tx.query_row("SELECT status,phase FROM runs WHERE id=?1", [id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        ensure!(
            matches!(status.as_str(), "running" | "paused" | "cancelling"),
            "Run already settled"
        );
        let (state, output, error) = if status == "cancelling" {
            tools::finish_cancelled(&tx, id)?;
            ("cancelled", None, None)
        } else {
            let verified = result.and_then(|text| {
                ensure!(
                    phase == "accept" && !text.is_empty() && text.len() <= 524288,
                    "Invalid settlement"
                );
                let (expected, _, _) = reviewed_output(&tx, id)?;
                ensure!(
                    expected == text,
                    "Submitted output differs from reviewed proposals"
                );
                Ok(expected)
            });
            match verified {
                Ok(text) => ("awaiting_human", Some(text), None),
                Err(err) => (
                    "failed",
                    None,
                    Some(format!("{err:#}").chars().take(1500).collect::<String>()),
                ),
            }
        };
        tx.execute(
            "UPDATE runs SET status=?2,output=?3,error=?4,finished=unixepoch() WHERE id=?1",
            params![id, state, output, error],
        )?;
        tx.execute(
            "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,'Core',?3,?4)",
            (id, phase, state, error.as_deref().unwrap_or(state)),
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn decide(&mut self, id: i64, params: &Value) -> Result<Value> {
        let tx = self
            .0
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let accept = params["accept"]
            .as_bool()
            .context("Expected acceptance flag")?;
        let manifest = crate::integration::inspect(&tx, id, "v1.changes", params)?;
        ensure!(
            params["digest"] == manifest["digest"]
                && params.as_object().is_some_and(|o| o.len() == 3),
            "Invalid candidate decision"
        );
        let kind = if accept {
            "candidate_accepted"
        } else {
            "candidate_rejected"
        };
        ensure!(tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) SELECT ?1,'accept','Human',?2,?3 WHERE NOT EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND kind IN ('candidate_accepted','candidate_rejected'))",params![id,kind,params["digest"].as_str()])?==1,"Candidate already decided");
        if !accept {
            tx.execute("UPDATE runs SET status='rejected' WHERE id=?1", [id])?;
        }
        tx.commit()?;
        Ok(json!({"id":id,"accepted":true}))
    }
    pub fn git_inspection(&self, id: i64) -> Result<crate::integration::shipping::Inspection> {
        crate::integration::shipping::inspect(&self.0, id)
    }

    pub fn inspect(&self, id: i64, method: &str, params: &Value) -> Result<Value> {
        let tx = self.0.unchecked_transaction()?;
        let result = crate::integration::inspect(&tx, id, method, params)?;
        tx.commit()?;
        Ok(result)
    }
    pub fn run(&self, id: i64) -> Result<Value> {
        let mut stmt = self.0.prepare(
            "SELECT job,status,phase,started,finished,output,error FROM runs WHERE id=?1",
        )?;
        let mut rows = stmt.query([id])?;
        let r = rows.next()?.context("Unknown run")?;
        let mut value: Value = serde_json::from_str(&r.get::<_, String>(0)?)?;
        value["id"] = json!(id);
        for field in ["status", "phase", "output", "error"] {
            value[field] = json!(r.get::<_, Option<String>>(field)?);
        }
        if let (Some(status), Some(error)) = (value["status"].as_str(), value["error"].as_str())
            && let Some(code) = run_error_code(status, error)
        {
            value["error_code"] = json!(code);
        }
        for field in ["started", "finished"] {
            value[field] = json!(r.get::<_, Option<i64>>(field)?);
        }
        Ok(value)
    }
    // Integration can commit on a separate connection. The cursor, graph and
    // job status must all come from one SQLite read snapshot.
    pub fn snapshot(&self, id: i64) -> Result<Value> {
        let tx = self.0.unchecked_transaction()?;
        let run = self.run(id)?;
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        let roles = self.routes(id, &team)?.roles(&team)?;
        let graph = if run["coordinated"] == true {
            self.graph(id)?
        } else {
            Value::Null
        };
        let through: i64 = tx.query_row(
            "SELECT coalesce(max(seq),0) FROM events WHERE run_id=?1",
            [id],
            |row| row.get(0),
        )?;
        let manifest: Option<String> = tx.query_row(
            "SELECT message FROM events WHERE run_id=?1 AND phase='skill' AND agent='Core' AND kind='skills_resolved'",
            [id], |row| row.get(0)).optional()?;
        let skill_manifest = manifest
            .as_deref()
            .map(serde_json::from_str::<crate::extensions::Manifest>)
            .transpose()?;
        tx.commit()?;
        Ok(
            json!({"run":run,"graph":graph,"through_seq":through,"roles":roles,"skill_manifest":skill_manifest}),
        )
    }

    pub fn graph(&self, id: i64) -> Result<Value> {
        let (raw, status): (String, String) = self
            .0
            .query_row("SELECT job,status FROM runs WHERE id=?1", [id], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })
            .context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        ensure!(job.coordinated, "This run does not use a task graph");
        Ok(self.replay(id, &job.team)?.view(id, &status))
    }
    fn replay(&self, id: i64, team: &[Agent]) -> Result<crate::graph::Replay> {
        self.replay_mode(id, team, false)
    }
    fn replay_mode(
        &self,
        id: i64,
        team: &[Agent],
        recovering: bool,
    ) -> Result<crate::graph::Replay> {
        let raw: String = self
            .0
            .query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))?;
        let job: Job = serde_json::from_str(&raw)?;
        let external = artifacts::enabled(&job);
        let mut graph =
            crate::graph::Replay::for_job(id, job.structural_replans, job.execution_policy);
        let mut stmt = self.0.prepare(
            "SELECT phase,agent,kind,message,seq FROM events WHERE run_id=?1 ORDER BY seq",
        )?;
        let mut rows = stmt.query([id])?;
        while let Some(row) = rows.next()? {
            let kind: String = row.get(2)?;
            let mut text: String = row.get(3)?;
            if external && kind == "task_completed" {
                text = artifacts::load(&self.0, row.get(4)?, &text, recovering)?;
            }
            graph.record(
                team,
                &row.get::<_, String>(0)?,
                &row.get::<_, String>(1)?,
                &kind,
                &text,
            )?;
        }
        Ok(graph)
    }

    pub fn events(&self, id: i64, after: i64, through: i64) -> Result<Value> {
        ensure!(after >= 0 && through >= after, "Invalid event cursor range");
        ensure!(
            self.0
                .prepare("SELECT 1 FROM runs WHERE id=?1")?
                .exists([id])?,
            "Unknown run"
        );
        let mut stmt = self.0.prepare(
            "SELECT seq,phase,agent,message,at,kind FROM events
             WHERE run_id=?1 AND seq>?2 AND seq<=?3 ORDER BY seq LIMIT 8",
        )?;
        let rows = stmt.query_map((id, after, through), |r| {
            Ok(json!({
                "kind": r.get::<_, String>(5)?,
                "seq": r.get::<_, i64>(0)?,
                "phase": r.get::<_, String>(1)?,
                "agent": r.get::<_, String>(2)?,
                "message": if r.get::<_,String>(5)?.starts_with("tool_") {
                    crate::tools::summary(&serde_json::from_str(&r.get::<_,String>(3)?).unwrap_or_default()).to_string()
                } else if r.get::<_,String>(5)?.starts_with("replan_") {
                    let value: Value = serde_json::from_str(&r.get::<_,String>(3)?).unwrap_or_default();
                    replan::summary(&value).to_string()
                } else { r.get::<_, String>(3)? },
                "at": r.get::<_, i64>(4)?,
            }))
        })?;
        Ok(Value::Array(rows.collect::<rusqlite::Result<_>>()?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::default_team;

    #[test]
    fn terminal_codes_only_match_known_core_forms() {
        for (message, expected) in [
            (
                r#"Task workspace verification failed ({"b":"workspace_failed"})"#,
                "workspace_failed",
            ),
            ("Review failed: Check CLI sign-in", "auth_required"),
            ("Lead failed: CLI usage limit reached", "quota_exhausted"),
            (
                "Lead failed: Codex CLI usage limit reached",
                "quota_exhausted",
            ),
            (
                "Lead failed: AGY CLI usage limit reached",
                "quota_exhausted",
            ),
            (
                "Lead failed: Claude CLI usage limit reached. Check the account reset time",
                "quota_exhausted",
            ),
            (
                r#"No authorized CLI worker available for b ({"a":"quota"})"#,
                "no_authorized_worker",
            ),
            (
                r#"Worker recovery budget exhausted ({"a":"timeout"})"#,
                "recovery_exhausted",
            ),
        ] {
            assert_eq!(
                run_error_code("failed", message),
                Some(expected),
                "{message}"
            );
            assert_eq!(run_error_code("cancelled", message), None);
        }
        for message in [
            r#"Task workspace verification failed ({"b":"quota"})"#,
            "Unrelated report: quota exceeded",
            "Tests failed: something about Check CLI sign-in",
            "No authorized CLI worker available for b (not json)",
            r#"Check CLI sign-in for claude, then retry the run ({"b":"quota"})"#,
            "Provider emitted invalid data",
            INTERRUPTED,
        ] {
            assert_eq!(run_error_code("failed", message), None);
        }
    }

    fn proposed_run(db: &mut Store, project: &Path, key: &str) -> i64 {
        let Started::New(launch) = db
            .start(
                Job {
                    interactive: false,
                    interactive_questions: false,
                    worker_questions: false,
                    execution_policy: None,
                    structural_replans: false,
                    lead_notes: Vec::new(),
                    local_tools: false,
                    manual_recovery: false,
                    key: key.into(),
                    project: project.canonicalize().unwrap(),
                    goal: "Review".into(),
                    team: default_team(),
                    rehearsal: true,
                    coordinated: false,
                    test: None,
                    allow_paid: false,
                    parent: None,
                    share_handoff: false,
                },
                true,
            )
            .unwrap()
        else {
            panic!()
        };
        let id = launch.id;
        for name in ["Backend", "Frontend"] {
            db.update(id, "plan", name, "assignment", "analysis")
                .unwrap();
        }
        for name in ["Backend", "Frontend"] {
            db.update(id, "cook", name, "proposal", "first version")
                .unwrap();
        }
        id
    }

    #[test]
    fn recovery_never_restarts_cancellation_or_an_uncheckpointed_job() {
        let home = crate::private_scratch().unwrap();
        let project = crate::private_scratch().unwrap();
        let mut db = Store::open(home.path()).unwrap();
        let id = proposed_run(&mut db, project.path(), "no plan");
        drop(db);
        let mut db = Store::open(home.path()).unwrap();
        assert_eq!(
            json!(db.recovery(id).unwrap().status)["state"],
            "no_checkpoint"
        );
        let id = proposed_run(&mut db, project.path(), "cancel");
        db.cancel(id).unwrap();
        drop(db);
        let mut db = Store::open(home.path()).unwrap();
        let saved = db.recovery(id).unwrap();
        assert_eq!(json!(saved.status)["state"], "cancellation_requested");
        assert!(db.recover(saved, "unexpected".into(), true).is_err());
    }

    #[test]
    fn settlement_uses_only_the_reviewed_correction_in_plan_order() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Store::open(dir.path()).unwrap();
        let id = proposed_run(&mut db, dir.path(), "corrected");
        db.update(id, "check", "Review", "needs_fix", "revise both")
            .unwrap();
        db.update(id, "fix", "Frontend", "proposal", "second UI")
            .unwrap();
        db.update(id, "fix", "Backend", "proposal", "second API")
            .unwrap();
        db.update(id, "check", "Review", "review_approved", "verified")
            .unwrap();
        db.update(id, "accept", "Review", "stage_started", "accept")
            .unwrap();
        let expected = "Rehearsal\n\n## Backend — analysis\nsecond API\n\n## Frontend — analysis\nsecond UI\n\n## Review by Review\nverified";
        db.finish(id, Ok(expected.into())).unwrap();
        let run = db.run(id).unwrap();
        assert_eq!(run["status"], "awaiting_human");
        assert_eq!(run["output"], expected);
    }

    #[test]
    fn phase_alone_cannot_authorize_an_unreviewed_or_superseded_result() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Store::open(dir.path()).unwrap();
        for (key, agent, stale) in [
            ("absent", None, false),
            ("wrong", Some("Backend"), false),
            ("superseded", Some("Review"), true),
            ("altered", Some("Review"), false),
        ] {
            let id = proposed_run(&mut db, dir.path(), key);
            if let Some(name) = agent {
                db.update(id, "check", name, "review_approved", "old verdict")
                    .unwrap();
            }
            if stale {
                db.update(id, "fix", "Backend", "proposal", "new version")
                    .unwrap();
            }
            db.update(id, "accept", "Review", "stage_started", "accept")
                .unwrap();
            let expected = "Rehearsal\n\n## Backend — analysis\nfirst version\n\n## Frontend — analysis\nfirst version\n\n## Review by Review\nold verdict";
            db.finish(
                id,
                Ok(if key == "altered" {
                    "tampered".into()
                } else {
                    expected.into()
                }),
            )
            .unwrap();
            let run = db.run(id).unwrap();
            assert_eq!(run["status"], "failed", "{key}");
            assert_eq!(run["output"], Value::Null);
        }
    }
}

#[cfg(test)]
pub(crate) mod autonomy_tests {
    use super::*;

    pub(crate) fn fixture(profile: &str) -> (tempfile::TempDir, Store, i64) {
        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        for name in ["a.js", "b.js", "test.js"] {
            std::fs::write(project.join(name), "// base").unwrap();
        }
        let mut team = crate::default_team();
        for (i, path) in [(1, "a.js"), (2, "b.js")] {
            team[i].permission = "edit".into();
            team[i].scope = path.into();
        }
        let mut db = Store::open(dir.path()).unwrap();
        let job: Job = serde_json::from_value(json!({"key":"test","project":project.canonicalize().unwrap(),"goal":"Sum",
            "team":team,"test":"test.js","interactive":true,"coordinated":true,"rehearsal":false,
            "execution_policy":{"autonomy":profile,"workspace":"isolated","worker_context":"task"}})).unwrap();
        let Started::New(launch) = db.start(job, true).unwrap() else {
            panic!("new run expected")
        };
        (dir, db, launch.id)
    }

    pub(crate) fn correction_fixture() -> (tempfile::TempDir, Store, i64, Value) {
        let (dir, mut db, id) = fixture("balanced");
        db.0.execute("UPDATE runs SET job=json_set(job,'$.execution_policy.workspace','snapshot') WHERE id=?1",[id]).unwrap();
        let run = db.run(id).unwrap();
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone()).unwrap();
        let tasks = json!({"tasks":[{"id":"a","task":"a","worker":"Backend","writes":["a.js"],"depends_on":[]},
            {"id":"b","task":"b","worker":"Frontend","writes":["b.js"],"depends_on":[]}]});
        let mut graph = crate::graph::Graph::parse(&tasks.to_string(), &team).unwrap();
        db.update(id, "plan", "Lead", "task_graph", &tasks.to_string())
            .unwrap();
        let inputs = std::collections::HashMap::from([
            ("Backend", json!({"source":{"a.js":"// base"}}).to_string()),
            ("Frontend", json!({"source":{"b.js":"// base"}}).to_string()),
        ]);
        let events = std::sync::Mutex::new(Vec::new());
        graph.execute(&crate::graph::Round {routes:&Default::default(),correction_target:vec![],answer:&|_|{},interactive:None,
            team:&team,inputs:&inputs,goal:"test",stage:"cook",guidance:"",attempt:1,feedback:"",prior:&Default::default(),cancel:&std::sync::atomic::AtomicBool::new(false),
            emit:&|p,a,k,m|events.lock().unwrap().push((p.to_owned(),a.to_owned(),k.to_owned(),m.to_owned())),
            invoke:&|a,_|Ok(json!({"summary":"done","files":[{"path":a.scope,"content":"module.exports=1;"}]}).to_string())}).unwrap();
        for (p, a, k, m) in events.into_inner().unwrap() {
            db.update(id, &p, &a, &k, &m).unwrap();
        }
        let review = json!({"verdict":"NEEDS_FIX","notes":"both","findings":[{"id":"F1","task_id":"a","severity":"must_fix","title":"a","suggestion":"fix"},{"id":"F2","task_id":"b","severity":"must_fix","title":"b","suggestion":"fix"}]});
        db.update(
            id,
            "check",
            "Review",
            "structured_review",
            &review.to_string(),
        )
        .unwrap();
        db.update(id, "check", "Review", "needs_fix", "both")
            .unwrap();
        let gate = json!({"kind":"correction","version":1,"findings":review["findings"]});
        db.update(id, "check", "Core", "awaiting_input", &gate.to_string())
            .unwrap();
        (dir, db, id, gate)
    }
    pub(crate) fn event_count(db: &Store, id: i64, kind: &str) -> i64 {
        db.0.query_row(
            "SELECT count(*) FROM events WHERE run_id=?1 AND kind=?2",
            (id, kind),
            |r| r.get(0),
        )
        .unwrap()
    }
    #[test]
    fn autonomy_03_pause_cancel_and_undelivered_message_block_correction() {
        for status in ["paused", "cancelling", "message"] {
            let (dir, mut db, id, gate) = correction_fixture();
            if status == "message" {
                db.update(
                    id,
                    "check",
                    "Human",
                    "lead_message",
                    r#"{"message_id":1,"text":"wait"}"#,
                )
                .unwrap();
            } else if status == "paused" {
                db.pause(id, true).unwrap();
            } else {
                db.cancel(id).unwrap();
            }
            assert!(
                Store::publish_profile(dir.path(), id, &gate, &Default::default(), true)
                    .unwrap()
                    .is_none()
            );
            assert_eq!(event_count(&db, id, "correction_requested"), 0);
        }
    }
    #[test]
    fn assign_findings_restart_replays_human_decision_once() {
        let (dir, mut db, id, mut gate) = correction_fixture();
        gate["findings"][0]["task_id"] = json!("missing");
        db.0.execute(
            "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='awaiting_input'",
            (gate.to_string(), id),
        )
        .unwrap();
        let review = json!({"verdict":"NEEDS_FIX","findings":gate["findings"]});
        db.0.execute(
            "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='structured_review'",
            (review.to_string(), id),
        )
        .unwrap();
        assert!(
            Store::publish_profile(dir.path(), id, &gate, &Default::default(), true)
                .unwrap()
                .is_none(),
            "Core must not assign the finding"
        );
        let choice = json!({"id":id,"version":1,"task_id":"a","finding_ids":["F1"],"note":"Person chooses a"});
        db.update(
            id,
            "check",
            "Human",
            "correction_requested",
            &choice.to_string(),
        )
        .unwrap();
        let before = db
            .graph(id)
            .expect("valid human assignment replays before restart");
        drop(db);
        let db = Store::open(dir.path()).unwrap();
        let after = db
            .graph(id)
            .expect("valid human assignment replays after restart");
        assert_eq!(before["tasks"], after["tasks"]);
        assert_eq!(event_count(&db, id, "correction_requested"), 1);
        for (field, value) in [
            ("finding_ids", json!(["F2"])),
            ("finding_ids", json!(["F1", "F1"])),
            ("finding_ids", json!(["unknown"])),
            ("task_id", json!("unknown")),
            ("version", json!(0)),
        ] {
            let mut forged = choice.clone();
            forged[field] = value;
            db.0.execute(
                "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='correction_requested'",
                (forged.to_string(), id),
            )
            .unwrap();
            assert!(db.graph(id).is_err(), "forged {field} accepted");
        }
        db.0.execute(
            "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='correction_requested'",
            (choice.to_string(), id),
        )
        .unwrap();
        assert!(db.graph(id).is_ok());
        assert_eq!(event_count(&db, id, "correction_requested"), 1);
    }

    #[test]
    fn autonomy_03_auto_correction_is_durable_once_and_strict_never_decides() {
        let (dir, db, id, gate) = correction_fixture();
        let decision = Store::publish_profile(dir.path(), id, &gate, &Default::default(), true)
            .unwrap()
            .unwrap();
        assert_eq!(decision["task_ids"], json!(["a", "b"]));
        assert_eq!(event_count(&db, id, "correction_requested"), 1);
        assert_eq!(event_count(&db, id, "awaiting_input"), 0);
        assert!(Store::publish_profile(dir.path(), id, &gate, &Default::default(), true).is_err());
        assert_eq!(event_count(&db, id, "correction_requested"), 1);
        assert_eq!(
            event_count(&db, id, "awaiting_input"),
            0,
            "duplicate proposal reopened a human gate"
        );
        db.0.execute(
            "UPDATE runs SET job=json_set(job,'$.execution_policy.autonomy','strict') WHERE id=?1",
            [id],
        )
        .unwrap();
        assert!(
            db.graph(id).is_err(),
            "Core correction in an otherwise valid strict journal"
        );
    }
    #[test]
    fn autonomy_02_strict_expands_false_flags_and_replays_original() {
        let (dir, mut db, id) = fixture("strict");
        let raw: String =
            db.0.query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))
                .unwrap();
        let mut job: Job = serde_json::from_str(&raw).unwrap();
        assert!(job.manual_recovery && job.interactive_questions);
        job.manual_recovery = false;
        job.interactive_questions = false;
        assert!(matches!(db.start(job,true).unwrap(),Started::Existing(n) if n==id));
        drop(dir);
    }
    #[test]
    fn autonomy_02_true_flags_are_never_relaxed() {
        for profile in ["balanced", "trusted_local"] {
            let (_dir, mut db, id) = fixture(profile);
            let raw: String =
                db.0.query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))
                    .unwrap();
            let mut job: Job = serde_json::from_str(&raw).unwrap();
            db.cancel(id).unwrap();
            db.finish(id, Err(anyhow::anyhow!("Cancelled"))).unwrap();
            job.key = "explicit".into();
            job.manual_recovery = true;
            job.interactive_questions = true;
            let Started::New(launch) = db.start(job, true).unwrap() else {
                panic!("new run")
            };
            assert!(launch.job.manual_recovery && launch.job.interactive_questions);
        }
    }
    #[test]
    fn autonomy_02_incompatible_modes_have_clear_reason() {
        let (_dir, mut db, id) = fixture("balanced");
        let raw: String =
            db.0.query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))
                .unwrap();
        for field in ["interactive", "coordinated"] {
            let mut v: Value = serde_json::from_str(&raw).unwrap();
            v[field] = json!(false);
            v["key"] = json!(field);
            let error = db
                .start(serde_json::from_value(v).unwrap(), true)
                .err()
                .unwrap()
                .to_string();
            assert!(
                error.contains("Autonomy requires live interactive coordination"),
                "{error}"
            );
        }
    }

    #[test]
    fn autonomy_01_legacy_job_bytes_are_unchanged() {
        let raw = r#"{"key":"legacy","project":"/tmp/autonomy-legacy","goal":"Sum","team":[],"rehearsal":true,"allow_paid":false,"parent":null,"share_handoff":false}"#;
        let job: Job = serde_json::from_str(raw).unwrap();
        assert_eq!(serde_json::to_string(&job).unwrap(), raw);
    }
}
