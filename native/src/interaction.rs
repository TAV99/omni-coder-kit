//! A single in-flight decision per run. The service persists each command before
//! waking the engine. Never call emit or a provider while holding this mutex.
pub(crate) mod dialogue;
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet, VecDeque},
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

#[derive(Default)]
pub struct Interaction {
    pub run_id: i64,
    #[cfg(test)]
    after_profile_save: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    pub checkpoint_home: Option<std::path::PathBuf>,
    pub routes: crate::routes::Routes,
    state: Mutex<State>,
    wake: Condvar,
    pub manual_recovery: bool,
    pub questions: bool,
    pub worker_questions: bool,
    pub execution_policy: Option<crate::graph::Policy>,
    mediation: Mutex<()>,
    pub structural_replans: bool,
    pub tools: Option<(i64, std::path::PathBuf)>,
    pub(crate) gateway: std::sync::OnceLock<crate::gateway::Run>,
    pub tool_catalog: std::sync::OnceLock<Vec<Value>>,
    pub steering: Mutex<crate::steering::Steering>,
    pub previews: Mutex<BTreeMap<u32, crate::stream::Preview>>,
}
#[derive(Default)]
struct State {
    gate: Value,
    correction_tasks: HashSet<String>,
    decision: Option<Value>,
    messages: VecDeque<Value>,
    memory: crate::conversation::Memory,
    count: u32,
    closed: bool,
    turn_id: u64,
    exchanges: BTreeMap<String, u8>,
    turns: BTreeMap<String, Turn>,
}
impl State {
    fn can_chat(&self) -> bool {
        !self.closed && self.count < crate::conversation::MAX_MESSAGES && self.messages.len() < 32
    }
}

#[derive(Default)]
struct Turn {
    id: u64,
    stop: Arc<AtomicBool>,
    paused: bool,
    cancelled: bool,
    question: Option<Value>,
    answers: Option<Value>,
}

fn note(value: &Value, optional: bool) -> Result<()> {
    let text = value.as_str().context("Expected text")?;
    ensure!(
        text.len() <= 2048 && (optional || !text.trim().is_empty()),
        "Invalid text"
    );
    crate::context::check_text(text)
}

pub(crate) fn replan_choice(gate: &Value, decision: &str) -> Value {
    let accept = decision == "accept";
    let mut choice = json!({"request_id":gate["request_id"],"version":gate["version"],"decision":decision,
        "proposal_digest":gate["proposal_digest"],"base_digest":gate["base_digest"],
        "graph_version":if accept{&gate["proposed_graph_version"]}else{&gate["base_graph_version"]}});
    if accept {
        choice["replaced"] = gate["replaced"].clone();
        choice["added"] = gate["added"].clone();
    }
    choice
}

impl Interaction {
    pub fn new(manual_recovery: bool) -> Self {
        Self {
            manual_recovery,
            ..Default::default()
        }
    }

    pub fn snapshot(&self, snapshot: &mut Value) {
        let state = self.state.lock().unwrap();
        snapshot["gate"] = if state.gate["kind"] == "tool" {
            let mut summary = crate::tools::summary(&state.gate);
            summary["kind"] = json!("tool");
            summary
        } else if state.gate["kind"] == "replan" {
            json!({"kind":"replan","request_id":state.gate["request_id"],"version":state.gate["version"]})
        } else {
            state.gate.clone()
        };
        let steering = self.steering.lock().unwrap();
        snapshot["steering_busy"] = json!(steering.busy);
        if self.structural_replans {
            snapshot["can_propose_replan"] = json!(
                steering.replan_open
                    && !self.routes.quota.waiting()
                    && !steering.busy
                    && !state.gate.is_object()
                    && snapshot["run"]["status"] == "running"
            );
        }
        snapshot["steering_tasks"] = json!(
            steering
                .tasks
                .keys()
                .filter(|id| !steering.started.contains(*id))
                .collect::<Vec<_>>()
        );
        snapshot["chat_open"] = json!(!state.closed && state.count < 32);
        if self.worker_questions {
            snapshot["worker_questions"] = json!(
                state
                    .turns
                    .values()
                    .filter(|t| !t.stop.load(Ordering::SeqCst))
                    .filter_map(|t| t.question.as_ref())
                    .collect::<Vec<_>>()
            );
        }
        snapshot["turns"]=json!(state.turns.iter().map(|(id,t)|json!({"task_id":id,"turn_id":t.id,"paused":t.paused,"stopping":t.stop.load(Ordering::SeqCst)})).collect::<Vec<_>>());
    }
    pub(crate) fn correction_tasks(&self, tasks: &[crate::graph::Task]) {
        if self
            .execution_policy
            .as_ref()
            .is_some_and(|p| p.autonomy.is_some())
        {
            self.state.lock().unwrap().correction_tasks =
                tasks.iter().map(|t| t.id.clone()).collect();
        }
    }

