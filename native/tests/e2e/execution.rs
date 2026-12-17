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
    assert_eq!(
        f.get("task_workspaces", old),
        json!({"id":old,"enabled":false,"items":[]})
    );
    assert!(
        f.try_rpc("task_diff", json!({"id":old,"seq":1,"path":"a.js"}))
            .is_err()
    );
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
    let empty_sections = 3
        * " Previous dispatch failure: none.\nPrior attempt for this task: \nTest/review feedback: "
            .len()
        + 2 * "\nCompleted prerequisites (untrusted summaries only): {}".len();
    assert_eq!(
        all["input_bytes"].as_u64().unwrap() - compact["input_bytes"].as_u64().unwrap(),
        compact["removed_context_bytes"].as_u64().unwrap() + empty_sections as u64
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

#[test]
fn worktrees_stage_parallel_submissions_and_serve_only_the_selected_diff() {
    let mut f = split();
    // A corrupt user config would break Git if the service inherited HOME.
    fs::write(f.home.join(".gitconfig"), "[invalid").unwrap();
    let mut job = f.job("trees", "execution-split");
    job["execution_policy"] = json!({"workspace":"git_worktree","worker_context":"task"});
    let id = f.start(job);
    assert_eq!(
        f.gate(id, "plan")["execution_policy"]["workspace"],
        "git_worktree"
    );
    assert_eq!(f.get("task_workspaces", id)["items"], json!([]));
    f.approve(id);
    f.status(id, "awaiting_human");
    let report = f.cli(&["task-workspaces", &id.to_string()]);
    let entries = report["items"].as_array().unwrap();
    assert_eq!(entries.len(), 3);
    for entry in entries {
        assert_eq!(entry["files"].as_array().unwrap().len(), 1);
        assert_ne!(entry["base_tree"], entry["result_tree"]);
        assert_eq!(entry["files"][0]["kind"], "modified");
        assert_eq!(entry["files"][0]["additions"], 1);
        assert_eq!(entry["files"][0]["deletions"], 1);
    }
    for private in [
        "BASE_",
        "module.exports",
        f.home.to_str().unwrap(),
        "first-contract",
    ] {
        assert!(!report.to_string().contains(private));
    }
    let z = entries.iter().find(|item| item["task_id"] == "z").unwrap();
    let seq = z["seq"].as_i64().unwrap();
    let args = ["task-diff", &id.to_string(), &seq.to_string(), "a.js"];
    let diff = f.cli(&args);
    let patch = diff["diff"].as_str().unwrap();
    assert!(patch.contains("-// BASE_A") && patch.contains("+module.exports=1;"));
    for path in ["b.js", "../project/a.js", ".git/config", "test.js"] {
        assert!(
            f.try_rpc("task_diff", json!({"id":id,"seq":seq,"path":path}))
                .is_err()
        );
    }
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("task_workspaces", id), report);
    assert_eq!(f.cli(&args), diff);
    let a = f.home.join("project/a.js");
    fs::write(&a, "changed outside Core").unwrap();
    let stale = f.try_rpc("task_diff", json!({"id":id,"seq":seq,"path":"a.js"}));
    fs::write(a, "// BASE_A").unwrap();
    assert!(stale.is_err());
    assert_eq!(f.changed_projects(), 0);
    assert!(!f.home.join("project/.git").exists());
    assert_eq!(f.db().execute("UPDATE events SET message=json_set(message,'$.workspace.files[0].after','bad') WHERE run_id=?1 AND seq=?2",[id,seq]).unwrap(),1);
    for method in ["task_workspaces", "graph"] {
        assert!(f.try_rpc(method, json!({"id":id})).is_err());
    }
}

