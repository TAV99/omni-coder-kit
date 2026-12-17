//! One socket-backed Lead journey. Leave the candidate with the human.
use super::*;
use sha2::{Digest, Sha256};

fn review_design(f: &Fixture, t: i64) {
    let brief = prompt(f, t, "p2-brief");
    assert_eq!(brief["questions"].as_array().unwrap().len(), 3);
    f.replay(
        "discovery_send",
        json!({
            "thread":t,"key":"brief","version":brief["version"],
            "answers":[{"id":"goal","text":"private discovery phrase"},
                {"id":"target","selected":["mac"]},{"id":"extras","selected":["docs","tests"]}]
        }),
    );
    let answered = settled(f, t);
    assert!(answered["questions"].is_null());
    f.rpc(
        "design_propose",
        json!({"thread":t,"key":"draft","version":answered["version"]}),
    );
    let draft = settled(f, t);
    assert!(draft["design"]["goal"] == "sum");
    f.rpc("design_edit",json!({
        "thread":t,"key":"edit","version":draft["version"],
        "design":{"goal":"dialogue-human lead-journey","approach":"Two modules","acceptance":"Sum is three"}
    }));
    let current = settled(f, t);
    assert_ne!(current["design"]["digest"], draft["design"]["digest"]);
    f.rpc(
        "design_decide",
        json!({
            "thread":t,"key":"approve","version":current["version"],
            "decision":"approve","digest":current["design"]["digest"]
        }),
    );
}

fn reviewed_team(f: &Fixture, t: i64) -> Value {
    let design = settled(f, t);
    assert_eq!(design["approved"], true);
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    let calls = f.launches(".codex");
    let registry = f.rpc("provider_registry", json!({"thread":t,"preset":"Pool"}));
    assert_eq!(registry["lead_matches"], true);
    assert_eq!(f.launches(".codex"), calls);
    f.rpc(
        "team_propose",
        json!({
            "thread":t,"key":"suggest","version":design["version"],"preset":"Pool","test":"test.js"
        }),
    );
    let suggestion = settled(f, t);
    assert!(suggestion["assembly"]["digest"].is_string());
    f.rpc("team_route",json!({
        "thread":t,"key":"route","version":suggestion["version"],"preset":"Pool","test":"test.js",
        "routing":[{"specialty":"API","prefer":["Backend"],"paths":["a.js"]},
                   {"specialty":"Web","prefer":["Frontend"],"paths":["b.js"]}],
        "worker_questions":true,"execution_policy":{"max_parallel":2,
            "worker_context":"task","max_worker_bytes":65536,"workspace":"git_worktree"}
    }));
    let preview = settled(f, t);
    let assembly = &preview["assembly"];
    assert_ne!(assembly["digest"], suggestion["assembly"]["digest"]);
    assert!(
        assembly["team"] == json!(f.team),
        "roster or grants changed"
    );
    assert_eq!(assembly["worker_questions"], true);
    assert_eq!(assembly["execution_policy"]["workspace"], "git_worktree");
    assert_eq!(f.launches(".codex"), calls + 1);
    assert_eq!(f.rpc("history", json!({})), json!([]));
    preview
}

fn recover_start(f: &Fixture, t: i64, preview: &Value) -> i64 {
    let team = &preview["assembly"];
    let start =
        json!({"thread":t,"version":preview["version"],"key":"launch","digest":team["digest"]});
    // Discard the first response. Only reconcile once the thread shows a committed link.
    let socket = send_raw(
        f,
        &json!({"id":1,"jsonrpc":"2.0","method":"v1.design_start_plan","params":start}),
    );
    let linked = f.wait("discovery_read", json!({"thread":t}), |v| {
        v["run_id"].is_number()
    });
    drop(socket);
    let id = linked["run_id"].as_i64().unwrap();
    assert_eq!(
        f.rpc("design_start_plan", start),
        json!({"id":id,"replayed":true})
    );
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 1);
    let gate = f.gate(id, "plan");
    let run = f.get("run", id);
    for key in ["team", "goal", "worker_questions", "execution_policy"] {
        assert!(run[key] == team[key], "reviewed field changed: {key}");
    }
    assert_eq!(gate["execution_policy"], team["execution_policy"]);
    assert_eq!(gate["waves"][0]["tasks"], json!(["a", "b"]));
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    f.rpc("approve_plan", json!({"id":id,"version":gate["version"]}));
    id
}

