//! Private Unix IPC. Database locks are never held across model or socket calls.
use crate::{
    Agent,
    client::{MAX_REQUEST, MAX_RESPONSE, private_dir},
    engine, provider,
    store::{
        Launch, Started, Store,
        discovery::{ResultStep, Turn},
    },
};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, from_value, json};
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read, Write},
    os::fd::AsRawFd,
    os::unix::{
        fs::{DirBuilderExt, FileTypeExt, OpenOptionsExt},
        net::{UnixListener, UnixStream},
    },
    path::Path,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

// Keep the health handshake and dispatcher on the same list of wire names.
macro_rules! rpc_methods {
    ($($variant:ident => $wire:literal),+ $(,)?) => {
        enum Method { $($variant),+ }
        impl Method {
            const NAMES: &[&str] = &[$($wire),+];
            fn parse(name: &str) -> Result<Self> {
                match name {
                    $($wire => Ok(Self::$variant),)+
                    _ => bail!("Unknown method or protocol version"),
                }
            }
        }
    };
}
rpc_methods! {
    ApprovePlan => "v1.approve_plan", RequestPlanChange => "v1.request_plan_change",
    Quota => "v1.quota", SetQuotaPolicy => "v1.set_quota_policy",
    DiscoveryPreview => "v1.discovery_preview", ReplyPreview => "v1.reply_preview", Steer => "v1.steer", DecideSteering => "v1.decide_steering",
    Agents => "v1.agents",
    TaskWorkspaces => "v1.task_workspaces",
    TaskDiff => "v1.task_diff",
    ExecutionReport => "v1.execution_report",
    ContextBudget => "v1.context_budget", Memory => "v1.memory", SaveNote => "v1.save_note", ForgetNote => "v1.forget_note",
    ProposeReplan => "v1.propose_replan", Replan => "v1.replan", DecideReplan => "v1.decide_replan",
    McpInventory => "v1.mcp_inventory", McpConfigure => "v1.mcp_configure",
    Tools => "v1.tools", ToolRequest => "v1.tool_request", DecideTool => "v1.decide_tool",
    WorkerDialogue => "v1.worker_dialogue", WorkerAnswer => "v1.worker_answer",
    Questions => "v1.questions", AnswerQuestions => "v1.answer_questions",
    ThreadNote => "v1.thread_note", ThreadRename => "v1.thread_rename", ThreadArchive => "v1.thread_archive", ThreadFork => "v1.thread_fork",
    ProviderRegistry => "v1.provider_registry", TeamRoute => "v1.team_route",
    ThreadTimeline => "v1.thread_timeline",
    ProjectRead => "v1.project_read", DiscoveryOpen => "v1.discovery_open", DiscoveryRead => "v1.discovery_read",
    DiscoveryList => "v1.discovery_list", DiscoverySend => "v1.discovery_send",
    DiscoveryCancel => "v1.discovery_cancel", DesignPropose => "v1.design_propose",
    DesignEdit => "v1.design_edit", DesignDecide => "v1.design_decide", TeamPropose => "v1.team_propose",
    DesignStartPlan => "v1.design_start_plan",
    Conversation => "v1.conversation", Chat => "v1.chat",
    SendLeadMessage => "v1.send_lead_message", SendCorrection => "v1.send_correction",
    PauseTask => "v1.pause_task", ResumeTask => "v1.resume_task", StopTurn => "v1.stop_turn",
    CancelTask => "v1.cancel_task", RetryTask => "v1.retry_task", ReassignTask => "v1.reassign_task",
    RecoveryStatus => "v1.recovery_status", Recover => "v1.recover",
    RecoveryOptions => "v1.recovery_options", Changes => "v1.changes", Diff => "v1.diff",
    DecideCandidate => "v1.decide_candidate",
    GithubStatus => "v1.github_status", GithubTracking => "v1.github_tracking",
    GitDelivery => "v1.git_delivery", GitStatus => "v1.git_status", ShipDraft => "v1.ship_draft",
    Ship => "v1.ship", ExportPatch => "v1.export_patch",
    Evidence => "v1.evidence", Patch => "v1.patch", IntegrationStatus => "v1.integration_status",
    Health => "v1.health", Probe => "v1.probe", Stop => "v1.stop",
    CliStatus => "v1.cli_status", Models => "v1.models",
    Extensions => "v1.extensions",
    Providers => "v1.providers", Projects => "v1.projects", Timeline => "v1.timeline",
    History => "v1.history", Events => "v1.events", Graph => "v1.graph",
    Run => "v1.run", Snapshot => "v1.snapshot", Handoff => "v1.handoff",
    Teams => "v1.teams", Team => "v1.team", SaveTeam => "v1.save_team",
    Pause => "v1.pause", Resume => "v1.resume", Cancel => "v1.cancel", Start => "v1.start",
}