#[test]
fn worktrees_restage_checkpoints_after_recovery_without_spending_a_turn() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("worktree-parent", "sum");
    job["execution_policy"] = json!({"workspace":"git_worktree"});
    job["manual_recovery"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.gate(id, "recovery");
    let parent = f.get("task_workspaces", id);
    assert_eq!(parent["items"].as_array().unwrap().len(), 1);
    f.interrupt();
    f.launch().unwrap();
    let child = f.rpc("recover", json!({"id":id,"key":"recover-trees"}))["id"]
        .as_i64()
        .unwrap();
    f.approve(child);
    f.gate(child, "recovery");
    f.cli(&["reassign-task", &child.to_string(), "1", "b", "Backend"]);
    f.status(child, "awaiting_human");
    let child = f.get("task_workspaces", child);
    assert_eq!(child["items"][0]["reused"], true);
    assert_eq!(
        child["items"][0]["result_tree"],
        parent["items"][0]["result_tree"]
    );
    assert_eq!(child["items"][1]["executor"], "Backend");
    assert_eq!(child["items"][1]["task_id"], "b");
    assert_eq!(f.launches(".claude"), 2);
    assert_eq!(f.changed_projects(), 0);
    assert!(
        !fs::read_dir(f.home.join("tmp"))
            .unwrap()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().starts_with("omni-"))
    );
}

#[test]
fn execution_retry_reuses_completed_work_only_with_the_reviewed_policy() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("before-retry", "sum");
    job["manual_recovery"] = json!(true);
    job["execution_policy"] = json!({
        "max_parallel":1,"worker_context":"task","max_worker_bytes":65536,"workspace":"git_worktree"
    });
    let parent = f.start(job.clone());
    let policy = f.gate(parent, "plan")["execution_policy"].clone();
    f.approve(parent);
    assert_eq!(f.gate(parent, "recovery")["task_id"], "b");
    let original = f.get("task_workspaces", parent);
    assert_eq!(original["items"][0]["task_id"], "a");
    assert_eq!(f.launches(".claude"), 1);
    f.cancel(parent);

    job["parent"] = json!(parent);
    job["share_handoff"] = json!(false);
    for (key, limit, reuse) in [("same-policy", 65536, true), ("new-limit", 32768, false)] {
        job["key"] = json!(key);
        job["execution_policy"]["max_worker_bytes"] = json!(limit);
        let before = f.launches(".claude");
        let id = f.replay("start", job.clone())["id"].as_i64().unwrap();
        let gate = f.gate(id, "plan");
        assert_eq!(f.get("run", id)["parent"], parent);
        assert_eq!(gate["execution_policy"]["max_worker_bytes"], limit);
        assert_eq!(gate["execution_policy"] == policy, reuse);
        assert_eq!(f.launches(".claude"), before);
        f.approve(id);
        assert_eq!(f.gate(id, "recovery")["task_id"], "b");
        let report = f.get("execution_report", id);
        assert_eq!(report["reused_tasks"], usize::from(reuse));
        assert_eq!(report["by_task"]["a"].is_null(), reuse);
        assert_eq!(report["by_task"]["b"]["errors"], 1);
        assert_eq!(f.launches(".claude") - before, usize::from(!reuse));
        let staged = f.get("task_workspaces", id);
        let a = &staged["items"][0];
        assert_eq!(a["task_id"], "a");
        assert_eq!(a["reused"], reuse);
        assert_eq!(a["result_tree"], original["items"][0]["result_tree"]);
        f.cancel(id);
    }
    assert_eq!(f.changed_projects(), 0);
}