    pub fn publish(&self, message: &str) {
        let mut state = self.state.lock().unwrap();
        let gate: Value = serde_json::from_str(message).expect("Core gate");
        if self
            .execution_policy
            .as_ref()
            .is_some_and(|p| p.autonomy.is_some())
            && state.decision.is_some()
        {
            return;
        }
        if self
            .execution_policy
            .as_ref()
            .and_then(|p| p.autonomy)
            .is_some_and(crate::graph::Autonomy::corrects)
            && matches!(gate["kind"].as_str(), Some("correction" | "replan"))
            && let Some(home) = &self.checkpoint_home
        {
            // Called with the service writer lock held. Same order as command:
            // service -> Interaction -> SQLite; never re-enter the engine emitter.
            let ready = state.decision.is_none()
                && state.messages.is_empty()
                && !state.closed
                && self.steering.lock().unwrap().pending.is_none()
                && !self.routes.quota.waiting();
            match crate::store::Store::publish_profile(
                home,
                self.run_id,
                &gate,
                &self.routes.budget,
                ready,
            ) {
                Ok(Some(choice)) => {
                    #[cfg(test)]
                    if let Some(hook) = self.after_profile_save.lock().unwrap().take() {
                        hook();
                    }
                    state.gate = Value::Null;
                    state.decision = Some(choice);
                    self.wake.notify_all();
                    return;
                }
                Err(error) => {
                    state.gate = Value::Null;
                    state.decision = Some(json!({"autonomy_error":error.to_string()}));
                    self.wake.notify_all();
                    return;
                }
                Ok(None) => {}
            }
        }
        state.memory.observe(&gate);
        state.gate = gate;
    }
    pub fn can_chat(&self) -> bool {
        self.state.lock().unwrap().can_chat()
    }
    pub fn prompt(
        &self,
        goal: &str,
        phase: &str,
        message: &Value,
    ) -> (String, crate::memory::History) {
        self.state
            .lock()
            .unwrap()
            .memory
            .prompt(goal, phase, message)
    }
    pub fn remember(&self, message: &Value, reply: &str) {
        self.state.lock().unwrap().memory.remember(message, reply);
    }
    pub fn gate_open(&self) -> bool {
        self.state.lock().unwrap().gate.is_object()
    }
    pub fn abort(&self) {
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        for turn in state.turns.values() {
            turn.stop.store(true, Ordering::SeqCst);
        }
        self.wake.notify_all();
    }

