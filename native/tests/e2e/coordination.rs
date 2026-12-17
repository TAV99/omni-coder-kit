//! A wave may have several simultaneous questions or failures.
use super::*;

#[test]
fn simultaneous_worker_answers_are_scoped_and_exactly_once() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("both", "dialogue-both");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"max_parallel":2,"worker_context":"task"});
    let id = f.start(job);
    f.approve(id);
    let s = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"]
            .as_array()
            .is_some_and(|g| g.len() == 2)
    });
    let gates = s["worker_questions"].as_array().unwrap();
    let inputs: Vec<_> = [("a", "Use one unit"), ("b", "Second unit")]
        .into_iter()
        .map(|(task, text)| {
            let g = gates.iter().find(|g| g["task_id"] == task).unwrap();
            json!({
                "id":id,"task_id":task,"turn_id":g["turn_id"],"request_id":g["request_id"],
                "key":format!("answer-{task}"),"answers":[{"id":"method","text":text}]
            })
        })
        .collect();
    let mut crossed = inputs[0].clone();
    crossed["turn_id"] = inputs[1]["turn_id"].clone();
    assert!(f.try_rpc("worker_answer", crossed).is_err());
    let replies = race(
        &f,
        "worker_answer",
        inputs.iter().cycle().take(8).cloned().collect(),
    );
    for task in 0..2 {
        let receipts: Vec<_> = replies
            .iter()
            .skip(task)
            .step_by(2)
            .map(|r| r.as_ref().unwrap())
            .collect();
        assert_eq!(
            receipts.iter().filter(|v| v["replayed"] == false).count(),
            1
        );
        assert_eq!(receipts.iter().filter(|v| v["replayed"] == true).count(), 3);
    }
    f.status(id, "awaiting_human");
    assert_eq!(count(&f.events(id), "worker_answer"), 2);
    assert_eq!((f.launches(".claude"), f.launches(".gemini")), (2, 2));
    f.interrupt();
    f.launch().unwrap();
    for (i, p) in inputs.iter().enumerate() {
        assert_eq!(f.rpc("worker_answer", p.clone())["replayed"], true);
        let history = f
            .rpc("worker_dialogue", json!({"id":id,"task_id":p["task_id"]}))
            .to_string();
        assert!(history.contains(p["answers"][0]["text"].as_str().unwrap()));
        assert!(!history.contains(inputs[1 - i]["answers"][0]["text"].as_str().unwrap()));
    }
    assert_eq!(count(&f.events(id), "worker_answer"), 2);
}

fn dual_fixture() -> Fixture {
    let mut f = Fixture::new();
    f.team[0].provider = "claude".into();
    f.team[3].provider = "claude".into();
    let mut data = f.team[2].clone();
    data.name = "Data".into();
    data.scope = "c.js".into();
    data.provider = "codex".into();
    f.team.push(data);
    fs::write(f.home.join("project/c.js"), "// BASE_C").unwrap();
    f.launch().unwrap();
    f
}

#[test]
fn two_failed_clis_replan_together_and_keep_the_slow_sibling() {
    let mut f = dual_fixture();
    for goal in ["dual-quota", "dual-mixed"] {
        let mut job = f.job(goal, goal);
        job["execution_policy"] = json!({"max_parallel":3,"worker_context":"task"});
        let id = f.start(job);
        let gate = f.gate(id, "plan");
        assert_eq!(gate["waves"][0]["tasks"], json!(["a", "api_route", "b"]));
        f.approve(id);
        f.status(id, "awaiting_human");
        let events = f.events(id);
        ordered(
            &events,
            &[
                "task_started",
                "task_started",
                "task_started",
                "task_completed",
                "replan_requested",
                "graph_revised",
                "review_approved",
            ],
        );
        assert_eq!(count(&events, "task_failed"), 2);
        assert_eq!(count(&events, "replan_requested"), 1);
        assert_eq!(count(&events, "task_completed"), 3);
        let report = f.get("execution_report", id);
        assert_eq!(report["by_task"]["a"]["calls"], 1);
        for task in ["b", "api_route"] {
            assert_eq!(report["by_task"][task]["calls"], 2);
            // A successful CLI call with malformed task output still fails the task.
            assert_eq!(
                report["by_task"][task]["errors"],
                i64::from(goal == "dual-quota" || task == "b"),
                "{goal} {task}"
            );
        }
        let graph = f.get("graph", id);
        f.interrupt();
        f.launch().unwrap();
        assert_eq!(f.get("graph", id), graph);
        assert_eq!(f.get("execution_report", id), report);
        assert_eq!(count(&f.events(id), "task_started"), 5);
    }
}