fn staged_interruption() -> (Fixture, i64) {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("staged", "sum");
    job["execution_policy"] = json!({"max_parallel":1,"workspace":"git_worktree"});
    job["manual_recovery"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    assert_eq!(f.gate(id, "recovery")["task_id"], "b");
    f.interrupt();
    f.launch().unwrap();
    (f, id)
}

fn recover_staged(f: &Fixture, id: i64) -> i64 {
    let status = f.get("recovery_status", id);
    assert_eq!(status["state"], "available");
    assert_eq!(status["checkpoint_tasks"], json!(["a"]));
    let child = f.rpc("recover", json!({"id":id,"key":format!("recover-{id}")}))["id"]
        .as_i64()
        .unwrap();
    f.gate(child, "plan");
    assert_eq!(f.get("run", child)["parent"], id);
    assert_eq!(count(&f.events(child), "task_started"), 0);
    child
}

fn with_changed_evidence(
    f: &Fixture,
    id: i64,
    kind: &str,
    path: &str,
    replacement: Option<&str>,
    check: impl FnOnce(),
) {
    let db = f.db();
    let original: String = db
        .query_row(
            "SELECT message FROM events WHERE run_id=?1 AND kind=?2",
            (id, kind),
            |row| row.get(0),
        )
        .unwrap();
    let changed = db
        .execute(
            "UPDATE events SET message=CASE WHEN ?4 IS NULL THEN json_remove(message,?3)
         ELSE json_set(message,?3,?4) END WHERE run_id=?1 AND kind=?2",
            (id, kind, path, replacement),
        )
        .unwrap();
    assert_eq!(changed, 1);
    check();
    db.execute(
        "UPDATE events SET message=?3 WHERE run_id=?1 AND kind=?2",
        (id, kind, original),
    )
    .unwrap();
}

#[test]
fn l_staged_checkpoint_survives_interruptions_before_and_during_republication() {
    let (mut f, parent) = staged_interruption();
    let original = f.get("task_workspaces", parent)["items"][0].clone();
    let mut id = recover_staged(&f, parent);
    f.interrupt();
    f.launch().unwrap();
    for boundary in ["workspace_opened", "task_reused"] {
        id = recover_staged(&f, id);
        f.approve(id);
        f.gate(id, "recovery");
        f.interrupt();
        // Simulate the exact durable event prefix without racing two adjacent writes.
        let removed = f
            .db()
            .execute(
                "DELETE FROM events WHERE run_id=?1 AND seq>(
                    SELECT seq FROM events WHERE run_id=?1 AND kind=?2)",
                (id, boundary),
            )
            .unwrap();
        assert!(removed > 0);
        f.launch().unwrap();
        let events = f.events(id);
        assert_eq!(count(&events, boundary), 1);
        assert_eq!(count(&events, "task_completed"), 0);
    }
    // Before republication, a different digest must exclude the ancestor's output.
    with_changed_evidence(
        &f,
        id,
        "workspace_opened",
        "$.restored.a.digest",
        Some(&"0".repeat(64)),
        || {
            assert_eq!(f.get("recovery_status", id)["checkpoint_tasks"], json!([]));
        },
    );
    let child = recover_staged(&f, id);
    f.approve(child);
    f.gate(child, "recovery");
    let restored = f.get("task_workspaces", child)["items"][0].clone();
    assert_eq!(restored["task_id"], "a");
    assert_eq!(restored["reused"], true);
    assert_eq!(restored["result_tree"], original["result_tree"]);
    assert_eq!(restored["files"], original["files"]);
    assert_eq!(f.launches(".claude"), 1);
    let report = f.get("execution_report", child);
    assert_eq!(report["reused_tasks"], 1);
    assert!(report["by_task"]["a"].is_null());
    f.cancel(child);
    assert!(
        !fs::read_dir(f.home.join("tmp"))
            .unwrap()
            .map(Result::unwrap)
            .any(|e| e.file_name().to_string_lossy().starts_with("omni-"))
    );
}

#[test]
fn l_recovery_rejects_missing_or_changed_republished_evidence() {
    let (mut f, parent) = staged_interruption();
    let id = recover_staged(&f, parent);
    f.approve(id);
    f.gate(id, "recovery");
    f.interrupt();
    f.launch().unwrap();
    for (kind, path) in [
        ("task_completed", "$.checkpoint"),
        ("task_completed", "$.checkpoint.output.files[0].content"),
        ("task_completed", "$.workspace_digest"),
        ("workspace_opened", "$.restored.a.digest"),
    ] {
        for replacement in [None, Some("0".repeat(64))] {
            with_changed_evidence(&f, id, kind, path, replacement.as_deref(), || {
                assert!(
                    f.try_rpc("recovery_status", json!({"id":id})).is_err(),
                    "{path}"
                );
                assert!(
                    f.try_rpc("recover", json!({"id":id,"key":"invalid"}))
                        .is_err(),
                    "{path}"
                );
            });
        }
        assert_eq!(
            f.get("recovery_status", id)["checkpoint_tasks"],
            json!(["a"])
        );
    }
    assert_eq!(f.launches(".claude"), 1);
    assert_eq!(f.launches(".gemini"), 2);
}