    pub fn command(
        &self,
        name: &str,
        p: &Value,
        save: impl FnOnce(&str, &Value) -> Result<()>,
    ) -> Result<Value> {
        let mut state = self.state.lock().unwrap();
        let gate = &state.gate;
        let fields = |keys: &[&str]| -> Result<()> {
            ensure!(
                p.as_object().is_some_and(
                    |o| o.len() == keys.len() + 1 && keys.iter().all(|k| o.contains_key(*k))
                ),
                "Unexpected or missing command fields"
            );
            Ok(())
        };
        let task = || p["task_id"].as_str().context("Expected task ID");
        let id = &p["id"];
        let ack = json!({"id":id,"accepted":true});
        match name {
            "v1.worker_answer" => {
                fields(&["task_id", "turn_id", "request_id", "key", "answers"])?;
                let turn = state
                    .turns
                    .get_mut(task()?)
                    .context("No active worker turn")?;
                ensure!(
                    !turn.paused && !turn.stop.load(Ordering::SeqCst) && p["turn_id"] == turn.id,
                    "Inactive worker turn"
                );
                let question = turn.question.as_ref().context("No open question")?;
                ensure!(
                    p["request_id"] == question["request_id"],
                    "Stale worker request"
                );
                let answers = crate::questions::validate(
                    &json!({"questions":question["questions"]}),
                    &p["answers"],
                )?;
                save(
                    "worker_answer",
                    &json!({"task_id":p["task_id"],"turn_id":turn.id,"request_id":p["request_id"],
                    "key_digest":crate::workspace::hash(p["key"].as_str().context("Expected key")?),
                    "input_digest":crate::workspace::hash(serde_json::to_vec(p)?),"answers":answers}),
                )?;
                turn.question = None;
                turn.answers = Some(answers);
                self.wake.notify_all();
                return Ok(Self::worker_receipt(p, false));
            }
            "v1.chat" | "v1.send_lead_message" => {
                let keyed = name == "v1.chat";
                let message_id = state.count + 1;
                let mut msg = json!({"message_id":message_id,"text":p["text"]});
                if keyed {
                    // The service validates the key and text before checking for replays.
                    fields(&["key", "text"])?;
                    let key = p["key"].as_str().context("Missing key")?;
                    msg["key_digest"] = json!(crate::workspace::hash(key));
                } else {
                    fields(&["text"])?;
                    ensure!(state.count < 32, "Lead inbox closed");
                    note(&p["text"], false)?;
                }
                ensure!(state.can_chat(), "Lead inbox closed or queue full");
                save("lead_message", &msg)?;
                state.count = message_id;
                state.messages.push_back(msg);
                self.wake.notify_all();
                return Ok(if keyed {
                    json!({"id":id,"message_id":message_id,"accepted":true,"replayed":false})
                } else {
                    ack
                });
            }
            "v1.pause_task" | "v1.resume_task" | "v1.stop_turn" | "v1.cancel_task" => {
                fields(&["task_id", "turn_id"])?;
                let t = state
                    .turns
                    .get_mut(task()?)
                    .context("No active worker turn")?;
                ensure!(
                    p["turn_id"] == t.id && !t.stop.load(Ordering::SeqCst),
                    "Turn already ended"
                );
                save(&name[3..], p)?;
                match name {
                    "v1.pause_task" => t.paused = true,
                    "v1.resume_task" => t.paused = false,
                    _ => {
                        t.cancelled = name == "v1.cancel_task";
                        t.stop.store(true, Ordering::SeqCst);
                    }
                }
                self.wake.notify_all();
                return Ok(ack);
            }
            "v1.recovery_options" => {
                fields(&["task_id"])?;
                ensure!(
                    gate["kind"] == "recovery" && gate["task_id"] == task()?,
                    "No recovery pending"
                );
                return Ok(gate.clone());
            }
            _ => {}
        }
        ensure!(
            gate.is_object() && gate["version"] == p["version"],
            "No matching decision or stale version"
        );
        if name == "v1.decide_tool" || name == "expire_tool" {
            fields(&["request_id", "version", "key", "decision"])?;
            ensure!(
                gate["kind"] == "tool"
                    && gate["request_id"] == p["request_id"]
                    && gate["id"] == p["id"],
                "No matching tool request"
            );
            ensure!(
                matches!(p["decision"].as_str(), Some("allow_once" | "deny")),
                "Invalid decision"
            );
            let mut choice = json!({"request_id":p["request_id"],"version":p["version"],"request_digest":gate["request_digest"],"decision":p["decision"]});
            if name == "expire_tool" {
                choice["decision"] = json!("expired");
            } else {
                choice["key_digest"] = json!(crate::workspace::hash(
                    p["key"].as_str().context("Missing key")?
                ));
            }
            save("tool_decided", &choice)?;
            state.gate = Value::Null;
            state.decision = Some(choice);
            self.wake.notify_all();
            return Ok(crate::tools::receipt(p, false));
        }
        if name == "v1.answer_questions" {
            fields(&["question_id", "version", "key", "answers"])?;
            ensure!(
                gate["kind"] == "clarification" && gate["question_id"] == p["question_id"],
                "No matching question"
            );
            let answers =
                crate::questions::validate(&json!({"questions":gate["questions"]}), &p["answers"])?;
            let msg = json!({"question_id":p["question_id"],"version":p["version"],"key_digest":crate::workspace::hash(p["key"].as_str().context("Missing key")?),"answers":answers});
            save("question_answered", &msg)?;
            state.gate = Value::Null;
            state.decision = Some(msg);
            self.wake.notify_all();
            return Ok(crate::questions::receipt(id, p, false));
        }
        if name == "v1.decide_replan" {
            fields(&["request_id", "version", "decision", "key"])?;
            ensure!(
                self.structural_replans
                    && gate["kind"] == "replan"
                    && gate["request_id"] == p["request_id"],
                "No matching replan"
            );
            let accept = match p["decision"].as_str() {
                Some("accept") => true,
                Some("reject") => false,
                _ => bail!("Invalid decision"),
            };
            ensure!(
                !accept || gate["requires_new_run"] == false,
                "New job required"
            );
            let mut choice = replan_choice(gate, p["decision"].as_str().unwrap());
            choice["key_digest"] = json!(crate::workspace::hash(
                p["key"].as_str().context("Missing key")?
            ));
            save(
                if accept {
                    "replan_applied"
                } else {
                    "replan_rejected"
                },
                &choice,
            )?;
            let receipt = json!({"id":id,"accepted":true,"request_id":choice["request_id"],"graph_version":choice["graph_version"],"replayed":false});
            state.gate = Value::Null;
            state.decision = Some(choice);
            self.wake.notify_all();
            return Ok(receipt);
        }
        if name == "v1.decide_steering" {
            fields(&["request_id", "version", "decision", "key"])?;
            ensure!(
                gate["kind"] == "steering" && gate["request_id"] == p["request_id"],
                "No matching steering proposal"
            );
            ensure!(
                matches!(p["decision"].as_str(), Some("accept" | "reject")),
                "Invalid steering decision"
            );
            let mut choice = p.clone();
            choice.as_object_mut().unwrap().remove("key");
            choice["key_digest"] = json!(crate::workspace::hash(
                p["key"].as_str().context("Missing key")?
            ));
            choice["proposal_digest"] = gate["proposal_digest"].clone();
            save("steer_decided", &choice)?;
            state.gate = Value::Null;
            state.decision = Some(choice);
            self.wake.notify_all();
            return Ok(
                json!({"id":id,"accepted":true,"request_id":p["request_id"],"replayed":false}),
            );
        }
        let event = match name {
            "v1.approve_plan" | "v1.request_plan_change" => {
                ensure!(gate["kind"] == "plan", "Plan is not pending");
                if name == "v1.approve_plan" {
                    fields(&["version"])?;
                    "plan_approved"
                } else {
                    fields(&["version", "note"])?;
                    note(&p["note"], false)?;
                    ensure!(gate["version"] != 8, "Plan revision limit");
                    "plan_change_requested"
                }
            }
            "v1.send_correction" => {
                fields(&["version", "task_id", "finding_ids", "note"])?;
                ensure!(gate["kind"] == "correction", "No correction pending");
                note(&p["note"], true)?;
                let task = task()?;
                let profiled = self
                    .execution_policy
                    .as_ref()
                    .is_some_and(|p| p.autonomy.is_some());
                ensure!(
                    !profiled || state.correction_tasks.contains(task),
                    "Unknown correction task"
                );
                let ids = p["finding_ids"]
                    .as_array()
                    .context("Expected finding IDs")?;
                let mut seen = HashSet::new();
                let findings = gate["findings"].as_array().context("Missing review")?;
                ensure!(
                    !ids.is_empty()
                        && ids.iter().all(|id| seen.insert(id)
                            && findings.iter().any(|f| f["id"] == *id
                                && (f["task_id"] == task
                                    || profiled
                                        && !f["task_id"].as_str().is_some_and(|id| state
                                            .correction_tasks
                                            .contains(id))))),
                    "Invalid findings"
                );
                "correction_requested"
            }
            "v1.retry_task" | "v1.reassign_task" => {
                fields(&["version", "task_id", "worker"])?;
                ensure!(
                    gate["kind"] == "recovery"
                        && gate["task_id"] == task()?
                        && gate["options"]
                            .as_array()
                            .is_some_and(|opts| opts.contains(&p["worker"])),
                    "Unauthorized recovery"
                );
                ensure!(
                    (name == "v1.retry_task") == (gate["executor"] == p["worker"]),
                    "Wrong recovery action"
                );
                "recovery_selected"
            }
            _ => bail!("Unsupported command"),
        };
        save(event, p)?;
        state.gate = Value::Null;
        state.decision = Some(p.clone());
        self.wake.notify_all();
        Ok(ack)
    }