#[test]
fn pending_split_blocks_dispatch_and_competing_approvals_keep_the_checkpoint() {
    let mut f = Fixture::new();
    common::structural_project(&f.home, &mut f.team);
    f.launch().unwrap();
    let mut job = f.job("split", "p13-split");
    job["structural_replans"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |s| {
        s["can_propose_replan"] == true
    });
    f.rpc(
        "propose_replan",
        json!({"id":id,"key":"proposal","text":"split"}),
    );
    let gate = f.gate(id, "replan");
    let decision = json!({"id":id,"request_id":gate["request_id"],"version":1,"key":"one","decision":"accept"});
    let mut other = decision.clone();
    other["key"] = json!("two");
    let mut stale = other.clone();
    stale["version"] = json!(2);
    assert!(f.try_rpc("decide_replan", stale).is_err());
    assert_eq!(count(&f.events(id), "task_started"), 1);
    let choices = vec![decision, other];
    let replies = race(&f, "decide_replan", choices.clone());
    assert_eq!(replies.iter().filter(|r| r.is_ok()).count(), 1);
    let winner = replies.iter().position(|r| r.is_ok()).unwrap();
    assert_eq!(replies[winner].as_ref().unwrap()["graph_version"], 2);
    f.status(id, "awaiting_human");
    let events = f.events(id);
    assert_eq!(count(&events, "task_started"), 4);
    assert_eq!(count(&events, "review_approved"), 1);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(
        f.rpc("decide_replan", choices[winner].clone())["replayed"],
        true
    );
    assert_eq!(f.get("graph", id)["graph_version"], 2);
    assert_eq!(f.events(id), events);
}

// Two simultaneous quota failures, one independent result and one waiting turn.
fn four_workers() -> (Fixture, Value) {
    let mut f = Fixture::new();
    f.team[0].provider = "claude".into();
    f.team[3].provider = "claude".into();
    for (name, path, provider, base) in [
        ("Data", "c.js", "codex", "// BASE_C"),
        ("Docs", "d.js", "claude", "// BASE_D"),
    ] {
        let mut extra = f.team[2].clone();
        extra.name = name.into();
        extra.provider = provider.into();
        extra.scope = path.into();
        f.team.push(extra);
        fs::write(f.home.join("project").join(path), base).unwrap();
    }
    f.launch().unwrap();
    let mut job = f.job("quad", "dual-quota quad hold-replan");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"max_parallel":4,"worker_context":"task"});
    (f, job)
}

fn waiting(f: &Fixture, id: i64, reused: usize) -> Value {
    let gate = f.gate(id, "plan");
    assert_eq!(
        gate["waves"][0]["tasks"],
        json!(["a", "api_route", "b", "d"])
    );
    f.approve(id);
    let state = f.wait("snapshot", json!({"id":id}), |s| {
        if s["worker_questions"][0]["task_id"] != "d" {
            return false;
        }
        let events = f.events(id);
        count(&events, "task_completed") == 1 && count(&events, "turn_finished") == 3 - reused
    });
    let events = f.events(id);
    assert_eq!(count(&events, "task_started"), 4);
    assert_eq!(count(&events, "task_reused"), reused);
    assert_eq!(count(&events, "replan_requested"), 0);
    let q = &state["worker_questions"][0];
    json!({"id":id,"task_id":"d","request_id":q["request_id"],"turn_id":q["turn_id"],
           "key":"docs-answer","answers":[{"id":"method","selected":["one"]}]})
}