// Exhaustive by design: adding an RPC requires an explicit scheduling decision.
#[derive(Clone, Copy)]
enum Lane {
    Control,
    Ordinary,
    Slow,
}
impl Method {
    fn lane(&self) -> Lane {
        match self {
            Self::PauseTask
            | Self::ResumeTask
            | Self::StopTurn
            | Self::CancelTask
            | Self::Health
            | Self::Stop
            | Self::Events
            | Self::Snapshot
            | Self::Pause
            | Self::Resume
            | Self::Cancel => Lane::Control,
            Self::McpConfigure
            | Self::TeamRoute
            | Self::TeamPropose
            | Self::DesignStartPlan
            | Self::Recover
            | Self::GitDelivery
            | Self::GitStatus
            | Self::Probe
            | Self::CliStatus
            | Self::Models
            | Self::Providers
            | Self::Start => Lane::Slow,
            Self::ProjectRead
            | Self::DiscoverySend
            | Self::DesignPropose
            | Self::RecoveryStatus
            | Self::ThreadNote
            | Self::ThreadRename
            | Self::ThreadArchive
            | Self::ThreadFork
            | Self::DesignEdit
            | Self::DesignDecide
            | Self::ApprovePlan
            | Self::RequestPlanChange
            | Self::Quota
            | Self::SetQuotaPolicy
            | Self::DiscoveryPreview
            | Self::ReplyPreview
            | Self::Steer
            | Self::DecideSteering
            | Self::Agents
            | Self::TaskWorkspaces
            | Self::TaskDiff
            | Self::ExecutionReport
            | Self::ContextBudget
            | Self::Memory
            | Self::SaveNote
            | Self::ForgetNote
            | Self::ProposeReplan
            | Self::Replan
            | Self::DecideReplan
            | Self::McpInventory
            | Self::Tools
            | Self::ToolRequest
            | Self::DecideTool
            | Self::WorkerDialogue
            | Self::WorkerAnswer
            | Self::Questions
            | Self::AnswerQuestions
            | Self::ProviderRegistry
            | Self::ThreadTimeline
            | Self::DiscoveryOpen
            | Self::DiscoveryRead
            | Self::DiscoveryList
            | Self::DiscoveryCancel
            | Self::Conversation
            | Self::Chat
            | Self::SendLeadMessage
            | Self::SendCorrection
            | Self::RetryTask
            | Self::ReassignTask
            | Self::RecoveryOptions
            | Self::Changes
            | Self::Diff
            | Self::DecideCandidate
            | Self::GithubStatus
            | Self::GithubTracking
            | Self::ShipDraft
            | Self::Ship
            | Self::ExportPatch
            | Self::Evidence
            | Self::Patch
            | Self::IntegrationStatus
            | Self::Extensions
            | Self::Projects
            | Self::Timeline
            | Self::History
            | Self::Graph
            | Self::Run
            | Self::Handoff
            | Self::Teams
            | Self::Team
            | Self::SaveTeam => Lane::Ordinary,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CliStatusQuery {
    #[serde(default)]
    refresh: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ModelsQuery {
    provider: String,
    #[serde(default)]
    refresh: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TaskDiff {
    id: i64,
    seq: i64,
    path: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RunQuery {
    id: i64,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Recover {
    id: i64,
    wave: Option<crate::graph::Wave>,
    key: String,
}

#[derive(Deserialize)]
struct EventPage {
    id: i64,
    #[serde(default)]
    after: i64,
    through: Option<i64>,
}

#[derive(Default)]
struct Control {
    quota: Arc<crate::quota::Quota>,
    interactive: Option<Arc<crate::interaction::Interaction>>,
    cancelled: Arc<AtomicBool>,
    paused: bool,
    wake: Arc<Condvar>,
}

struct State {
    home: std::path::PathBuf,
    db: Store,
    active: HashMap<i64, Control>,
    discovery: HashMap<i64, (i64, Arc<AtomicBool>)>,
}
// The accept loop and health readers must not queue behind a SQLite writer.
type DiscoveryPreviews =
    Arc<Mutex<HashMap<(i64, i64), Arc<Mutex<crate::stream::DiscoveryPreview>>>>>;
struct Service {
    previews: DiscoveryPreviews,
    state: Mutex<State>,
    delivery: Mutex<()>,
    executions: Mutex<Vec<thread::JoinHandle<()>>>,
    stopping: AtomicBool,
    // Includes reserved slots for runs retrying a terminal transaction.
    running: AtomicUsize,
    restart_required: AtomicBool,
}
impl Service {
    fn clear_previews(&self) {
        for (_, entry) in self
            .previews
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain()
        {
            entry.lock().unwrap_or_else(|e| e.into_inner()).cancel();
        }
    }
    fn track(&self, worker: thread::JoinHandle<()>) {
        let mut workers = self.executions.lock().unwrap();
        for index in (0..workers.len()).rev() {
            if workers[index].is_finished() {
                let _ = workers.swap_remove(index).join();
            }
        }
        workers.push(worker);
    }
    fn join_executions(&self) {
        for worker in self.executions.lock().unwrap().drain(..) {
            let _ = worker.join();
        }
    }
}
type Shared = Arc<Service>;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    jsonrpc: String,
    id: Value,
    method: String,
    params: Value,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Preset {
    name: String,
    team: Vec<Agent>,
}

fn execute(shared: Shared, launch: Launch, cancel: Arc<AtomicBool>) {
    let id = launch.id;
    let (home, interactive, quota) = {
        let state = shared.state.lock().unwrap();
        let c = &state.active[&id];
        (state.home.clone(), c.interactive.clone(), c.quota.clone())
    };
    let event_failed = AtomicBool::new(false);
    let emit = |phase: &str, name: &str, kind: &str, message: &str| {
        let mut state = shared.state.lock().unwrap();
        // Never suspend a provider in the middle of a call. Its next event waits
        // here until the user resumes or cancels the run.
        while state.active[&id].paused && !cancel.load(Ordering::SeqCst) {
            let wake = state.active[&id].wake.clone();
            state = wake.wait(state).unwrap();
        }
        if cancel.load(Ordering::SeqCst) {
            return;
        }
        if let Err(e) = state.db.update(id, phase, name, kind, message)
            && !cancel.swap(true, Ordering::SeqCst)
        {
            eprintln!("Run {id} could not save activity: {e}");
            event_failed.store(true, Ordering::SeqCst);
            state.active[&id].wake.notify_all();
            if let Some(ui) = &state.active[&id].interactive {
                ui.abort();
            }
        }
        if kind == "worker_escalated"
            && !cancel.load(Ordering::SeqCst)
            && let Some(ui) = &interactive
        {
            ui.publish_worker(message);
        }
        if matches!(
            kind,
            "awaiting_input"
                | "question_opened"
                | "steer_proposed"
                | "tool_requested"
                | "replan_proposed"
        ) && !cancel.load(Ordering::SeqCst)
            && let Some(ui) = &interactive
        {
            ui.publish(message);
        }
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        engine::run_job(
            launch,
            &home,
            &cancel,
            &emit,
            interactive.as_deref(),
            &quota,
        )
    }))
    .unwrap_or_else(|_| Err(anyhow::anyhow!("Execution interrupted by a runtime error")));
    let result = if event_failed.load(Ordering::SeqCst) {
        Err(anyhow::anyhow!("Activity persistence failed"))
    } else {
        result
    };
    settle(&shared, id, result);
}

// Keep the project and its capacity slot until settlement is durable. Retry only
// the transaction, never the provider calls. Sleep outside the service lock.
fn settle(shared: &Service, id: i64, result: Result<String>) {
    let mut state = shared.state.lock().unwrap();
    // End user control immediately. The execution slot remains reserved so
    // a concurrent stop cannot strand an in-progress terminal transaction.
    state.active.remove(&id);
    for delay in [25, 50, 100, 200, 400, 0] {
        let attempt = result
            .as_ref()
            .cloned()
            .map_err(|e| anyhow::anyhow!("{e:#}"));
        let Err(error) = state.db.finish(id, attempt) else {
            break;
        };
        if delay == 0 {
            eprintln!("Run {id} settlement failed: {error}");
            if let Err(error) = state.db.interrupt_unsettled(id) {
                eprintln!("Run {id} cannot be reconciled: {error}. Restart required.");
                shared.restart_required.store(true, Ordering::Release);
            }
            break;
        }
        drop(state);
        thread::sleep(Duration::from_millis(delay));
        state = shared.state.lock().unwrap();
    }
    shared.running.fetch_sub(1, Ordering::Release);
}

// The reservation is already committed. Keep a slot until the terminal write succeeds
// or the daemon requires a restart. Never block an IPC worker on provider I/O.
// Lock order: state -> preview map -> entry is permitted; never the reverse.
// Callbacks use only the entry, never State or SQLite. RAII also covers unwind,
// failed spawn (the unstarted closure is dropped), and exhausted store retries.
struct DiscoveryLease {
    previews: DiscoveryPreviews,
    key: (i64, i64),
}
impl Drop for DiscoveryLease {
    fn drop(&mut self) {
        if let Some(entry) = self
            .previews
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.key)
        {
            entry.lock().unwrap_or_else(|e| e.into_inner()).cancel();
        }
    }
}

fn launch_discovery(
    shared: &Shared,
    mut state: std::sync::MutexGuard<'_, State>,
    turn: Box<Turn>,
) -> Result<Value> {
    let turn: Arc<Turn> = Arc::from(turn);
    let flag = Arc::new(AtomicBool::new(false));
    state
        .discovery
        .insert(turn.thread, (turn.version, flag.clone()));
    shared.running.fetch_add(1, Ordering::Release);
    let preview = Arc::new(Mutex::new(crate::stream::DiscoveryPreview::default()));
    shared
        .previews
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert((turn.thread, turn.version), preview.clone());
    let lease = DiscoveryLease {
        previews: shared.previews.clone(),
        key: (turn.thread, turn.version),
    };
    let service = shared.clone();
    let task = turn.clone();
    let cancel = flag.clone();
    match thread::Builder::new()
        .name(format!("discovery-{}", turn.thread))
        .spawn(move || {
            let _lease = lease;
            let result = std::panic::catch_unwind(|| {
                crate::store::discovery::reading::run(
                    &task,
                    &cancel,
                    || {
                        service
                            .state
                            .lock()
                            .map_err(|_| anyhow::anyhow!("Service requires restart"))?
                            .db
                            .read_granted(&task.project, &task.identity, &task.lead.provider)
                    },
                    |reads| {
                        service
                            .state
                            .lock()
                            .map_err(|_| anyhow::anyhow!("Service requires restart"))?
                            .db
                            .audit_reads(&task, reads)
                    },
                    |prompt| {
                        ensure!(!cancel.load(Ordering::Acquire), "Discovery cancelled");
                        let generation = preview
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .begin(&task.lead.provider, task.preview_kind());
                        provider::invoke_discovery(
                            &task.lead,
                            prompt,
                            &cancel,
                            &|bytes| {
                                if !cancel.load(Ordering::Acquire) {
                                    preview
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner())
                                        .push(generation, bytes);
                                }
                            },
                            matches!(task.preview_kind(), "chat" | "direct"),
                        )
                    },
                )
            })
            .unwrap_or_else(|_| Err(anyhow::anyhow!("Discovery provider failed")));
            finish_discovery(&service, &task, result, &cancel);
        }) {
        Ok(worker) => shared.track(worker),
        Err(e) => {
            drop(state);
            finish_discovery(shared, &turn, Err(e.into()), &flag);
            bail!("Could not launch discovery turn");
        }
    }
    Ok(json!({"thread":turn.thread,"version":turn.version,"replayed":false}))
}

fn finish_discovery(shared: &Service, turn: &Turn, reply: Result<String>, flag: &AtomicBool) {
    let _cleanup = DiscoveryLease {
        previews: shared.previews.clone(),
        key: (turn.thread, turn.version),
    };
    let mut state = shared.state.lock().unwrap();
    state.discovery.remove(&turn.thread);
    for delay in [25, 50, 100, 200, 400, 0] {
        if state
            .db
            .finish_discovery(turn, &reply, flag.load(Ordering::Acquire))
            .is_ok()
        {
            break;
        }
        if delay == 0 {
            shared.restart_required.store(true, Ordering::Release);
            break;
        }
        drop(state);
        thread::sleep(Duration::from_millis(delay));
        state = shared.state.lock().unwrap();
    }
    shared.running.fetch_sub(1, Ordering::Release);
}

fn dispatch(shared: &Shared, method: &str, params: Value) -> Result<Value> {
    let id = || params["id"].as_i64().context("Expected a numeric run ID");
    ensure!(params.is_object(), "Expected an object");
    let wire = method;
    let method = Method::parse(method)?;
    if matches!(method, Method::DiscoveryPreview) {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Query {
            thread: i64,
            version: i64,
            from: Option<usize>,
            generation: Option<u64>,
            epoch: Option<u64>,
        }
        let q: Query = from_value(params)?;
        let entry = shared
            .previews
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(q.thread, q.version))
            .cloned();
        let render = |p: &crate::stream::DiscoveryPreview| match q.from {
            Some(from) => p.view_from(from, q.generation, q.epoch),
            None => p.view(),
        };
        let mut view = entry.map_or_else(
            || render(&crate::stream::DiscoveryPreview::default()),
            |p| render(&p.lock().unwrap_or_else(|e| e.into_inner())),
        );
        view["thread"] = json!(q.thread);
        view["version"] = json!(q.version);
        return Ok(view);
    }
    if matches!(method, Method::Probe) {
        return Ok(json!(provider::probe()));
    }
    // CLI checks and catalog scans run CLIs: keep them outside the service lock.
    if matches!(method, Method::CliStatus) {
        let query: CliStatusQuery = from_value(params)?;
        return crate::catalog_cache::cli_status(query.refresh);
    }
    if matches!(method, Method::Models) {
        let query: ModelsQuery = from_value(params)?;
        return crate::catalog_cache::models(&query.provider, query.refresh);
    }
    if matches!(method, Method::Extensions) {
        return crate::extensions::inspect(from_value(params)?);
    }
    if matches!(method, Method::Health) {
        ensure!(!shared.state.is_poisoned(), "Service requires restart");
        ensure!(
            !shared.stopping.load(Ordering::Acquire),
            "Service is shutting down"
        );
        let mut health = json!({"protocol":1, "methods":Method::NAMES,
            "project_read_capabilities":{"version":1,"rounds":3,"bytes":49152},
            "conversation_capabilities":{"version":1,"direct":true,"change_lead":true,"note":true,"team_lead":["conversation","preset"],"read_scopes":["project","all"],"reply_bytes":131072,"preview_from":true},
            "discovery_preview_capabilities":{"version":1,"text":["claude","agy"],"thinking":["claude","codex"]},
            "worker_capabilities":crate::graph::Policy::worker_capabilities(),
            "run_budget_capabilities":crate::run_budget::Limits::capabilities(),
            "autonomy_capabilities":{"version":1,"profiles":["strict","balanced","trusted_local"],"auto_correction_rounds":2,"assign_findings":true},
            "pid":std::process::id(), "running":shared.running.load(Ordering::Acquire),
            "version":env!("CARGO_PKG_VERSION")});
        if shared.restart_required.load(Ordering::Acquire) {
            health["restart_required"] = json!(true);
        }
        return Ok(health);
    }
    if matches!(method, Method::ProjectRead) {
        let p: crate::store::discovery::reading::Setting = from_value(params)?;
        let id = crate::store::discovery::reading::identity(&p.project)?;
        let mut state = shared
            .state
            .lock()
            .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
        ensure!(
            !shared.stopping.load(Ordering::Acquire),
            "Service is shutting down"
        );
        return state.db.project_read(p, &id);
    }
    let mut state = shared
        .state
        .lock()
        .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
    ensure!(
        !shared.stopping.load(Ordering::Acquire),
        "Service is shutting down"
    );
    match method {
        Method::Stop => {
            let _idle = shared
                .delivery
                .try_lock()
                .map_err(|_| anyhow::anyhow!("Finish the local Git confirmation first"))?;
            ensure!(
                shared.running.load(Ordering::Acquire) == 0,
                "Wait for active runs or cancel them first"
            );
            shared.stopping.store(true, Ordering::Release);
            Ok(json!({"stopping":true}))
        }
        Method::TaskWorkspaces => state.db.task_workspaces(from_value::<RunQuery>(params)?.id),
        Method::TaskDiff => {
            let q: TaskDiff = from_value(params)?;
            state.db.task_diff(q.id, q.seq, &q.path)
        }
        Method::ExecutionReport => state
            .db
            .execution_report(from_value::<RunQuery>(params)?.id),
        Method::ContextBudget => state.db.context_budget(from_value::<RunQuery>(params)?.id),
        Method::Memory => state.db.memory(from_value(params)?),
        Method::SaveNote => state
            .db
            .mutate_note(crate::store::memory::Mutation::Save(from_value(params)?)),
        Method::ForgetNote => state
            .db
            .mutate_note(crate::store::memory::Mutation::Forget(from_value(params)?)),
        Method::Tools => {
            let query: RunQuery = from_value(params)?;
            let id = query.id;
            let run = state.db.run(id)?;
            let requests = state.db.tool_summaries(id, &run["status"])?;
            let ui = state.active.get(&id).and_then(|c| c.interactive.clone());
            let home = state.home.clone();
            drop(state);
            let project = Path::new(run["project"].as_str().context("Missing project")?);
            let enabled = run["local_tools"] == true;
            let mut view = crate::tools::inventory(&home, project, None);
            let catalog = ui.as_ref().and_then(|ui| ui.tool_catalog.get());
            for item in view["adapters"].as_array_mut().unwrap() {
                item["eligible"] = json!(catalog.is_some_and(|c| c.contains(item)));
            }
            let ext = crate::extensions::inspect(from_value(json!({"project":project}))?)
                .unwrap_or_default();
            view["discovered"] =
                json!({"mcp":ext["mcp"],"plugins":ext["plugins"],"sources":ext["sources"]});
            view["id"] = json!(id);
            view["enabled"] = json!(enabled);
            view["status"] = run["status"].clone();
            view["requests"] = json!(requests);
            Ok(view)
        }
        Method::ToolRequest => state.db.tool_request(from_value(params)?),
        Method::DecideTool => {
            let id = id()?;
            if let Some(r) = state.db.tool_replay(id, &params)? {
                return Ok(r);
            }
            let mut expired = false;
            if params["decision"] == "allow_once" {
                let mut gate = state.db.tool_request(from_value(
                    json!({"id":id,"request_id":params["request_id"]}),
                )?)?;
                ensure!(
                    gate["state"] == "pending" && gate["version"] == params["version"],
                    "Stale tool request"
                );
                gate.as_object_mut().unwrap().remove("state");
                let home = state.home.clone();
                let run = state.db.run(id)?;
                drop(state);
                expired = crate::tools::recheck(
                    &home,
                    Path::new(run["project"].as_str().context("Missing project")?),
                    &gate,
                )
                .is_err();
                state = shared
                    .state
                    .lock()
                    .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
                if let Some(r) = state.db.tool_replay(id, &params)? {
                    return Ok(r);
                }
            }
            let c = state.active.get(&id).context("Inactive run")?;
            ensure!(
                !c.paused && !c.cancelled.load(Ordering::SeqCst),
                "Run paused or cancelling"
            );
            let ui = c.interactive.clone().context("Not interactive")?;
            let (name, author) = if expired {
                ("expire_tool", "Core")
            } else {
                (wire, "Human")
            };
            let result = ui.command(name, &params, |kind, msg| {
                state.db.update(id, "plan", author, kind, &msg.to_string())
            })?;
            ensure!(!expired, "Tool request expired. Review a new request");
            Ok(result)
        }
        Method::Quota => {
            let q: crate::store::quota::Query = from_value(params)?;
            state.db.quota(q.id)
        }
        Method::SetQuotaPolicy => {
            let p: crate::store::quota::Policy = from_value(params)?;
            let active = state.active.contains_key(&p.id);
            let result = state.db.quota_policy(&p, active)?;
            if result["replayed"] == false {
                state
                    .active
                    .get(&p.id)
                    .context("Inactive run")?
                    .quota
                    .policy(p.max_wait_seconds);
            }
            Ok(result)
        }
        Method::ReplyPreview => {
            let q: crate::store::steering::PreviewQuery = from_value(params)?;
            let preview = state
                .active
                .get(&q.id)
                .and_then(|c| c.interactive.as_ref())
                .and_then(|ui| {
                    ui.previews
                        .lock()
                        .unwrap()
                        .get(&q.message_id)
                        .map(|p| p.view())
                });
            state.db.reply_preview(q, preview)
        }
        Method::Replan => state.db.replan(id()?, &params),
        Method::ProposeReplan | Method::DecideReplan => {
            let id = id()?;
            let propose = matches!(method, Method::ProposeReplan);
            if let Some(receipt) = state.db.replan_replay(id, &params, propose)? {
                return Ok(receipt);
            }
            let c = state.active.get(&id).context("Inactive run")?;
            ensure!(
                !c.paused && !c.cancelled.load(Ordering::SeqCst),
                "Run paused or cancelling"
            );
            let ui = c
                .interactive
                .clone()
                .filter(|ui| ui.structural_replans)
                .context("Structural replans disabled")?;
            let run = state.db.run(id)?;
            let phase = run["phase"].as_str().context("Missing phase")?;
            ensure!(matches!(phase, "cook" | "fix"), "No open task workspace");
            if propose {
                ensure!(
                    !ui.gate_open() && !ui.routes.quota.waiting(),
                    "Another gate or wait is active"
                );
                ui.steering.lock().unwrap().propose(&params, |v| {
                    state
                        .db
                        .update(id, phase, "Human", "replan_requested", &v.to_string())
                })
            } else {
                ui.command(wire, &params, |kind, v| {
                    state.db.commit_replan(id, phase, kind, v)
                })
            }
        }
        Method::Steer => {
            crate::steering::fields(&params, &["id", "key", "task_id", "text"])?;
            crate::steering::instruction(params["text"].as_str().context("Missing text")?, 2048)?;
            let id = id()?;
            if let Some(r) = state.db.steering_replay(id, &params, "steer_requested")? {
                return Ok(r);
            }
            let c = state.active.get(&id).context("Inactive run")?;
            ensure!(
                !c.paused && !c.cancelled.load(Ordering::SeqCst),
                "Run paused or cancelling"
            );
            let ui = c.interactive.clone().context("Not interactive")?;
            ensure!(!ui.gate_open(), "Another gate is open");
            let run = state.db.run(id)?;
            ensure!(run["coordinated"] == true, "Steering requires coordination");
            let phase = run["phase"].as_str().context("Missing phase")?;
            ui.steering.lock().unwrap().queue(&params, |kind, v| {
                state.db.update(id, phase, "Human", kind, &v.to_string())
            })
        }
        Method::Agents => state.db.agents(from_value(params)?),
        Method::Questions => state.db.questions(from_value(params)?),
        Method::Conversation => {
            let can_send = state.active.get(&id()?).is_some_and(|control| {
                !control.paused
                    && !control.cancelled.load(Ordering::SeqCst)
                    && control.interactive.as_ref().is_some_and(|ui| ui.can_chat())
            });
            state.db.conversation(from_value(params)?, can_send)
        }
        Method::History => state.db.history(from_value(params)?),
        Method::Projects => state.db.projects(from_value(params)?),
        Method::Timeline => state.db.timeline(from_value(params)?),
        Method::Providers => {
            let routes = if params.get("id").is_some() {
                state.db.provider_activity(id()?)?
            } else {
                Default::default()
            };
            drop(state);
            let mut info = json!({});
            for cli in provider::probe() {
                let mut status = routes.provider(&cli.provider);
                status["available"] = json!(cli.available);
                status["version"] = json!(cli.version);
                info[&cli.provider] = status;
            }
            Ok(info)
        }
        Method::Events => {
            let page: EventPage = from_value(params)?;
            state
                .db
                .events(page.id, page.after, page.through.unwrap_or(i64::MAX))
        }
        Method::WorkerDialogue => state.db.worker_dialogue(from_value(params)?),
        Method::Snapshot => {
            let id = id()?;
            let mut view = state.db.snapshot(id)?;
            if let Some(ui) = state.active.get(&id).and_then(|c| c.interactive.as_ref()) {
                ui.snapshot(&mut view);
            }
            Ok(view)
        }
        Method::DecideCandidate => state.db.decide(id()?, &params),
        Method::McpInventory => {
            let home = state.home.clone();
            drop(state);
            crate::gateway::inventory(&home, params)
        }
        Method::McpConfigure => {
            let _single = shared
                .delivery
                .try_lock()
                .map_err(|_| anyhow::anyhow!("A local confirmation is pending"))?;
            let home = state.home.clone();
            drop(state);
            crate::gateway::configure(&home, params)
        }
        Method::GitDelivery => {
            let _single = shared
                .delivery
                .try_lock()
                .map_err(|_| anyhow::anyhow!("Another local Git confirmation is pending"))?;
            let home = state.home.clone();
            drop(state);
            crate::integration::shipping::deliver(&home, from_value(params)?)
        }
        Method::GitStatus => {
            ensure!(
                params.as_object().is_some_and(|o| o.len() == 1),
                "Expected only a run ID"
            );
            let inspection = state.db.git_inspection(id()?)?;
            drop(state);
            Ok(inspection.status())
        }
        Method::GithubTracking
        | Method::GithubStatus
        | Method::ShipDraft
        | Method::Ship
        | Method::ExportPatch
        | Method::Changes
        | Method::Diff
        | Method::Evidence
        | Method::Patch
        | Method::IntegrationStatus => state.db.inspect(id()?, wire, &params),
        Method::ApprovePlan
        | Method::RequestPlanChange
        | Method::DecideSteering
        | Method::WorkerAnswer
        | Method::AnswerQuestions
        | Method::Chat
        | Method::SendLeadMessage
        | Method::SendCorrection
        | Method::PauseTask
        | Method::ResumeTask
        | Method::StopTurn
        | Method::CancelTask
        | Method::RetryTask
        | Method::ReassignTask
        | Method::RecoveryOptions => {
            let id = id()?;
            if matches!(method, Method::DecideSteering) {
                crate::steering::fields(
                    &params,
                    &["id", "key", "request_id", "version", "decision"],
                )?;
                if let Some(r) = state.db.steering_replay(id, &params, "steer_decided")? {
                    return Ok(r);
                }
            }
            if matches!(method, Method::Chat)
                && let Some(receipt) = state.db.chat_replay(id, &params)?
            {
                return Ok(receipt);
            }
            if matches!(method, Method::WorkerAnswer)
                && let Some(receipt) = state.db.worker_replay(id, &params)?
            {
                return Ok(receipt);
            }
            if matches!(method, Method::AnswerQuestions)
                && let Some(receipt) = state.db.question_replay(id, &params)?
            {
                return Ok(receipt);
            }
            let c = state.active.get(&id).context("Inactive run")?;
            ensure!(
                !c.paused && !c.cancelled.load(Ordering::SeqCst),
                "Run paused or cancelling"
            );
            let ui = c.interactive.clone().context("Not an interactive run")?;
            let run = state.db.run(id)?;
            let phase = run["phase"].as_str().context("Missing phase")?;
            ui.command(wire, &params, |kind, message| {
                state
                    .db
                    .update(id, phase, "Human", kind, &message.to_string())
            })
        }
        Method::Graph => state.db.graph(id()?),
        Method::Run => state.db.run(id()?),
        Method::Handoff => Ok(json!(state.db.handoff(id()?)?)),
        Method::Teams => Ok(json!(state.db.teams()?)),
        Method::Team => {
            Ok(json!(state.db.team(
                params["name"].as_str().context("Expected a team name")?
            )?))
        }
        Method::SaveTeam => {
            let preset: Preset = from_value(params)?;
            crate::validate_team(&preset.team)?;
            crate::catalog_cache::check_team(&preset.team)?;
            state.db.save(&preset.name, &preset.team)?;
            Ok(json!({"saved":preset.name}))
        }
        Method::Pause | Method::Resume => {
            let id = id()?;
            let pause = matches!(method, Method::Pause);
            let control = state.active.get(&id).context("Run is not active")?;
            ensure!(
                !control.cancelled.load(Ordering::SeqCst),
                "Cancellation in progress"
            );
            if control.paused != pause {
                state.db.pause(id, pause)?;
                let control = state.active.get_mut(&id).unwrap();
                control.paused = pause;
                control.quota.pause(pause);
                if !pause {
                    control.wake.notify_all();
                }
            }
            Ok(json!({"id":id,"status":if pause{"paused"}else{"running"}}))
        }
        Method::Cancel => {
            let id = id()?;
            let cancel = state
                .active
                .get(&id)
                .context("Run is not active")?
                .cancelled
                .clone();
            if !cancel.load(Ordering::SeqCst) {
                state.db.cancel(id)?;
                cancel.store(true, Ordering::SeqCst);
                state.active[&id].wake.notify_all();
                if let Some(ui) = &state.active[&id].interactive {
                    ui.abort();
                }
            }
            Ok(json!({"id":id,"status":"cancelling"}))
        }
        Method::RecoveryStatus => {
            let query: RunQuery = from_value(params)?;
            let mut recovery = state.db.recovery(query.id)?;
            drop(state);
            recovery.preflight();
            Ok(json!(recovery.status))
        }
        Method::ProjectRead => unreachable!("setting preflight runs outside the state lock"),
        Method::DiscoveryOpen => state.db.discovery_open(from_value(params)?),
        Method::ProviderRegistry => state.db.provider_registry(from_value(params)?),
        Method::ThreadTimeline => state.db.thread_timeline(from_value(params)?),
        Method::DiscoveryRead => state.db.discovery_read(from_value(params)?),
        Method::DiscoveryList => state.db.discovery_list(from_value(params)?),
        Method::DiscoveryCancel => {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Cancel {
                thread: i64,
                version: i64,
            }
            let p: Cancel = from_value(params)?;
            let (version, flag) = state
                .discovery
                .get(&p.thread)
                .context("No pending Lead turn")?;
            ensure!(*version == p.version, "Stale discovery version");
            flag.store(true, Ordering::Release);
            if let Some(preview) = shared
                .previews
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&(p.thread, p.version))
            {
                preview.lock().unwrap_or_else(|e| e.into_inner()).cancel();
            }
            Ok(json!({"thread":p.thread,"version":version,"cancelling":true}))
        }
        Method::Start
        | Method::Recover
        | Method::DiscoverySend
        | Method::ThreadNote
        | Method::ThreadRename
        | Method::ThreadArchive
        | Method::ThreadFork
        | Method::DesignEdit
        | Method::DesignPropose
        | Method::DesignDecide
        | Method::TeamRoute
        | Method::TeamPropose
        | Method::DesignStartPlan => {
            let mut pins = None;
            let launch = loop {
                let started = if matches!(method, Method::Recover) {
                    let query: Recover = from_value(params.clone())?;
                    let mut recovery = state.db.recovery(query.id)?;
                    let home = state.home.clone();
                    drop(state);
                    recovery.preflight();
                    if let Some(point) = query.wave {
                        recovery.rewind(&home, point)?;
                    }
                    state = shared
                        .state
                        .lock()
                        .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
                    ensure!(
                        !shared.stopping.load(Ordering::Acquire),
                        "Service is shutting down"
                    );
                    let capacity = shared.running.load(Ordering::Acquire) < 4
                        && !shared.restart_required.load(Ordering::Acquire);
                    state.db.recover(recovery, query.key, capacity)?
                } else {
                    let capacity = shared.running.load(Ordering::Acquire) < 4
                        && !shared.restart_required.load(Ordering::Acquire);
                    if matches!(method, Method::Start) {
                        state.db.start_request(
                            from_value(params.clone())?,
                            capacity,
                            pins.as_ref(),
                        )?
                    } else {
                        match state.db.discovery_action(
                            wire,
                            params.clone(),
                            capacity,
                            pins.as_ref(),
                        )? {
                            ResultStep::Start(started) => started,
                            ResultStep::Receipt(receipt) => return Ok(receipt),
                            ResultStep::Pending(turn) => {
                                return launch_discovery(shared, state, turn);
                            }
                        }
                    }
                };
                match started {
                    Started::Probe(team) => {
                        drop(state);
                        pins = Some(crate::worker::providers::Pins::probe(&team)?);
                        state = shared
                            .state
                            .lock()
                            .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
                        ensure!(
                            !shared.stopping.load(Ordering::Acquire),
                            "Service is shutting down"
                        );
                    }
                    Started::Existing(id) => return Ok(json!({"id":id,"replayed":true})),
                    Started::New(launch) => break *launch,
                }
            };
            let id = launch.id;
            let flag = Arc::new(AtomicBool::new(false));
            let interactive = launch.job.interactive.then(|| {
                let mut ui = crate::interaction::Interaction::new(launch.job.manual_recovery);
                ui.run_id = id;
                ui.checkpoint_home = Some(state.home.clone());
                ui.questions = launch.job.interactive_questions;
                ui.worker_questions = launch.job.worker_questions;
                ui.execution_policy = launch.job.execution_policy.clone();
                ui.routes.budget.limits = ui.execution_policy.as_ref().and_then(|p| p.run_budget);
                ui.structural_replans = launch.job.structural_replans;
                if launch.job.local_tools {
                    ui.tools = Some((id, state.home.clone()));
                }
                Arc::new(ui)
            });
            let quota = interactive
                .as_ref()
                .map_or_else(Arc::default, |ui| ui.routes.quota.clone());
            state.active.insert(
                id,
                Control {
                    interactive,
                    quota,
                    cancelled: flag.clone(),
                    ..Control::default()
                },
            );
            shared.running.fetch_add(1, Ordering::Release);
            let service = shared.clone();
            match thread::Builder::new()
                .name(format!("run-{id}"))
                .spawn(move || execute(service, launch, flag))
            {
                Ok(worker) => shared.track(worker),
                Err(err) => {
                    drop(state);
                    settle(shared, id, Err(err.into()));
                    bail!("Could not launch run {id}");
                }
            }
            Ok(json!({"id":id,"replayed":false}))
        }
        Method::Probe
        | Method::Extensions
        | Method::DiscoveryPreview
        | Method::Health
        | Method::CliStatus
        | Method::Models => {
            unreachable!("discovery runs outside the service lock")
        }
    }
}

// Dispatch workers never own sockets or serialize replies. Encoding and the
// nonblocking reactor own those stages, so a reader cannot hold a worker slot.
type Work = Box<dyn FnOnce() + Send>;
struct Pool {
    send: Option<std::sync::mpsc::Sender<Work>>,
    load: Arc<AtomicUsize>,
    limit: usize,
    threads: Vec<thread::JoinHandle<()>>,
}
struct Permit(Arc<AtomicUsize>);
impl Permit {
    fn take(count: &Arc<AtomicUsize>, limit: usize) -> Option<Self> {
        count
            .try_update(Ordering::AcqRel, Ordering::Acquire, |n| {
                (n < limit).then_some(n + 1)
            })
            .ok()?;
        Some(Self(count.clone()))
    }
}
impl Drop for Permit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Release);
    }
}
impl Pool {
    fn new(workers: usize, limit: usize) -> Self {
        let (send, recv) = std::sync::mpsc::channel::<Work>();
        let recv = Arc::new(Mutex::new(recv));
        let threads = (0..workers)
            .map(|_| {
                let recv = recv.clone();
                thread::spawn(move || {
                    loop {
                        let Ok(work) = recv.lock().unwrap().recv() else {
                            break;
                        };
                        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(work));
                    }
                })
            })
            .collect();
        Self {
            send: Some(send),
            load: Arc::default(),
            limit,
            threads,
        }
    }
    fn try_submit(&self, work: Work) -> std::result::Result<(), Work> {
        let Some(permit) = Permit::take(&self.load, self.limit) else {
            return Err(work);
        };
        self.send
            .as_ref()
            .unwrap()
            .send(Box::new(move || {
                let _permit = permit;
                work();
            }))
            .expect("pool receiver lives until its senders close");
        Ok(())
    }
    fn close(&mut self) {
        self.send.take();
    }
}
impl Drop for Pool {
    fn drop(&mut self) {
        self.close();
        for worker in self.threads.drain(..) {
            let _ = worker.join();
        }
    }
}
struct Lanes {
    control: Pool,
    ordinary: Pool,
    slow: Pool,
}
impl Lanes {
    fn new() -> Self {
        Self {
            control: Pool::new(2, 32),
            ordinary: Pool::new(2, 32),
            slow: Pool::new(6, 6),
        }
    }
    fn pool(&self, lane: Lane) -> &Pool {
        match lane {
            Lane::Control => &self.control,
            Lane::Ordinary => &self.ordinary,
            Lane::Slow => &self.slow,
        }
    }
    fn close(&mut self) {
        self.control.close();
        self.ordinary.close();
        self.slow.close();
    }
}

