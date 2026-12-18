//! Exercise reviewed budgets through the socket and isolated CLI doubles.
use super::*;

fn job(f: &Fixture, key: &str, goal: &str, calls: u32, retries: u32) -> Value {
    let mut j = f.job(key, goal);
    j["execution_policy"] = json!({"run_budget":{"max_calls":calls,"max_auto_retries":retries}});
    j
}

#[test]
fn budget_is_opt_in_reviewed_and_strict() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    assert_eq!(f.health()["run_budget_capabilities"]["version"], 1);
    let mut j = job(&f, "strict", "sum", 6, 1);
    for invalid in [
        Value::Null,
        json!({"max_calls":1}),
        json!({"max_calls":0,"max_auto_retries":0}),
        json!({"max_calls":1025,"max_auto_retries":0}),
        json!({"max_calls":1,"max_auto_retries":-1}),
        json!({"max_calls":1,"max_auto_retries":1025}),
        json!({"max_calls":2,"max_auto_retries":1,"extra":0}),
    ] {
        let mut bad = j.clone();
        bad["execution_policy"]["run_budget"] = invalid;
        assert!(f.try_rpc("start", bad).is_err());
    }
    assert_eq!(f.launches(".codex"), 0);
    let id = f.start(j.clone());
    assert_eq!(
        f.gate(id, "plan")["execution_policy"]["run_budget"],
        j["execution_policy"]["run_budget"]
    );
    assert_eq!(f.rpc("start", j.clone()), json!({"id":id,"replayed":true}));
    j["execution_policy"]["run_budget"]["max_calls"] = json!(7);
    assert!(f.try_rpc("start", j).is_err());
    assert_eq!(f.launches(".codex"), 1);
    f.approve(id);
    f.status(id, "awaiting_human");
    let report = f.get("execution_report", id);
    assert_eq!(report["totals"]["calls"], 6);
    assert_eq!(
        report["run_budget"],
        json!({"calls_reserved":6,"auto_retries_reserved":1,
        "remaining_calls":0,"remaining_auto_retries":0})
    );
    assert_eq!(count(&f.events(id), "replan_requested"), 1);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("execution_report", id), report);
    let old = f.start(f.job("unlimited", "sum"));
    f.gate(old, "plan");
    assert!(f.get("execution_report", old).get("run_budget").is_none());
    f.cancel(old);
}

#[test]
fn budget_zero_preserves_completed_peer_and_stops_before_replan() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let id = f.start(job(&f, "no-retry", "sum", 12, 0));
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "auto_retry_limit");
    let rows = f.events(id);
    assert_eq!(count(&rows, "task_completed"), 1);
    assert_eq!(count(&rows, "replan_requested"), 0);
    assert_eq!(count(&rows, "run_budget_blocked"), 1);
    assert_eq!(f.launches(".codex"), 1);
    assert_eq!(f.launches(".claude"), 1);
    let report = f.get("execution_report", id);
    assert_eq!(report["run_budget"]["calls_reserved"], 3);
    assert_eq!(report["run_budget"]["auto_retries_reserved"], 0);
    assert_eq!(report["totals"]["errors"], 1);
    f.get("agents", id);
}

#[test]
fn budget_zero_prevents_quota_wait() {
    let mut f = Fixture::new();
    f.team[2].fallback_workers.clear();
    f.launch().unwrap();
    let reset = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 30;
    let id = f.start(job(&f, "no-wait", &format!("p11-worker {reset}"), 10, 0));
    f.gate(id, "plan");
    f.rpc(
        "set_quota_policy",
        json!({"id":id,"key":"allow","max_wait_seconds":60}),
    );
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "auto_retry_limit");
    let events = f.events(id);
    assert_eq!(count(&events, "quota_wait_started"), 0);
    assert_eq!(count(&events, "quota_retry_claimed"), 0);
    assert_eq!(f.launches(".gemini"), 1);
}

#[test]
fn budget_zero_stops_automatic_test_correction() {
    let mut f = Fixture::new();
    f.team[2].provider = "claude".into();
    fs::write(
        f.home.join("project/test.js"),
        "require('node:test')('sum',()=>{throw Error('broken')});",
    )
    .unwrap();
    f.launch().unwrap();
    let id = f.start(job(&f, "no-fix", "sum", 20, 0));
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "auto_retry_limit");
    assert_eq!(count(&f.events(id), "tests_failed"), 1);
    assert_eq!(f.launches(".codex"), 1);
    assert_eq!(f.launches(".claude"), 2);
}

#[test]
fn budget_contended_last_call_and_reviewer_are_bounded() {
    let mut f = Fixture::new();
    f.team[2].provider = "claude".into();
    f.launch().unwrap();
    for calls in [2, 3] {
        let id = f.start(job(&f, &format!("parallel-{calls}"), "sum", calls, 2));
        f.approve(id);
        assert_eq!(f.status(id, "failed")["error_code"], "run_call_limit");
        let events = f.events(id);
        assert_eq!(count(&events, "task_completed"), (calls - 1) as usize);
        assert_eq!(count(&events, "replan_requested"), 0);
        let report = f.get("execution_report", id);
        assert_eq!(report["totals"]["calls"], calls);
        assert_eq!(report["totals"]["blocked"], 1);
        assert_eq!(report["run_budget"]["remaining_calls"], 0);
        assert_eq!(report["run_budget"]["auto_retries_reserved"], 0);
        f.get("agents", id);
    }
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(f.launches(".claude"), 3);
}