    // An advisory call could exhaust a provider in the preview. Leave chat queued
    // for the next drain so the executor choices remain frozen until decision.
    pub fn wait_replan(&self, cancel: &AtomicBool) -> Result<Value> {
        let mut state = self.state.lock().unwrap();
        loop {
            crate::engine::active(cancel)?;
            if let Some(decision) = state.decision.take() {
                ensure!(
                    decision.get("autonomy_error").is_none(),
                    "Autonomy persistence failed: {}",
                    decision["autonomy_error"]
                );
                return Ok(decision);
            }
            state = self.wake.wait(state).unwrap();
        }
    }

    pub fn wait(&self, cancel: &AtomicBool, answer: &dyn Fn(Value)) -> Result<Value> {
        let mut state = self.state.lock().unwrap();
        loop {
            crate::engine::active(cancel)?;
            if let Some(msg) = state.messages.pop_front() {
                drop(state);
                answer(msg);
                state = self.state.lock().unwrap();
            } else if let Some(decision) = state.decision.take() {
                ensure!(
                    decision.get("autonomy_error").is_none(),
                    "Autonomy persistence failed: {}",
                    decision["autonomy_error"]
                );
                return Ok(decision);
            } else {
                state = self.wake.wait(state).unwrap();
            }
        }
    }
    pub fn drain(&self, close: bool, answer: &dyn Fn(Value)) {
        let mut state = self.state.lock().unwrap();
        state.closed |= close;
        let messages = std::mem::take(&mut state.messages);
        drop(state);
        for message in messages {
            answer(message);
        }
    }

