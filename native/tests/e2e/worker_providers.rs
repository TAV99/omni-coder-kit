//! Real CLI owners and service, offline transports only.
use super::*;

fn job(f: &Fixture, goal: &str) -> Value {
    let mut j = f.job(goal, goal);
    j["execution_policy"] = json!({"worker_context":"task","workspace":"isolated",
        "worker_tools":{"versions":{"codex":"offline 1.0","claude":"offline 1.0","agy":"offline 1.0"},
        "max_calls":4,"timeout_seconds":10}});
    j
}

fn start(f: &Fixture, j: Value) -> i64 {
    let id = f.start(j.clone());
    assert_eq!(
        f.gate(id, "plan")["execution_policy"]["worker_tools"],
        j["execution_policy"]["worker_tools"]
    );
    f.approve(id);
    id
}

#[test]
fn worker_providers_complete_scoped_edits() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for provider in ["claude", "codex", "agy"] {
        let mut j = job(&f, &format!("w5-{provider}"));
        j["team"][1]["provider"] = json!(provider);
        let id = start(&f, j);
        f.status(id, "awaiting_human");
        let report = f.get("execution_report", id);
        for task in ["a", "b"] {
            assert_eq!(report["by_task"][task]["calls"], 4);
        }
        assert_eq!(count(&f.events(id), "turn_started"), 2);
        assert!(!report.to_string().contains("BASE_"));
        assert_eq!(
            f.get("task_workspaces", id)["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
    }
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn worker_providers_deny_before_import() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for case in [
        "unknown",
        "read-denied",
        "network",
        "stale",
        "bad-anchor",
        "duplicate",
        "raw",
        "limit",
        "version",
    ] {
        let mut j = job(&f, &format!("w5-{case}"));
        let policy = &mut j["execution_policy"]["worker_tools"];
        let code = match case {
            "limit" => {
                policy["max_calls"] = json!(2);
                "worker_tool_limit"
            }
            "version" => {
                policy["versions"]["claude"] = json!("offline 1.1");
                "worker_tools_unavailable"
            }
            _ => "worker_tool_denied",
        };
        let id = start(&f, j);
        let run = f.status(id, "failed");
        assert_eq!(run["error_code"], code, "{case} {run}");
        let report = f.get("execution_report", id);
        if case == "version" {
            assert!(report["by_task"]["a"].is_null());
        } else {
            assert_eq!(report["by_task"]["a"]["calls"], 2);
        }
        assert_eq!(count(&f.events(id), "turn_started"), 2);
        assert_eq!(f.changed_projects(), 0);
    }
}

#[test]
fn worker_providers_recover_only_failed_grant() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for case in ["replace", "partial", "timeout", "reset"] {
        let mut j = job(&f, &format!("w5-{case}"));
        if case == "timeout" {
            j["execution_policy"]["worker_tools"]["timeout_seconds"] = json!(1);
        }
        if case == "partial" {
            j["team"][2]["provider"] = json!("codex");
        }
        if case == "reset" {
            j["team"][2]["fallback_workers"] = json!([]);
            let reset = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs()
                + 6;
            j["goal"] = json!(format!("w5-reset-{reset}"));
        }
        let id = f.start(j.clone());
        f.gate(id, "plan");
        if case == "reset" {
            f.rpc(
                "set_quota_policy",
                json!({"id":id,"key":"allow","max_wait_seconds":15}),
            );
        }
        f.approve(id);
        f.status(id, "awaiting_human");
        let report = f.get("execution_report", id);
        assert_eq!(report["by_task"]["a"]["calls"], 4);
        assert_eq!(report["by_task"]["b"]["calls"], 6);
        let proof = f.get("task_workspaces", id);
        assert_eq!(proof["items"].as_array().unwrap().len(), 2);
        let events = f.events(id);
        assert_eq!(count(&events, "task_completed"), 2);
        if case == "reset" {
            assert_eq!(f.get("quota", id)["waits"][0]["state"], "resumed");
            assert_eq!(count(&events, "quota_retry_claimed"), 1);
        } else {
            assert_eq!(count(&events, "replan_requested"), 1);
        }
        f.interrupt();
        f.launch().unwrap();
        assert_eq!(f.get("execution_report", id), report);
        assert_eq!(f.get("task_workspaces", id), proof);
        let receipt = f.rpc("start", j);
        assert_eq!(receipt["replayed"], true);
        assert_eq!(receipt["id"], id);
        assert_eq!(f.changed_projects(), 0);
    }
}