#[test]
fn k_four_workers_restart_mid_replan_and_retry_once() {
    let (mut f, mut job) = four_workers();
    let id = f.start(job.clone());
    let answer = waiting(&f, id, 0);
    f.replay("worker_answer", answer.clone());
    f.wait("snapshot", json!({"id":id}), |_| f.launches(".claude") == 5);
    let events = f.events(id);
    assert_eq!(count(&events, "task_completed"), 2);
    assert_eq!(count(&events, "task_failed"), 2);
    assert_eq!(count(&events, "replan_requested"), 1);
    job["parent"] = json!(id);
    job["key"] = json!("retry");
    assert!(f.try_rpc("start", job.clone()).is_err());
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("recovery_status", id)["state"], "retry_required");
    assert_eq!(f.rpc("worker_answer", answer)["replayed"], true);
    let claims = race(&f, "start", vec![job; 4])
        .into_iter()
        .collect::<anyhow::Result<Vec<_>>>()
        .unwrap();
    let child = claims[0]["id"].as_i64().unwrap();
    assert!(claims.iter().all(|v| v["id"] == child));
    assert_eq!(claims.iter().filter(|v| v["replayed"] == false).count(), 1);
    let live = waiting(&f, child, 1);
    assert_eq!(count(&f.events(child), "worker_answer"), 0);
    f.replay("worker_answer", live);
    f.status(child, "awaiting_human");
    let events = f.events(child);
    for (kind, n) in [
        ("task_completed", 4),
        ("task_failed", 2),
        ("graph_revised", 1),
        ("worker_answer", 1),
        ("review_approved", 1),
    ] {
        assert_eq!(count(&events, kind), n, "{kind}");
    }
    let usage = f.get("execution_report", child);
    assert_eq!(usage["reused_tasks"], 1);
    assert!(usage["by_task"]["a"].is_null());
    assert_eq!(usage["by_task"]["d"]["calls"], 2);
    for id in ["api_route", "b"] {
        assert_eq!(usage["by_task"][id]["calls"], 2);
        assert_eq!(usage["by_task"][id]["errors"], 1);
    }
    assert_eq!((f.launches(".codex"), f.launches(".gemini")), (2, 2));
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.events(child), events);
    assert_eq!(f.get("execution_report", child), usage);
}

#[test]
fn k_cancel_races_worker_answer_and_stops_replacements() {
    let (mut f, job) = four_workers();
    let id = f.start(job);
    let answer = waiting(&f, id, 0);
    let barrier = std::sync::Barrier::new(2);
    let accepted = std::thread::scope(|s| {
        let send = s.spawn(|| {
            barrier.wait();
            f.try_rpc("worker_answer", answer.clone()).is_ok()
        });
        barrier.wait();
        f.cancel(id);
        send.join().unwrap()
    });
    let events = f.events(id);
    assert_eq!(count(&events, "worker_answer"), usize::from(accepted));
    assert_eq!(count(&events, "task_started"), 4);
    assert_eq!(count(&events, "graph_revised"), 0);
    assert_eq!(count(&events, "review_approved"), 0);
    assert!((1..=2).contains(&count(&events, "task_completed")));
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("run", id)["status"], "cancelled");
    assert_eq!(f.events(id), events);
    assert_eq!(f.try_rpc("worker_answer", answer).is_ok(), accepted);
}

