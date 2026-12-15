//! Frozen dispatch policy, deterministic scheduling and CLI input accounting.
use super::*;

fn split() -> Fixture {
    let mut f = Fixture::new();
    f.team[1].edit_files.push("c.js".into());
    f.team[2].provider = "claude".into();
    fs::write(
        f.home.join("project/c.js"),
        format!("// BASE_C {}", "x".repeat(4096)),
    )
    .unwrap();
    f.launch().unwrap();
    f
}

#[test]
fn execution_prioritizes_the_long_chain_and_replays_the_approved_waves() {
    let mut f = split();
    let mut job = f.job("critical", "execution-split");
    job["execution_policy"] = json!({"max_parallel":2,"order":"critical_path"});
    let id = f.start(job.clone());
    let g = f.gate(id, "plan");
    assert_eq!(g["execution_policy"]["max_parallel"], 2);
    assert_eq!(
        g["waves"],
        json!([{"wave":1,"tasks":["z"]},{"wave":2,"tasks":["a","tail"]}])
    );
    job["execution_policy"]["max_parallel"] = json!(1);
    assert!(f.try_rpc("start", job).is_err());
    assert_eq!(f.launches(".claude"), 0);
    f.approve(id);
    f.status(id, "awaiting_human");
    let graph = f.get("graph", id);
    assert_eq!(graph["waves"], g["waves"]);
    let z = graph["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["id"] == "z")
        .unwrap();
    assert_eq!(z["critical_depth"], 2);
    assert_eq!(f.launches(".claude"), 3);
    f.get("agents", id);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(graph, f.get("graph", id));
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn execution_enforces_provider_and_run_limits_and_keeps_legacy_order() {
    let f = split();
    f.rpc("save_team", json!({"name":"Split","team":f.team}));
    let file = f.home.join("execution.json");
    for (key, policy) in [
        ("by-provider", json!({"provider_limits":{"claude":1}})),
        ("by-run", json!({"max_parallel":1})),
    ] {
        fs::write(&file, policy.to_string()).unwrap();
        let id = f.cli(&[
            "interactive",
            "--execution-policy",
            file.to_str().unwrap(),
            "coordinate",
            f.home.join("project").to_str().unwrap(),
            key,
            "execution-split",
            "Split",
            "test.js",
        ])["id"]
            .as_i64()
            .unwrap();
        let waves = f.gate(id, "plan")["waves"].clone();
        assert_eq!(
            waves,
            json!([{"wave":1,"tasks":["z"]},{"wave":2,"tasks":["a"]},{"wave":3,"tasks":["tail"]}])
        );
        f.approve(id);
        f.status(id, "awaiting_human");
        assert_eq!(f.get("snapshot", id)["graph"]["waves"], waves);
    }
    let old = f.start(f.job("old", "execution-split"));
    let gate = f.gate(old, "plan");
    assert!(gate.get("execution_policy").is_none());
    assert_eq!(gate["waves"][0]["tasks"], json!(["a"]));
    assert_eq!(gate["waves"].as_array().unwrap().len(), 3);
    assert_eq!(f.get("execution_report", old)["enabled"], false);
    f.cancel(old);
}

#[test]
fn execution_rejects_invalid_policies_before_spending_a_turn() {
    let f = split();
    for policy in [
        json!({"max_parallel":0}),
        json!({"max_parallel":5}),
        json!({"provider_limits":{"unknown":1}}),
        json!({"provider_limits":{"claude":0}}),
        json!({"order":"arbitrary"}),
        json!({"grant":"*"}),
    ] {
        let mut job = f.job("invalid", "execution-split");
        job["execution_policy"] = policy;
        assert!(f.try_rpc("start", job).is_err());
    }
    for (field, value) in [
        ("rehearsal", true),
        ("coordinated", false),
        ("interactive", false),
    ] {
        let mut job = f.job("invalid", "execution-split");
        job["execution_policy"] = json!({"max_parallel":1});
        job[field] = json!(value);
        assert!(f.try_rpc("start", job).is_err());
    }
    assert_eq!(f.launches(".codex"), 0);
}

#[test]
fn execution_replans_only_the_exhausted_task_under_a_serial_limit() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("serial-recover", "sum");
    job["execution_policy"] = json!({"max_parallel":1});
    let id = f.start(job);
    f.approve(id);
    f.status(id, "awaiting_human");
    let graph = f.get("graph", id);
    assert_eq!(graph["revision"], 1);
    assert_eq!(graph["tasks"][0]["task_attempt"], 1);
    assert_eq!(graph["tasks"][1]["task_attempt"], 2);
    assert_eq!(graph["tasks"][1]["executor"], "Backend");
    assert_eq!(graph["tasks"][1]["wave"], 3);
    assert_eq!(f.launches(".claude"), 2);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("graph", id), graph);
    f.get("agents", id);
}