fn answer_worker(f: &Fixture, id: i64) {
    let snapshot = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"][0]["task_id"] == "a"
            && s["turns"].as_array().is_some_and(|v| v.len() == 1)
            && f.launches(".gemini") == 1
    });
    let q = &snapshot["worker_questions"][0];
    assert_eq!(q["executor"], "Backend");
    assert_eq!(q["questions"][0]["id"], "method");
    f.replay(
        "worker_answer",
        json!({"id":id,"task_id":q["task_id"],"turn_id":q["turn_id"],
        "request_id":q["request_id"],"key":"answer-private",
        "answers":[{"id":"method","selected":["one"]}]}),
    );
    f.status(id, "awaiting_human");
    assert_eq!((f.launches(".claude"), f.launches(".gemini")), (2, 1));
}

fn verify_review(f: &Fixture, t: i64, id: i64) {
    let events = f.events(id);
    ordered(
        &events,
        &[
            "plan_approved",
            "worker_question",
            "worker_escalated",
            "worker_answer",
            "workspace_merged",
            "tests_passed",
            "review_approved",
        ],
    );
    for kind in [
        "plan_approved",
        "worker_answer",
        "tests_passed",
        "review_approved",
    ] {
        assert_eq!(count(&events, kind), 1, "{kind}");
    }
    assert!(
        events.iter().any(|e| e["kind"] == "review_approved"
            && e["agent"] == "Review"
            && e["message"] == "Checked both merged files"),
        "missing scoped reviewer proof"
    );
    let dialogue = f.get("worker_dialogue", id);
    let entries = dialogue["items"].as_array().unwrap();
    assert_eq!(entries.len(), 3);
    assert!(entries.iter().all(|e| e["task_id"] == "a"));
    let report = f.get("execution_report", id);
    assert_eq!(report["by_task"]["a"]["calls"], 2);
    assert_eq!(report["by_task"]["b"]["calls"], 1);
    let workspaces = f.get("task_workspaces", id);
    let items = workspaces["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    let b = items.iter().find(|v| v["task_id"] == "b").unwrap();
    assert_eq!(b["executor"], "Frontend");
    let change = f.rpc("task_diff", json!({"id":id,"seq":b["seq"],"path":"b.js"}));
    assert!(
        change["diff"]
            .as_str()
            .unwrap()
            .contains("+module.exports=2;")
    );
    let feed = f.rpc("thread_timeline", json!({"thread":t,"limit":100}));
    assert!(
        feed["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["run_id"] == id && e["kind"] == "review_approved")
    );
    for view in [feed, report, workspaces, f.get("agents", id)] {
        let encoded = view.to_string();
        for private in [
            "private discovery phrase",
            "private-method",
            "answer-private",
            "module.exports",
            "BASE_B",
        ] {
            assert!(
                !encoded.contains(private),
                "private content in public projection"
            );
        }
    }
}

#[test]
fn from_discovery_to_human_decision() {
    let mut f = Fixture::new();
    f.team[3].permission = "read".into();
    f.team[3].scope = "test.js".into();
    f.launch().unwrap();
    let health = f.health();
    let pid = health["pid"].as_u64().unwrap();
    let methods = health["methods"].as_array().unwrap();
    for method in [
        "v1.discovery_open",
        "v1.discovery_read",
        "v1.discovery_send",
        "v1.design_propose",
        "v1.design_edit",
        "v1.design_decide",
        "v1.provider_registry",
        "v1.team_propose",
        "v1.team_route",
        "v1.design_start_plan",
        "v1.thread_timeline",
        "v1.worker_dialogue",
        "v1.worker_answer",
        "v1.execution_report",
        "v1.task_workspaces",
        "v1.task_diff",
    ] {
        assert!(methods.contains(&json!(method)), "missing {method}");
    }
    let t = open(&f, "journey");
    review_design(&f, t);
    let preview = reviewed_team(&f, t);
    let id = recover_start(&f, t, &preview);
    answer_worker(&f, id);
    verify_review(&f, t, id);
    assert_eq!(f.health()["pid"], pid);
    // Fixture::preflight verifies the same image for all three CLIs before each request.
    let image = fs::read(f.home.join(".local/bin/codex")).unwrap();
    let core = fs::read(env!("CARGO_BIN_EXE_omni-core")).unwrap();
    let home = f.home.clone();
    drop(f);
    assert!(!home.exists(), "fixture directory remains");
    println!(
        "OMNI_LEAD_JOURNEY {}",
        json!({
            "daemon_pid":pid, "fixture_clis":["codex","claude","agy"],
            "core_sha256":format!("{:x}",Sha256::digest(core)),
            "fixture_sha256":format!("{:x}",Sha256::digest(image)),
            "status":"awaiting_human"
        })
    );
}