// Exercise the real manual fallback, including the interval between two
// selections. No automatic change should survive a rejected proposal.
#[test]
fn o_unsafe_lead_revisions_require_complete_scoped_human_choices() {
    let f = dual_fixture();
    for fault in [
        "edit-done",
        "omit-failure",
        "dependency-cycle",
        "grant-change",
        "unapproved-split",
    ] {
        let mut job = f.job(fault, &format!("dual-quota {fault}"));
        job["execution_policy"] = json!({"max_parallel":3,"worker_context":"task"});
        let id = f.start(job);
        f.approve(id);
        let mut selected = vec![];
        for _ in 0..2 {
            let gate = f.wait("snapshot", json!({"id":id}), |s| {
                s["gate"]["kind"] == "recovery" && !selected.contains(&s["gate"]["task_id"])
            })["gate"]
                .clone();
            assert_eq!(gate["options"], json!(["Backend"]));
            assert_eq!(gate["reason"], "quota");
            assert_eq!(count(&f.events(id), "task_started"), 3);
            assert_eq!(count(&f.events(id), "graph_revised"), 0);
            let mut choice = json!({"id":id,"task_id":gate["task_id"],"version":gate["version"],"worker":"Review"});
            assert!(f.try_rpc("reassign_task", choice.clone()).is_err());
            choice["worker"] = json!("Backend");
            f.rpc("reassign_task", choice);
            selected.push(gate["task_id"].clone());
        }
        assert!(selected.contains(&json!("b")) && selected.contains(&json!("api_route")));
        f.status(id, "awaiting_human");
        let events = f.events(id);
        assert_eq!(count(&events, "recovery_selected"), 2);
        assert_eq!(count(&events, "graph_revised"), 1);
        let revision = events
            .iter()
            .find(|e| e["kind"] == "graph_revised")
            .unwrap();
        assert_eq!(revision["agent"], "Human");
        assert_eq!(count(&events, "task_completed"), 3);
        let graph = f.get("graph", id);
        for t in graph["tasks"].as_array().unwrap() {
            assert_eq!(t["depends_on"], json!([]));
            assert_eq!(t["task_attempt"], if t["id"] == "a" { 1 } else { 2 });
        }
    }
}

#[test]
fn o_lead_split_waits_for_review_and_keeps_original_graph_on_rejection() {
    let mut f = Fixture::new();
    common::structural_project(&f.home, &mut f.team);
    f.launch().unwrap();
    for decision in ["reject", "accept"] {
        let mut job = f.job(decision, &format!("p13-auto-{decision}"));
        job["structural_replans"] = json!(true);
        let id = f.start(job);
        f.approve(id);
        let gate = f.gate(id, "replan");
        let request = &gate["request_id"];
        let preview = f.rpc("replan", json!({"id":id,"request_id":request}));
        assert_eq!(preview["retained"], json!(["a"]));
        assert_eq!(preview["replaced"]["b"], json!(["b1", "b2"]));
        assert_eq!(count(&f.events(id), "task_started"), 2);
        assert_eq!(f.get("graph", id)["graph_version"], 1);
        f.replay(
            "decide_replan",
            json!({"id":id,"request_id":request,"version":1,"key":"review","decision":decision}),
        );
        f.status(id, "awaiting_human");
        let graph = f.get("graph", id);
        let split = decision == "accept";
        assert_eq!(graph["graph_version"], if split { 2 } else { 1 });
        let tasks = graph["tasks"].as_array().unwrap();
        let task = |name: &str| tasks.iter().find(|t| t["id"] == name).unwrap();
        assert_eq!(task("a")["task_attempt"], 1);
        let last = if split { "b2" } else { "b" };
        assert_eq!(task(last)["executor"], "Backend");
        assert_eq!(task("c")["depends_on"], json!([last]));
        assert_eq!(count(&f.events(id), "replan_applied"), usize::from(split));
    }
}

#[test]
fn m_quota_probe_preserves_sign_in_failure_and_completed_sibling() {
    let mut f = Fixture::new();
    f.team[2].fallback_workers.clear();
    f.launch().unwrap();
    let reset = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 5;
    let job = f.job(
        "probe-auth",
        &format!("p11-worker {reset} auth-after-reset"),
    );
    let id = f.start(job);
    f.gate(id, "plan");
    f.rpc(
        "set_quota_policy",
        json!({"id":id,"key":"allow","max_wait_seconds":15}),
    );
    f.approve(id);
    let run = f.status(id, "failed");
    let events = f.events(id);
    assert_eq!(count(&events, "quota_retry_claimed"), 1);
    assert_eq!(count(&events, "task_completed"), 1);
    assert_eq!(count(&events, "replan_requested"), 0);
    assert_eq!(run["error_code"], "auth_required");
    assert_eq!(f.get("quota", id)["waits"][0]["state"], "failed");
    assert_eq!((f.launches(".claude"), f.launches(".gemini")), (1, 2));
    let cards = f.get("agents", id);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("agents", id), cards);
    assert_eq!(f.get("run", id)["error_code"], "auth_required");
}