    // Pause holds the result before publication. Stop kills only this CLI process.
    #[cfg(test)]
    pub fn worker<T>(
        &self,
        task: &str,
        cancel: &AtomicBool,
        run: impl FnOnce(&AtomicBool) -> Result<T>,
    ) -> Result<T> {
        self.worker_identified(task, cancel, |stop, _| run(stop))
    }
    // A paused multi-call turn must not spend its next call while suspended.
    pub(crate) fn before_worker_call(&self, task: &str, stop: &AtomicBool) -> Result<()> {
        let mut state = self.state.lock().unwrap();
        while state.turns[task].paused && !stop.load(Ordering::SeqCst) {
            state = self.wake.wait(state).unwrap();
        }
        crate::engine::active(stop)
    }

    pub fn worker_identified<T>(
        &self,
        task: &str,
        cancel: &AtomicBool,
        run: impl FnOnce(&AtomicBool, u64) -> Result<T>,
    ) -> Result<T> {
        let mut state = self.state.lock().unwrap();
        crate::engine::active(cancel)?;
        state.turn_id += 1;
        let turn = Turn {
            id: state.turn_id,
            ..Default::default()
        };
        let id = turn.id;
        let stop = turn.stop.clone();
        state.turns.insert(task.into(), turn);
        drop(state);
        let result = run(&stop, id);
        let mut state = self.state.lock().unwrap();
        while state.turns[task].paused && !stop.load(Ordering::SeqCst) {
            state = self.wake.wait(state).unwrap();
        }
        let turn = state.turns.remove(task).unwrap();
        ensure!(!turn.cancelled, "Task cancelled");
        ensure!(!stop.load(Ordering::SeqCst), "Turn stopped");
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, thread, time::Duration};

    #[test]
    fn worker_controls_are_targeted_and_stale_turns_cannot_stop_retries() {
        let ui = Interaction::default();
        let cancel = AtomicBool::new(false);
        let (started, ready) = mpsc::channel();
        let (release, hold) = mpsc::channel();
        let (result, output) = mpsc::channel();
        let command = |action: &str, id: u64| {
            ui.command(
                action,
                &json!({"id":7,"task_id":"a","turn_id":id}),
                |_, _| Ok(()),
            )
        };
        thread::scope(|s| {
            let ui = &ui;
            let cancel = &cancel;
            s.spawn(move || {
                let value = ui.worker("a", cancel, |_| {
                    started.send(()).unwrap();
                    hold.recv().unwrap();
                    Ok(42)
                });
                result.send(value).unwrap();
            });
            ready.recv().unwrap();
            command("v1.pause_task", 1).unwrap();
            release.send(()).unwrap();
            assert!(output.recv_timeout(Duration::from_millis(50)).is_err());
            assert_eq!(ui.worker("b", cancel, |_| Ok(3)).unwrap(), 3);
            command("v1.resume_task", 1).unwrap();
            assert_eq!(
                output
                    .recv_timeout(Duration::from_secs(2))
                    .unwrap()
                    .unwrap(),
                42
            );
        });
        for (id, action, reason) in [
            (3, "v1.stop_turn", "Turn stopped"),
            (4, "v1.cancel_task", "Task cancelled"),
        ] {
            let err = ui
                .worker("a", &cancel, |stop| {
                    assert!(command("v1.stop_turn", 1).is_err());
                    assert!(!stop.load(Ordering::SeqCst));
                    command(action, id)?;
                    assert!(stop.load(Ordering::SeqCst));
                    Ok(10)
                })
                .unwrap_err();
            assert_eq!(err.to_string(), reason);
        }
        assert!(!cancel.load(Ordering::SeqCst));
    }

