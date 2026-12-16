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

#[test]
fn two_failed_clis_replan_together_and_keep_the_slow_sibling() {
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