#[test]
fn budget_zero_stops_lead_fallback() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut j = job(&f, "no-switch", "sum", 5, 0);
    j["team"][0]["provider"] = json!("agy");
    j["team"][0]["fallback_clis"] = json!([{"provider":"codex","model":""}]);
    let id = f.start(j);
    assert_eq!(f.status(id, "failed")["error_code"], "auto_retry_limit");
    assert_eq!(count(&f.events(id), "role_switched"), 0);
    assert_eq!(f.launches(".codex"), 0);
    assert_eq!(f.launches(".gemini"), 1);
}

#[test]
fn budget_covers_each_tool_turn() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut j = job(&f, "tools", "w5-claude", 3, 0);
    let policy = &mut j["execution_policy"];
    policy["worker_context"] = json!("task");
    policy["workspace"] = json!("isolated");
    policy["max_parallel"] = json!(1);
    policy["worker_tools"] = json!({"versions":{"codex":"offline 1.0","claude":"offline 1.0","agy":"offline 1.0"},
        "max_calls":4,"timeout_seconds":10});
    let id = f.start(j);
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "run_call_limit");
    let report = f.get("execution_report", id);
    assert_eq!(report["by_task"]["a"]["calls"], 2);
    assert_eq!(report["by_task"]["a"]["blocked"], 1);
    assert_eq!(
        f.launches(".claude"),
        4,
        "two calls with one version check each"
    );
    assert_eq!(count(&f.events(id), "replan_requested"), 0);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn budget_follows_reviewed_assembly_into_a_new_run() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "budget-thread");
    let design = draft(&f, t);
    let prior = assemble(&f, t, &design);
    let budget = json!({"max_calls":1,"max_auto_retries":0});
    let selection = json!({"thread":t,"key":"bounded","version":prior["version"],"preset":"Pool",
        "test":"test.js","workers":["Backend","Frontend"],"worker_questions":true,
        "execution_policy":{"max_parallel":2,"worker_context":"task","run_budget":budget}});
    let mut bad = selection.clone();
    bad["execution_policy"]["run_budget"]["max_calls"] = json!(0);
    assert!(f.try_rpc("team_propose", bad).is_err());
    f.rpc("team_propose", selection);
    let v = settled(&f, t);
    assert_ne!(v["assembly"]["digest"], prior["digest"]);
    assert_eq!(v["assembly"]["execution_policy"]["run_budget"], budget);
    let mut start =
        json!({"thread":t,"key":"plan","version":v["version"],"digest":prior["digest"]});
    assert!(f.try_rpc("design_start_plan", start.clone()).is_err());
    start["digest"] = v["assembly"]["digest"].clone();
    let id = f.rpc("design_start_plan", start.clone())["id"]
        .as_i64()
        .unwrap();
    assert_eq!(f.gate(id, "plan")["execution_policy"]["run_budget"], budget);
    assert_eq!(
        f.rpc("design_start_plan", start),
        json!({"id":id,"replayed":true})
    );
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "run_call_limit");
    assert_eq!(
        f.get("execution_report", id)["run_budget"]["calls_reserved"],
        1
    );
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn budget_interrupted_run_retains_inflight_call() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut request = job(&f, "slow-review", "hold-review", 6, 1);
    request["execution_policy"]["max_parallel"] = json!(1);
    let id = f.start(request);
    f.approve(id);
    let live = f.wait("execution_report", json!({"id":id}), |r| {
        r["run_budget"]["calls_reserved"] == 6
    });
    assert_eq!(live["totals"]["calls"], 5);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("run", id)["status"], "interrupted");
    assert_eq!(
        f.get("execution_report", id)["run_budget"],
        live["run_budget"]
    );
}

#[test]
fn budget_chat_uses_the_same_allowance_while_waiting_for_approval() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let id = f.start(job(&f, "lead-chat", "sum", 2, 0));
    f.gate(id, "plan");
    f.rpc("chat", json!({"id":id,"key":"msg","text":"remember-lotus"}));
    f.wait("conversation", json!({"id":id}), |r| {
        r["items"][0]["answer"] == "blue-42"
    });
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "run_call_limit");
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    let report = f.get("execution_report", id);
    assert_eq!(report["by_role"]["lead"]["calls"], 2);
    assert!(!report.to_string().contains("remember-lotus"));
}

#[test]
fn budget_exhaustion_never_waits_for_an_unusable_clarification() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut j = job(&f, "consult", "dialogue-human", 2, 0);
    j["worker_questions"] = json!(true);
    j["execution_policy"]["max_parallel"] = json!(1);
    let id = f.start(j);
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |s| {
        s["run"]["status"] == "failed" || count(&f.events(id), "worker_escalated") > 0
    });
    assert_eq!(count(&f.events(id), "worker_escalated"), 0);
    assert_eq!(f.status(id, "failed")["error_code"], "run_call_limit");
}

#[test]
fn budget_retries_are_shared_across_distinct_recovery_paths() {
    let mut f = Fixture::new();
    fs::write(
        f.home.join("project/test.js"),
        "require('node:test')('sum',()=>{throw Error('broken')});",
    )
    .unwrap();
    f.launch().unwrap();
    let id = f.start(job(&f, "aggregate", "sum", 20, 1));
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "auto_retry_limit");
    let events = f.events(id);
    assert_eq!(count(&events, "replan_requested"), 1);
    assert_eq!(count(&events, "tests_failed"), 1);
    let report = f.get("execution_report", id);
    assert_eq!(report["run_budget"]["auto_retries_reserved"], 1);
    assert_eq!(report["totals"]["calls"], 5);
}