#[test]
fn worker_providers_auth_cancel_and_budget() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let id = start(&f, job(&f, "w5-auth"));
    assert_eq!(f.status(id, "failed")["error_code"], "auth_required");
    assert_eq!(count(&f.events(id), "replan_requested"), 0);
    let mut j = job(&f, "w5-budget");
    j["execution_policy"]["max_worker_bytes"] = json!(1024);
    let id = start(&f, j);
    assert_eq!(f.status(id, "failed")["error_code"], "worker_context_limit");
    assert_eq!(f.get("execution_report", id)["by_task"]["b"]["calls"], 1);
    let before = f.launches(".gemini");
    let id = start(&f, job(&f, "w5-cancel"));
    f.wait("run", json!({"id":id}), |_| {
        f.launches(".gemini") >= before + 4
    });
    f.cancel(id);
    f.interrupt();
    assert_eq!(f.changed_projects(), 0);
    assert!(
        !fs::read_dir(f.home.join("tmp"))
            .unwrap()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().starts_with("omni-worker-"))
    );
}

#[test]
fn worker_providers_validate_policy_before_dispatch() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for (key, value) in [
        ("max_calls", json!(1)),
        ("max_calls", json!(9)),
        ("timeout_seconds", json!(0)),
        ("timeout_seconds", json!(181)),
        ("versions", json!({})),
        ("versions", json!({"custom":"1"})),
        ("versions", json!({"agy":"x\nx"})),
        ("network", json!(true)),
    ] {
        let mut j = job(&f, "w5-invalid");
        j["execution_policy"]["worker_tools"][key] = value;
        assert!(f.try_rpc("start", j).is_err());
    }
    let mut j = job(&f, "w5-invalid");
    j["execution_policy"]["workspace"] = json!("snapshot");
    assert!(f.try_rpc("start", j).is_err());
    assert_eq!(f.launches(".codex"), 0);
}

#[test]
fn worker_providers_share_budget_and_receipts_across_questions() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut j = job(&f, "w5-ask");
    j["worker_questions"] = json!(true);
    let id = start(&f, j);
    let snap = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"][0]["task_id"] == "a"
    });
    let q = &snap["worker_questions"][0];
    let answer = json!({"id":id,"key":"answer","task_id":"a","request_id":q["request_id"],
        "turn_id":q["turn_id"],"answers":[{"id":"method","selected":["one"]}]});
    f.replay("worker_answer", answer);
    f.status(id, "awaiting_human");
    let report = f.get("execution_report", id);
    assert_eq!(report["by_task"]["a"]["calls"], 4);
    assert_eq!(count(&f.events(id), "worker_answer"), 1);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn isolated_default_checks_versions_and_preserves_both_start_requests() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    assert!(
        f.health()["worker_capabilities"]["features"]
            .as_array()
            .unwrap()
            .contains(&json!("isolated_default"))
    );
    for coordinated in [true, false] {
        let mut request = f.job(&format!("default-{coordinated}"), "w5-claude");
        request["coordinated"] = json!(coordinated);
        request["interactive"] = json!(coordinated);
        let id = f.start(request.clone());
        let gate = f.gate(id, "plan");
        let policy = &gate["execution_policy"];
        assert_eq!(policy["worker_context"], "task");
        assert_eq!(policy["workspace"], "isolated");
        assert_eq!(policy["worker_artifacts"], true);
        assert_eq!(policy["worker_tools"]["versions"]["claude"], "offline 1.0");
        assert_eq!(f.rpc("start", request)["replayed"], true);
        f.approve(id);
        f.status(id, "awaiting_human");
        let evidence = f.get("task_workspaces", id);
        let items = evidence["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert!(
            items
                .iter()
                .all(|item| item["isolation_digest"].is_string())
        );
        assert_eq!(f.changed_projects(), 0);
    }
}

#[test]
fn isolated_default_blocks_stale_requested_pins_before_planning() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    let mut j = job(&f, "stale");
    j["execution_policy"]["worker_tools"]["versions"]["claude"] = json!("offline 1.1");
    assert!(f.try_rpc("start", j).is_err());
    assert_eq!(f.rpc("history", json!({})), json!([]));
    assert_eq!(f.launches(".codex"), 2, "Only --version and login status");
    assert_eq!(f.changed_projects(), 0);
}