fn envelope(packet: Value) -> Result<Envelope> {
    let req: Envelope = from_value(packet)?;
    ensure!(
        req.jsonrpc == "2.0"
            && (req.id.is_i64() || req.id.as_str().is_some_and(|s| s.len() <= 128)),
        "Invalid request"
    );
    Ok(req)
}

fn response(id: Value, code: i32, result: Result<Value>, restart: bool) -> Value {
    let mut response = json!({"jsonrpc":"2.0","id":id});
    match result {
        Ok(value) => response["result"] = value,
        Err(e) => {
            response["error"] =
                json!({"code":code,"message":e.to_string().chars().take(512).collect::<String>()});
            if e.is::<crate::store::NoCapacity>() {
                response["error"]["data"] =
                    json!({"reason":if restart {"restart_required"} else {"service_busy"}});
            }
        }
    }
    response
}
fn encode(response: Value) -> Result<Vec<u8>> {
    let mut bytes = serde_json::to_vec(&response)?;
    bytes.push(b'\n');
    ensure!(bytes.len() <= MAX_RESPONSE, "Response too large");
    Ok(bytes)
}

const IO_DEADLINE: Duration = Duration::from_secs(4);
const MAX_CONNECTIONS: usize = 128;
const MAX_INCOMPLETE: usize = 64;
enum Frame {
    Reading(Vec<u8>),
    Pending,
    Writing { bytes: Vec<u8>, offset: usize },
}
struct Connection {
    key: u64,
    socket: UnixStream,
    frame: Frame,
    deadline: Instant,
    // Bound queued Values/encoded replies independently per lane. Slow output
    // cannot consume another lane's allowance. This is not a dispatch permit.
    output: Option<Permit>,
}
impl Connection {
    fn write(&mut self, bytes: Vec<u8>) {
        self.frame = Frame::Writing { bytes, offset: 0 };
        self.deadline = Instant::now() + IO_DEADLINE;
    }
    fn error(&mut self, code: i32, error: anyhow::Error) {
        self.write(encode(response(Value::Null, code, Err(error), false)).unwrap());
    }
}