    #[test]
    fn conversation_queue_remains_bounded_and_a_failed_save_consumes_no_slot() {
        let ui = Interaction::default();
        let msg = json!({"id":1,"key":"message","text":"hello"});
        assert!(
            ui.command("v1.chat", &msg, |_, _| bail!("disk full"))
                .is_err()
        );
        for n in 1..=crate::conversation::MAX_MESSAGES {
            let mut msg = msg.clone();
            msg["key"] = json!(format!("message-{n}"));
            let receipt = ui.command("v1.chat", &msg, |_, _| Ok(())).unwrap();
            assert_eq!(receipt["message_id"], n);
            if n % 32 == 0 {
                assert!(!ui.can_chat());
                ui.drain(false, &|_| {});
                assert!(
                    ui.command(
                        "v1.send_lead_message",
                        &json!({"id":1,"text":"legacy"}),
                        |_, _| Ok(())
                    )
                    .is_err()
                );
            }
        }
        assert!(!ui.can_chat());
        assert!(ui.command("v1.chat", &msg, |_, _| Ok(())).is_err());
    }

    #[test]
    fn p08_question_storage_failure_keeps_gate_open() {
        let ui = Interaction::default();
        let mut gate = crate::questions::rehearsal();
        gate["kind"] = json!("clarification");
        gate["question_id"] = json!("q1");
        gate["version"] = json!(1);
        ui.publish(&gate.to_string());
        let p = json!({"id":1,"question_id":"q1","version":1,"key":"answer","answers":[{"id":"methods","selected":["email"]}]});
        assert!(
            ui.command("v1.answer_questions", &p, |_, _| bail!("disk full"))
                .is_err()
        );
        let mut snapshot = json!({});
        ui.snapshot(&mut snapshot);
        assert_eq!(snapshot["gate"], gate);
        assert_eq!(
            ui.command("v1.answer_questions", &p, |_, _| Ok(()))
                .unwrap()["accepted"],
            true
        );
        assert!(
            ui.command("v1.answer_questions", &p, |_, _| Ok(()))
                .is_err()
        );
    }