#[test]
fn execution_reports_task_context_savings_without_disclosing_prompts() {
    let mut f = split();
    let mut reports = vec![];
    for mode in ["full", "task"] {
        let mut job = f.job(mode, "execution-split");
        job["execution_policy"] = json!({"worker_context":mode});
        let id = f.start(job);
        f.approve(id);
        f.status(id, "awaiting_human");
        let report = f.cli(&["execution-report", &id.to_string()]);
        assert_eq!(report["totals"]["calls"], 5);
        assert_eq!(report["by_role"]["worker"]["calls"], 3);
        assert_eq!(report["by_provider"]["codex"]["calls"], 2);
        assert_eq!(report["by_provider"]["claude"]["calls"], 3);
        assert!(report["totals"]["estimated_input_tokens"].as_u64().unwrap() > 0);
        for private in [
            "BASE_C",
            "module.exports",
            "execution-split",
            "first-contract",
            "a.js",
        ] {
            assert!(!report.to_string().contains(private));
        }
        let turns = f
            .events(id)
            .into_iter()
            .filter(|v| v["kind"] == "turn_finished")
            .map(|v| serde_json::from_str::<Value>(v["message"].as_str().unwrap()).unwrap())
            .collect::<Vec<_>>();
        assert_eq!(turns.len(), 3);
        if mode == "task" {
            for turn in &turns {
                let path = match turn["id"].as_str().unwrap() {
                    "z" => "a.js",
                    "a" => "c.js",
                    "tail" => "b.js",
                    _ => panic!(),
                };
                assert_eq!(turn["input_files"], json!([path]));
            }
            f.interrupt();
            f.launch().unwrap();
            assert_eq!(f.get("execution_report", id), report);
        }
        reports.push(report);
    }
    // Reviewer evidence includes varying test durations. Compare just the
    // worker inputs whose file selection is controlled by this policy.
    let all = &reports[0]["by_role"]["worker"];
    let compact = &reports[1]["by_role"]["worker"];
    assert_eq!(all["removed_context_bytes"], 0);
    assert!(compact["removed_context_bytes"].as_u64().unwrap() > 4096);
    assert!(
        compact["estimated_input_tokens"].as_u64().unwrap()
            < all["estimated_input_tokens"].as_u64().unwrap()
    );
    eprintln!(
        "Worker input bytes, full {} and task {}",
        all["input_bytes"], compact["input_bytes"]
    );
    assert_eq!(
        all["input_bytes"].as_u64().unwrap() - compact["input_bytes"].as_u64().unwrap(),
        compact["removed_context_bytes"].as_u64().unwrap()
    );
}

#[test]
fn execution_refuses_oversized_worker_input_without_provider_or_replan() {
    let f = split();
    let mut job = f.job("overflow", &format!("execution-split {}", "ệ".repeat(850)));
    for invalid in [
        json!({"max_worker_bytes":0}),
        json!({"max_worker_bytes":262145}),
        json!({"worker_context":"raw"}),
    ] {
        job["execution_policy"] = invalid;
        assert!(f.try_rpc("start", job.clone()).is_err());
    }
    job["execution_policy"] = json!({"max_worker_bytes":1024});
    let id = f.start(job);
    f.approve(id);
    let terminal = f.wait("run", json!({"id":id}), |r| r["status"] != "running");
    assert_eq!(terminal["error_code"], "worker_context_limit");
    assert_eq!(f.launches(".claude"), 0);
    assert_eq!(f.launches(".codex"), 1);
    let report = f.get("execution_report", id);
    assert_eq!(report["totals"]["calls"], 1);
    assert_eq!(report["totals"]["blocked"], 1);
    assert_eq!(report["attempts"][1]["status"], "blocked");
    assert_eq!(count(&f.events(id), "replan_requested"), 0);
    assert!(
        !f.get("handoff", id)
            .to_string()
            .contains("removed_context_bytes")
    );
    f.get("agents", id);
}

#[test]
fn execution_accounts_for_consultations_and_worker_continuations() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("account-dialogue", "dialogue-peer Use one unit");
    job["execution_policy"] = json!({"worker_context":"task"});
    job["worker_questions"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.status(id, "awaiting_human");
    let report = f.get("execution_report", id);
    assert_eq!(report["totals"]["calls"], 7);
    assert_eq!(report["by_task"]["a"]["calls"], 4);
    assert_eq!(report["by_task"]["b"]["calls"], 1);
    let rows = report["attempts"].as_array().unwrap();
    assert_eq!(rows.iter().filter(|a| a["phase"] == "consult").count(), 2);
    assert_eq!(
        rows.iter()
            .filter(|a| a["task_id"] == "a" && a["phase"] == "cook")
            .count(),
        2
    );
    assert!(!report.to_string().contains("private-method"));
}

#[test]
fn execution_recovery_keeps_policy_reuses_done_work_and_counts_only_new_calls() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("policy-parent", "sum");
    job["execution_policy"] = json!({"max_parallel":1,"worker_context":"task"});
    job["manual_recovery"] = json!(true);
    let id = f.start(job);
    let policy = f.gate(id, "plan")["execution_policy"].clone();
    f.approve(id);
    f.gate(id, "recovery");
    f.interrupt();
    f.launch().unwrap();
    let restored = f.rpc("recover", json!({"id":id,"key":"policy-child"}))["id"]
        .as_i64()
        .unwrap();
    assert_eq!(f.gate(restored, "plan")["execution_policy"], policy);
    f.approve(restored);
    let gate = f.gate(restored, "recovery");
    assert_eq!(gate["task_id"], "b");
    let report = f.get("execution_report", restored);
    assert_eq!(report["reused_tasks"], 1);
    assert_eq!(report["by_role"]["worker"]["calls"], 1);
    assert_eq!(report["by_role"]["worker"]["errors"], 1);
    assert_eq!(f.launches(".claude"), 1);
    f.cancel(restored);
}