// Do not block the reactor or repeatedly poll a listener whose accept cannot
// progress. Existing clients and completion wakes remain serviced during retry.
#[derive(Default)]
struct AcceptBackoff(Option<Instant>);
impl AcceptBackoff {
    fn failed(&mut self, error: &std::io::Error, now: Instant) -> bool {
        if matches!(
            error.raw_os_error(),
            Some(libc::ECONNABORTED | libc::EMFILE | libc::ENFILE)
        ) {
            self.0 = Some(now + Duration::from_millis(50));
            true
        } else {
            false
        }
    }
    fn remaining(&self, now: Instant) -> Option<Duration> {
        self.0
            .and_then(|until| until.checked_duration_since(now))
            .filter(|delay| !delay.is_zero())
    }
    fn ready(&self, now: Instant) -> bool {
        self.remaining(now).is_none()
    }
}

// One poll reactor owns every client descriptor. Pending/executing requests
// cannot be evicted. Only incomplete readers are eligible, in accept order.
fn connections(listener: &UnixListener, shared: &Shared) -> Result<()> {
    let mut lanes = Lanes::new();
    let encoder = Pool::new(2, MAX_CONNECTIONS);
    let (completed, results) = std::sync::mpsc::channel();
    let (mut wake_read, wake_write) = UnixStream::pair()?;
    wake_read.set_nonblocking(true)?;
    wake_write.set_nonblocking(true)?;
    let wake_write = Arc::new(wake_write);
    let outputs: [Arc<AtomicUsize>; 3] = std::array::from_fn(|_| Arc::default());
    let mut clients: Vec<Connection> = Vec::new();
    let mut next_key = 0;
    let mut closing = false;
    let mut accept_backoff = AcceptBackoff::default();
    let outcome = (|| -> Result<()> {
        loop {
            if shared.stopping.load(Ordering::Acquire) && !closing {
                closing = true;
                lanes.close();
                // Closing silent clients on shutdown must not wait for their
                // read deadlines. Complete accepted requests still drain.
                clients.retain(|c| !matches!(c.frame, Frame::Reading(_)));
            }
            while let Ok((key, bytes)) = results.try_recv() {
                if let Some(index) = clients.iter().position(|c| c.key == key) {
                    if let Some(bytes) = bytes {
                        clients[index].write(bytes);
                    } else {
                        clients.remove(index);
                    }
                }
            }
            if closing && clients.is_empty() {
                break;
            }
            let now = Instant::now();
            let has_capacity = clients.len() < MAX_CONNECTIONS
                || clients.iter().any(|c| matches!(c.frame, Frame::Reading(_)));
            let can_accept = !closing && has_capacity && accept_backoff.ready(now);
            let mut polls = vec![
                libc::pollfd {
                    fd: if can_accept { listener.as_raw_fd() } else { -1 },
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: wake_read.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            let mut wait = if !closing && has_capacity {
                accept_backoff.remaining(now)
            } else {
                None
            };
            for client in &clients {
                let events = match client.frame {
                    Frame::Reading(_) => libc::POLLIN,
                    Frame::Writing { .. } => libc::POLLOUT,
                    Frame::Pending => 0,
                };
                // Do not poll disconnected pending sockets: HUP is level
                // triggered and would spin. Their execution still completes.
                polls.push(libc::pollfd {
                    fd: if events == 0 {
                        -1
                    } else {
                        client.socket.as_raw_fd()
                    },
                    events,
                    revents: 0,
                });
                if events != 0 {
                    let remaining = client.deadline.saturating_duration_since(now);
                    wait = Some(wait.map_or(remaining, |v: Duration| v.min(remaining)));
                }
            }
            let timeout = wait.map_or(-1, |d| {
                d.as_millis().saturating_add(1).min(i32::MAX as u128) as i32
            });
            // SAFETY: every pollfd is initialized and remains live for poll.
            let rc = unsafe { libc::poll(polls.as_mut_ptr(), polls.len() as _, timeout) };
            if rc < 0 {
                let e = std::io::Error::last_os_error();
                if e.kind() == ErrorKind::Interrupted {
                    continue;
                }
                return Err(e.into());
            }
            if polls[1].revents != 0 {
                let mut bytes = [0; 256];
                while wake_read.read(&mut bytes).is_ok_and(|n| n > 0) {}
            }
            // Work from the end to keep the poll indices stable on removal.
            for index in (0..clients.len()).rev() {
                let client = &mut clients[index];
                let ready = polls[index + 2].revents != 0;
                match &mut client.frame {
                    Frame::Reading(bytes) => {
                        if Instant::now() >= client.deadline {
                            client.error(
                                -32700,
                                std::io::Error::from_raw_os_error(libc::EAGAIN).into(),
                            );
                            continue;
                        }
                        if !ready {
                            continue;
                        }
                        let mut chunk = [0; 8192];
                        let room = (MAX_REQUEST + 1 - bytes.len()).min(chunk.len());
                        match client.socket.read(&mut chunk[..room]) {
                            Ok(0) => client.error(
                                -32700,
                                anyhow::anyhow!("Oversized or incomplete IPC message"),
                            ),
                            Ok(n) => {
                                bytes.extend_from_slice(&chunk[..n]);
                                if let Some(end) = bytes.iter().position(|b| *b == b'\n') {
                                    if end >= MAX_REQUEST {
                                        client.error(
                                            -32700,
                                            anyhow::anyhow!("Oversized or incomplete IPC message"),
                                        );
                                        continue;
                                    }
                                    let packet = crate::strict_json::parse(&bytes[..=end]);
                                    let request = match packet {
                                        Err(e) => {
                                            client.error(-32700, e);
                                            continue;
                                        }
                                        Ok(packet) => match envelope(packet) {
                                            Ok(req) => req,
                                            Err(e) => {
                                                client.error(-32600, e);
                                                continue;
                                            }
                                        },
                                    };
                                    // Unknown methods still pass through dispatch so
                                    // validation/error precedence stays unchanged.
                                    let lane = Method::parse(&request.method)
                                        .map_or(Lane::Ordinary, |method| method.lane());
                                    let (slot, limit) = match lane {
                                        Lane::Control => (0, 32),
                                        Lane::Ordinary => (1, 32),
                                        Lane::Slow => (2, 12),
                                    };
                                    let permit = Permit::take(&outputs[slot], limit);
                                    let id = request.id.clone();
                                    let busy = || {
                                        encode(response(
                                            id.clone(),
                                            -32000,
                                            Err(crate::store::NoCapacity.into()),
                                            false,
                                        ))
                                    };
                                    let Some(permit) = permit else {
                                        client.write(busy()?);
                                        continue;
                                    };
                                    let key = client.key;
                                    let shared = shared.clone();
                                    let completed = completed.clone();
                                    let wake = wake_write.clone();
                                    let encode_send = encoder.send.as_ref().unwrap().clone();
                                    let work: Work = Box::new(move || {
                                        let result = std::panic::catch_unwind(
                                            std::panic::AssertUnwindSafe(|| {
                                                dispatch(&shared, &request.method, request.params)
                                            }),
                                        )
                                        .unwrap_or_else(|_| {
                                            Err(anyhow::anyhow!("Service requires restart"))
                                        });
                                        let response = response(
                                            request.id,
                                            -32000,
                                            result,
                                            shared.restart_required.load(Ordering::Acquire),
                                        );
                                        // Encoding owns no dispatch slot or state guard.
                                        let _ = encode_send.send(Box::new(move || {
                                            let bytes = encode(response).ok();
                                            let _ = completed.send((key, bytes));
                                            let _ = (&*wake).write(&[1]);
                                        }));
                                    });
                                    if lanes.pool(lane).try_submit(work).is_err() {
                                        client.write(busy()?);
                                    } else {
                                        client.output = Some(permit);
                                        client.frame = Frame::Pending;
                                    }
                                } else if bytes.len() > MAX_REQUEST {
                                    client.error(
                                        -32700,
                                        anyhow::anyhow!("Oversized or incomplete IPC message"),
                                    );
                                }
                            }
                            Err(e)
                                if e.kind() == ErrorKind::WouldBlock
                                    || e.kind() == ErrorKind::Interrupted => {}
                            Err(e) => client.error(-32700, e.into()),
                        }
                    }
                    Frame::Writing { bytes, offset } => {
                        if Instant::now() >= client.deadline {
                            clients.remove(index);
                            continue;
                        }
                        if !ready {
                            continue;
                        }
                        // Bound each writable client's turn, including large replies.
                        let end = (*offset + 64 * 1024).min(bytes.len());
                        match client.socket.write(&bytes[*offset..end]) {
                            Ok(0) => {
                                clients.remove(index);
                            }
                            Ok(n) => {
                                *offset += n;
                                if *offset == bytes.len() {
                                    clients.remove(index);
                                }
                            }
                            Err(e)
                                if e.kind() == ErrorKind::WouldBlock
                                    || e.kind() == ErrorKind::Interrupted => {}
                            Err(_) => {
                                clients.remove(index);
                            }
                        }
                    }
                    Frame::Pending => {}
                }
            }
            if polls[0].revents & libc::POLLIN != 0 && !closing {
                // Bound accept work per poll turn so a connection flood cannot
                // postpone existing reads, writes, deadlines or completions.
                for _ in 0..32 {
                    let incomplete = clients
                        .iter()
                        .filter(|c| matches!(c.frame, Frame::Reading(_)))
                        .count();
                    let oldest = clients
                        .iter()
                        .position(|c| matches!(c.frame, Frame::Reading(_)));
                    if clients.len() >= MAX_CONNECTIONS && oldest.is_none() {
                        break;
                    }
                    let socket = match listener.accept() {
                        Ok((socket, _)) => socket,
                        Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                        Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                        Err(e) if accept_backoff.failed(&e, Instant::now()) => break,
                        Err(e) => return Err(e.into()),
                    };
                    if incomplete >= MAX_INCOMPLETE || clients.len() >= MAX_CONNECTIONS {
                        clients.remove(oldest.expect("only incomplete connections may be evicted"));
                    }
                    socket.set_nonblocking(true)?;
                    next_key += 1;
                    clients.push(Connection {
                        key: next_key,
                        socket,
                        frame: Frame::Reading(Vec::new()),
                        deadline: Instant::now() + IO_DEADLINE,
                        output: None,
                    });
                }
            }
        }
        Ok(())
    })();
    // Keep encoding alive until every dispatch worker has returned. Pending
    // requests have either executed or receive the existing shutdown error;
    // no post-execution failure is converted to service_busy.
    drop(lanes);
    drop(encoder);
    outcome
}

fn acquire(home: &Path) -> Result<File> {
    match fs::DirBuilder::new().mode(0o700).create(home) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    private_dir(home)?;
    // A provider can still be between fork and exec when Core dies. CLOEXEC
    // alone lets that child keep the writer lock until its first exec.
    // Darwin sys/fcntl.h defines O_CLOFORK, absent from libc 0.2.191.
    #[cfg(target_os = "macos")]
    const O_CLOFORK: libc::c_int = 0x0800_0000;
    #[cfg(not(target_os = "macos"))]
    const O_CLOFORK: libc::c_int = 0;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | O_CLOFORK)
        .open(home.join("core.lock"))?;
    lock.try_lock()
        .context("Another Core owns this data directory")?;
    Ok(lock)
}

pub fn serve(home: &Path) -> Result<()> {
    let _lock = acquire(home)?;
    crate::claim_scratch(home)?;
    let path = home.join("core.sock");
    if let Ok(meta) = path.symlink_metadata() {
        ensure!(
            meta.file_type().is_socket(),
            "Refusing to replace a non-socket file"
        );
        fs::remove_file(&path)?;
    }
    let db = Store::open(home)?;
    let listener = UnixListener::bind(&path)
        .context("Could not bind local socket. Choose a shorter OMNI_NATIVE_HOME")?;
    let shared = Arc::new(Service {
        previews: Arc::default(),
        delivery: Mutex::new(()),
        executions: Mutex::new(Vec::new()),
        running: AtomicUsize::new(0),
        stopping: AtomicBool::new(false),
        restart_required: AtomicBool::new(false),
        state: Mutex::new(State {
            home: home.canonicalize()?,
            db,
            active: HashMap::new(),
            discovery: HashMap::new(),
        }),
    });
    listener.set_nonblocking(true)?;
    let result = connections(&listener, &shared);
    // Intake errors also retire discovery previews. Acquire State before the
    // registry, never from a preview callback or while holding a preview lock.
    {
        let state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
        for (_, flag) in state.discovery.values() {
            flag.store(true, Ordering::Release);
        }
    }
    shared.clear_previews();
    if shared.stopping.load(Ordering::Acquire) {
        shared.join_executions();
    }
    drop(listener);
    fs::remove_file(path)?;
    result
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn restart_can_lock_while_a_forked_provider_has_not_execed() {
    use std::{io, os::fd::AsRawFd};

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("state");
    let owner = acquire(&home).unwrap();
    let (reader, writer) = io::pipe().unwrap();
    let (read_fd, write_fd) = (reader.as_raw_fd(), writer.as_raw_fd());

    // Hold a child between fork and exec until the parent has tried to restart.
    // SAFETY: the child uses only async-signal-safe calls and never unwinds.
    let pid = unsafe { libc::fork() };
    assert!(pid >= 0);
    if pid == 0 {
        let mut byte = 0u8;
        unsafe {
            libc::close(write_fd);
            let n = libc::read(read_fd, (&mut byte as *mut u8).cast(), 1);
            libc::_exit(if n == 0 { 0 } else { 1 });
        }
    }

    drop(owner);
    let restarted = acquire(&home);
    drop(writer);
    let mut status = 0;
    // SAFETY: wait only for our own child with a writable status word.
    assert_eq!(unsafe { libc::waitpid(pid, &mut status, 0) }, pid);
    assert_eq!(status, 0);
    let _owner = restarted.expect("a provider child must not retain the writer lock");
    assert!(acquire(&home).is_err());
}

#[cfg(test)]
mod control_lane_tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Instant;

    #[test]
    fn transient_accept_errors_back_off_without_ending_the_service() {
        let now = Instant::now();
        for errno in [libc::ECONNABORTED, libc::EMFILE, libc::ENFILE] {
            let mut backoff = AcceptBackoff::default();
            assert!(backoff.failed(&std::io::Error::from_raw_os_error(errno), now));
            assert!(!backoff.ready(now));
            let delay = backoff.remaining(now).unwrap();
            assert!(delay > Duration::ZERO && delay <= Duration::from_millis(100));
            // Listener readiness must remain disabled for the entire retry
            // interval, even if the failed accept left a queued connection.
            assert!(!backoff.ready(now + delay / 2));
            assert!(backoff.ready(now + delay));
            assert_eq!(backoff.remaining(now + delay), None);
            // Persistent exhaustion restarts the delay rather than spinning.
            assert!(backoff.failed(&std::io::Error::from_raw_os_error(errno), now + delay));
            assert!(!backoff.ready(now + delay));
        }
        let mut backoff = AcceptBackoff::default();
        assert!(!backoff.failed(&std::io::Error::from_raw_os_error(libc::EBADF), now));
        assert!(backoff.ready(now));
    }

    #[test]
    fn control_lanes_dialog_lock_and_slow_capacity_do_not_block_controls() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Store::open(dir.path()).unwrap();
        let job = from_value(
            json!({"key":"dialog-test", "goal":"test", "project":dir.path().canonicalize().unwrap(),
            "team":crate::default_team(), "rehearsal":true}),
        )
        .unwrap();
        let Started::New(launch) = db.start(job, true).unwrap() else {
            panic!("new run expected")
        };
        let id = launch.id;
        let shared = Arc::new(Service {
            previews: Arc::default(),
            state: Mutex::new(State {
                home: dir.path().to_path_buf(),
                db,
                active: HashMap::from([(id, Control::default())]),
                discovery: HashMap::new(),
            }),
            delivery: Mutex::new(()),
            executions: Mutex::new(Vec::new()),
            stopping: AtomicBool::new(false),
            running: AtomicUsize::new(1),
            restart_required: AtomicBool::new(false),
        });
        let health = dispatch(&shared, "v1.health", json!({})).unwrap();
        assert_eq!(health["autonomy_capabilities"]["version"], 1);
        assert_eq!(health["autonomy_capabilities"]["assign_findings"], true);
        let lanes = Lanes::new();
        let (started, ready) = mpsc::channel();
        // Scope always releases the waiters before Lanes joins, including on a
        // failed assertion. Timeouts provide a second bound on each worker.
        let mut releases = Vec::new();
        for index in 0..6 {
            let service = shared.clone();
            let started = started.clone();
            let (release, wait) = mpsc::channel::<()>();
            releases.push(release);
            assert!(
                lanes
                    .pool(Lane::Slow)
                    .try_submit(Box::new(move || {
                        let _dialog = (index == 0).then(|| service.delivery.lock().unwrap());
                        started.send(()).unwrap();
                        let _ = wait.recv_timeout(Duration::from_secs(3));
                    }))
                    .is_ok()
            );
        }
        for _ in 0..6 {
            ready.recv_timeout(Duration::from_secs(1)).unwrap();
        }
        assert!(
            lanes
                .pool(Lane::Slow)
                .try_submit(Box::new(|| panic!("overflow executed")))
                .is_err()
        );
        let (done, replies) = mpsc::channel();
        let before = Instant::now();
        for method in [
            "v1.health",
            "v1.snapshot",
            "v1.events",
            "v1.pause",
            "v1.resume",
            "v1.cancel",
            "v1.stop",
        ] {
            let service = shared.clone();
            let done = done.clone();
            let params = if matches!(method, "v1.health" | "v1.stop") {
                json!({})
            } else {
                json!({"id":id})
            };
            let lane = Method::parse(method).unwrap().lane();
            assert!(
                lanes
                    .pool(lane)
                    .try_submit(Box::new(move || {
                        done.send((method, dispatch(&service, method, params)))
                            .unwrap();
                    }))
                    .is_ok()
            );
        }
        for _ in 0..7 {
            let remaining = Duration::from_millis(500)
                .checked_sub(before.elapsed())
                .unwrap();
            let (method, result) = replies.recv_timeout(remaining).unwrap();
            if method == "v1.stop" {
                assert_eq!(
                    result.unwrap_err().to_string(),
                    "Finish the local Git confirmation first"
                );
            } else if method == "v1.pause" || method == "v1.resume" {
                // Cancel may win the race; the existing state error is valid.
                if let Err(e) = result {
                    assert_eq!(e.to_string(), "Cancellation in progress");
                }
            } else {
                result.unwrap();
            }
        }
        assert!(before.elapsed() < Duration::from_millis(500));
        drop(releases);
    }
}

#[cfg(test)]
mod project_read_tests;

#[cfg(test)]
#[path = "service/k3_tests.rs"]
mod k3_tests;