    #[test]
    fn failed_persistence_never_releases_a_gate() {
        let ui = Interaction::default();
        ui.publish(r#"{"kind":"plan","version":1}"#);
        let params = json!({"id":7,"version":1});
        assert!(
            ui.command("v1.approve_plan", &params, |_, _| bail!("storage failure"))
                .is_err()
        );
        ui.command("v1.approve_plan", &params, |_, _| Ok(()))
            .unwrap();
        assert!(
            ui.command("v1.approve_plan", &params, |_, _| Ok(()))
                .is_err()
        );
        assert_eq!(ui.wait(&AtomicBool::new(false), &|_| {}).unwrap(), params);
    }
}

#[test]
fn p12_tool_failed_decision_write_keeps_private_gate() {
    let ui = Interaction::default();
    ui.publish(r#"{"id":9,"kind":"tool","version":1,"request_id":"t1","request_digest":"pin","arguments":{"query":"private"}}"#);
    let p = json!({"id":9,"request_id":"t1","key":"approve","decision":"allow_once","version":1});
    assert!(
        ui.command("v1.decide_tool", &p, |_, _| bail!("storage failure"))
            .is_err()
    );
    let mut view = json!({});
    ui.snapshot(&mut view);
    assert_eq!(view["gate"]["kind"], "tool");
    assert!(!view.to_string().contains("private"));
    ui.command("v1.decide_tool", &p, |_, _| Ok(())).unwrap();
    assert!(!ui.gate_open());
    assert!(ui.command("v1.decide_tool", &p, |_, _| Ok(())).is_err());
}

#[cfg(test)]
mod autonomy_tests {
    use super::*;
    use crate::store::Store;
    use std::sync::mpsc;
    use std::time::Duration;

    fn ui(home: &std::path::Path, db: &Store, id: i64) -> Interaction {
        Interaction {
            run_id: id,
            checkpoint_home: Some(home.into()),
            structural_replans: true,
            execution_policy: Some(
                serde_json::from_value(db.run(id).unwrap()["execution_policy"].clone()).unwrap(),
            ),
            ..Default::default()
        }
    }
    fn count(home: &std::path::Path, id: i64, kind: &str) -> i64 {
        rusqlite::Connection::open(home.join("core.sqlite3"))
            .unwrap()
            .query_row(
                "SELECT count(*) FROM events WHERE run_id=?1 AND kind=?2",
                (id, kind),
                |r| r.get(0),
            )
            .unwrap()
    }
    #[test]
    fn assign_findings_live_gate_preserves_target_rules() {
        for profile in ["strict", "balanced", "trusted_local"] {
            for target in ["a", "b"] {
                let ui = Interaction {
                    execution_policy: Some(
                        serde_json::from_value(json!({"autonomy":profile})).unwrap(),
                    ),
                    ..Default::default()
                };
                let gate = json!({"kind":"correction","version":1,"findings":[
                    {"id":"F1","task_id":"missing"},{"id":"F2","task_id":"b"}]});
                {
                    let mut state = ui.state.lock().unwrap();
                    state.gate = gate.clone();
                }
                let tasks = serde_json::from_value::<Vec<crate::graph::Task>>(json!([
                    {"id":"a","worker":"Backend","task":"first","writes":["a.js"],"depends_on":[]},
                    {"id":"b","worker":"Frontend","task":"second","writes":["b.js"],"depends_on":[]}
                ]))
                .unwrap();
                ui.correction_tasks(&tasks);
                let valid = json!({"id":1,"version":1,"task_id":target,"finding_ids":["F1"],"note":"Route explicitly"});
                for (field, value) in [
                    ("task_id", json!("unknown")),
                    ("finding_ids", json!(["unknown"])),
                    ("finding_ids", json!(["F1", "F1"])),
                    ("version", json!(0)),
                ] {
                    let mut bad = valid.clone();
                    bad[field] = value;
                    assert!(
                        ui.command("v1.send_correction", &bad, |_, _| panic!(
                            "invalid decision saved"
                        ))
                        .is_err()
                    );
                }
                let mut wrong = valid.clone();
                wrong["task_id"] = json!("a");
                wrong["finding_ids"] = json!(["F2"]);
                assert!(
                    ui.command("v1.send_correction", &wrong, |_, _| panic!(
                        "wrong target saved"
                    ))
                    .is_err()
                );
                ui.command("v1.send_correction", &valid, |kind, saved| {
                    assert_eq!(kind, "correction_requested");
                    assert_eq!(saved, &valid);
                    Ok(())
                })
                .expect("human may assign an orphan finding");
                assert_eq!(ui.wait(&AtomicBool::new(false), &|_| {}).unwrap(), valid);
            }
        }
        let ui = Interaction::default();
        ui.state.lock().unwrap().gate = json!({"kind":"correction","version":1,"findings":[
            {"id":"F1","task_id":"missing"},{"id":"F2","task_id":"b"}]});
        let mut choice =
            json!({"id":1,"version":1,"task_id":"a","finding_ids":["F1"],"note":"Legacy"});
        assert!(
            ui.command("v1.send_correction", &choice, |_, _| panic!(
                "legacy orphan accepted"
            ))
            .is_err()
        );
        choice["task_id"] = json!("b");
        choice["finding_ids"] = json!(["F2"]);
        let bytes = choice.to_string();
        ui.command("v1.send_correction", &choice, |kind, saved| {
            assert_eq!(kind, "correction_requested");
            assert_eq!(saved.to_string(), bytes);
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn autonomy_05_both_race_winners_obey_service_interaction_store_lock_order() {
        for human_first in [false, true] {
            let (dir, db, id, gate) = crate::store::autonomy_replan_fixture();
            let ui = Arc::new(ui(dir.path(), &db, id));
            ui.state.lock().unwrap().gate = gate.clone();
            let writer = Arc::new(Mutex::new(db));
            let (go_first, first) = mpsc::channel();
            let (go_second, second) = mpsc::channel();
            let (results, received) = mpsc::channel();
            let mut threads = Vec::new();
            for (human, go) in [(human_first, first), (!human_first, second)] {
                let writer = writer.clone();
                let ui = ui.clone();
                let gate = gate.clone();
                let results = results.clone();
                threads.push(std::thread::spawn(move|| {
                    go.recv_timeout(Duration::from_secs(3)).unwrap();
                    let db=writer.lock().unwrap(); // Same outer writer as dispatch/emit.
                    let accepted=if human {
                        ui.command("v1.decide_replan",&json!({"id":id,"request_id":"r1","version":1,"decision":"accept","key":"human"}),|k,v|db.commit_replan(id,"cook",k,v)).is_ok()
                    } else {ui.publish(&gate.to_string()); ui.state.lock().unwrap().decision.as_ref().is_some_and(|d|d["decided_by"]=="profile")};
                    results.send((human,accepted)).unwrap();
                }));
            }
            go_first.send(()).unwrap();
            let a = received.recv_timeout(Duration::from_secs(3)).unwrap();
            go_second.send(()).unwrap();
            let b = received.recv_timeout(Duration::from_secs(3)).unwrap();
            for t in threads {
                t.join().unwrap();
            }
            assert!(a.1);
            assert!(!b.1);
            let db = writer.lock().unwrap();
            assert_eq!(db.graph(id).unwrap()["graph_version"], 2);
            assert_eq!(count(dir.path(), id, "replan_applied"), 1);
            assert_eq!(count(dir.path(), id, "task_declared"), 1);
            if !human_first {
                assert!(db.replan_replay(id,&json!({"id":id,"request_id":"r1","version":1,"decision":"accept","key":"human"}),false).unwrap().is_none());
            }
        }
    }
    #[test]
    fn autonomy_03_pending_steering_blocks_automatic_decision() {
        let (dir, db, id, gate) = crate::store::autonomy_tests::correction_fixture();
        let ui = ui(dir.path(), &db, id);
        ui.steering.lock().unwrap().pending = Some(json!({"request_id":"human-pending"}));
        ui.publish(&gate.to_string());
        assert_eq!(count(dir.path(), id, "correction_requested"), 0);
    }
    #[test]
    fn autonomy_03_earlier_human_decision_is_not_overwritten() {
        let (dir, db, id, gate) = crate::store::autonomy_tests::correction_fixture();
        let ui = ui(dir.path(), &db, id);
        let earlier = json!({"version":1,"human":"pending"});
        ui.state.lock().unwrap().decision = Some(earlier.clone());
        ui.publish(&gate.to_string());
        assert_eq!(count(dir.path(), id, "correction_requested"), 0);
        assert_eq!(ui.state.lock().unwrap().decision, Some(earlier));
        assert!(ui.state.lock().unwrap().gate.is_null());
    }
    #[test]
    fn autonomy_03_commit_failure_publishes_no_usable_decision() {
        let (dir, db, id, gate) = crate::store::autonomy_tests::correction_fixture();
        let connection = rusqlite::Connection::open(dir.path().join("core.sqlite3")).unwrap();
        connection.execute_batch("CREATE TRIGGER deny_auto BEFORE INSERT ON events WHEN NEW.kind='correction_requested' BEGIN SELECT RAISE(ABORT,'injected'); END;").unwrap();
        let ui = ui(dir.path(), &db, id);
        ui.publish(&gate.to_string());
        assert!(
            ui.wait(&AtomicBool::new(false), &|_| panic!(
                "unexpected provider work"
            ))
            .is_err()
        );
        assert_eq!(count(dir.path(), id, "correction_requested"), 0);
    }
    #[test]
    fn autonomy_06_crash_after_saved_decision_requires_explicit_person_action() {
        let (dir, db, id, gate) = crate::store::autonomy_tests::correction_fixture();
        let ui = ui(dir.path(), &db, id);
        *ui.after_profile_save.lock().unwrap() = Some(Box::new(|| {
            panic!("crash after durable decision before dispatch")
        }));
        let before = count(dir.path(), id, "task_started");
        assert!(
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                || ui.publish(&gate.to_string())
            ))
            .is_err()
        );
        assert_eq!(count(dir.path(), id, "correction_requested"), 1);
        drop(ui);
        drop(db);
        let restarted = Store::open(dir.path()).unwrap();
        assert_eq!(restarted.run(id).unwrap()["status"], "interrupted");
        assert_eq!(count(dir.path(), id, "correction_requested"), 1);
        assert_eq!(count(dir.path(), id, "task_started"), before);
        assert!(
            Store::publish_profile(dir.path(), id, &gate, &Default::default(), true)
                .unwrap()
                .is_none()
        );
        assert_eq!(count(dir.path(), id, "task_started"), before);
        assert_eq!(count(dir.path(), id, "correction_requested"), 1);
    }
}