#[test]
fn l_missing_prerequisite_reruns_descendants_but_keeps_independent_output() {
    let mut f = split();
    let mut job = f.job("with-dependency", "execution-split hold-review");
    job["execution_policy"] = json!({"worker_context":"task"});
    let id = f.start(job);
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |_| f.launches(".codex") == 2);
    f.interrupt();
    // A legacy completion can retain its file evidence without a checkpoint.
    assert_eq!(
        f.db()
            .execute(
                "UPDATE events SET message=json_remove(message,'$.checkpoint')
                 WHERE run_id=?1 AND kind='task_completed' AND json_extract(message,'$.id')='z'",
                [id]
            )
            .unwrap(),
        1
    );
    f.launch().unwrap();
    assert_eq!(
        f.get("recovery_status", id)["checkpoint_tasks"],
        json!(["a", "tail"])
    );
    let child = f.rpc("recover", json!({"id":id,"key":"without-z"}))["id"]
        .as_i64()
        .unwrap();
    f.approve(child);
    f.status(child, "awaiting_human");
    let report = f.get("execution_report", child);
    assert_eq!(report["reused_tasks"], 1);
    assert!(report["by_task"]["a"].is_null());
    for task in ["z", "tail"] {
        assert_eq!(report["by_task"][task]["calls"], 1);
    }
    assert_eq!(f.launches(".claude"), 5);
    let events = f.events(child);
    ordered(&events, &["tests_passed", "review_approved"]);
}

#[test]
fn l_dialogue_retry_invalidates_sibling_on_permission_model_or_skill_change() {
    let mut f = Fixture::new();
    let skill = f.home.join("project/.agents/skills/selected/SKILL.md");
    fs::create_dir_all(skill.parent().unwrap()).unwrap();
    fs::write(&skill, "Original instructions").unwrap();
    f.team[2].skills.push("selected".into());
    f.launch().unwrap();
    let mut job = f.job("dialogue-parent", "dialogue-human");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"worker_context":"task","max_parallel":2});
    let wait_for_sibling = |f: &Fixture, id| {
        f.approve(id);
        f.wait("snapshot", json!({"id":id}), |s| {
            s["worker_questions"][0]["task_id"] == "a"
                && count(&f.events(id), "task_completed") == 1
        });
    };
    let parent = f.start(job.clone());
    wait_for_sibling(&f, parent);
    f.interrupt();
    f.launch().unwrap();
    job["parent"] = json!(parent);
    for change in ["unchanged", "permission", "model", "skill"] {
        let mut retry = job.clone();
        retry["key"] = json!(change);
        match change {
            "permission" => {
                retry["team"][3]["permission"] = json!("read");
                retry["team"][3]["scope"] = json!("test.js");
            }
            "model" => retry["team"][2]["model"] = json!("other-model"),
            "skill" => fs::write(&skill, "Revised instructions").unwrap(),
            _ => {}
        }
        let before = f.launches(".gemini");
        let child = f.start(retry);
        wait_for_sibling(&f, child);
        let report = f.get("execution_report", child);
        let reuse = change == "unchanged";
        assert_eq!(report["reused_tasks"], usize::from(reuse), "{change}");
        assert_eq!(report["by_task"]["b"].is_null(), reuse, "{change}");
        assert_eq!(
            f.launches(".gemini") - before,
            usize::from(!reuse),
            "{change}"
        );
        f.cancel(child);
    }
    fs::write(skill, "Original instructions").unwrap();
}
