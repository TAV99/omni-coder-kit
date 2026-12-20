//! Private Unix IPC. Database locks are never held across model or socket calls.
use crate::{
    Agent,
    client::{MAX_REQUEST, MAX_RESPONSE, private_dir, read_frame},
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
    io::{ErrorKind, Write},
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
    time::Duration,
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
    ReplyPreview => "v1.reply_preview", Steer => "v1.steer", DecideSteering => "v1.decide_steering",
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
    ThreadRename => "v1.thread_rename", ThreadArchive => "v1.thread_archive", ThreadFork => "v1.thread_fork",
    ProviderRegistry => "v1.provider_registry", TeamRoute => "v1.team_route",
    ThreadTimeline => "v1.thread_timeline",
    DiscoveryOpen => "v1.discovery_open", DiscoveryRead => "v1.discovery_read",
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
struct Service {
    state: Mutex<State>,
    delivery: Mutex<()>,
    stopping: AtomicBool,
    // Includes reserved slots for runs retrying a terminal transaction.
    running: AtomicUsize,
    restart_required: AtomicBool,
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
    let service = shared.clone();
    let task = turn.clone();
    let cancel = flag.clone();
    if let Err(e) = thread::Builder::new()
        .name(format!("discovery-{}", turn.thread))
        .spawn(move || {
            let result =
                std::panic::catch_unwind(|| provider::invoke(&task.lead, &task.prompt, &cancel))
                    .unwrap_or_else(|_| Err(anyhow::anyhow!("Discovery provider failed")));
            finish_discovery(&service, &task, result, &cancel);
        })
    {
        drop(state);
        finish_discovery(shared, &turn, Err(e.into()), &flag);
        bail!("Could not launch discovery turn");
    }
    Ok(json!({"thread":turn.thread,"version":turn.version,"replayed":false}))
}

fn finish_discovery(shared: &Service, turn: &Turn, reply: Result<String>, flag: &AtomicBool) {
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
            "worker_capabilities":crate::graph::Policy::worker_capabilities(),
            "run_budget_capabilities":crate::run_budget::Limits::capabilities(),
            "pid":std::process::id(), "running":shared.running.load(Ordering::Acquire),
            "version":env!("CARGO_PKG_VERSION")});
        if shared.restart_required.load(Ordering::Acquire) {
            health["restart_required"] = json!(true);
        }
        return Ok(health);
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
            Ok(json!({"thread":p.thread,"version":version,"cancelling":true}))
        }
        Method::Start
        | Method::Recover
        | Method::DiscoverySend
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
            if let Err(err) = thread::Builder::new()
                .name(format!("run-{id}"))
                .spawn(move || execute(service, launch, flag))
            {
                drop(state);
                settle(shared, id, Err(err.into()));
                bail!("Could not launch run {id}");
            }
            Ok(json!({"id":id,"replayed":false}))
        }
        Method::Probe
        | Method::Extensions
        | Method::Health
        | Method::CliStatus
        | Method::Models => {
            unreachable!("discovery runs outside the service lock")
        }
    }
}

fn respond(mut stream: UnixStream, shared: &Shared) -> Result<()> {
    let timeout = Some(Duration::from_secs(4));
    stream.set_write_timeout(timeout)?;
    stream.set_read_timeout(timeout)?;
    let mut id = Value::Null;
    let mut code = -32700;
    let result = (|| -> Result<Value> {
        let packet: Value = crate::strict_json::parse(&read_frame(&mut stream, MAX_REQUEST)?)?;
        code = -32600;
        let req: Envelope = from_value(packet)?;
        ensure!(
            req.jsonrpc == "2.0"
                && (req.id.is_i64() || req.id.as_str().is_some_and(|s| s.len() <= 128)),
            "Invalid request"
        );
        id = req.id;
        code = -32000;
        dispatch(shared, &req.method, req.params)
    })();
    let mut response = json!({"jsonrpc":"2.0","id":id});
    match result {
        Ok(value) => response["result"] = value,
        Err(e) => {
            response["error"] =
                json!({"code":code,"message":e.to_string().chars().take(512).collect::<String>()});
            if e.is::<crate::store::NoCapacity>() {
                let reason = if shared.restart_required.load(Ordering::Acquire) {
                    "restart_required"
                } else {
                    "service_busy"
                };
                response["error"]["data"] = json!({"reason":reason});
            }
        }
    }
    let mut data = serde_json::to_vec(&response)?;
    data.push(b'\n');
    ensure!(data.len() <= MAX_RESPONSE, "Response too large");
    stream.write_all(&data)?;
    Ok(())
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
        delivery: Mutex::new(()),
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
    // A bounded queue prevents clients that stall mid-frame from creating unbounded threads.
    let (send, recv) = std::sync::mpsc::sync_channel::<UnixStream>(12);
    let recv = Arc::new(Mutex::new(recv));
    let mut threads = Vec::new();
    for _ in 0..6 {
        let recv = recv.clone();
        let shared = shared.clone();
        let path = path.clone();
        threads.push(thread::spawn(move || {
            loop {
                let next = recv.lock().unwrap().recv();
                let Ok(stream) = next else { break };
                let _ = respond(stream, &shared);
                if shared.stopping.load(Ordering::Acquire) {
                    // Wake the blocking accept loop without polling while idle.
                    let _ = UnixStream::connect(&path);
                    break;
                }
            }
        }));
    }
    for connection in listener.incoming() {
        match connection {
            Ok(stream) => {
                if shared.stopping.load(Ordering::Acquire) {
                    break;
                }
                let _ = send.try_send(stream);
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e.into()),
        }
    }
    drop(listener);
    drop(send);
    for worker in threads {
        let _ = worker.join();
    }
    fs::remove_file(path)?;
    Ok(())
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
