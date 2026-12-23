//! Offline end-to-end checks through the actual CLI and JSON-RPC socket.
#![cfg(target_os = "macos")]
mod support;
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::{fs::symlink, net::UnixStream},
    time::{SystemTime, UNIX_EPOCH},
};
use support::{Fixture, common, count, ordered, trace};

#[test]
fn p15_fixture_missing() {
    let mut f = Fixture::new();
    let exe = f.home.join(".local/bin/agy");
    fs::remove_file(&exe).unwrap();
    assert!(f.launch().is_err());
    symlink(f.home.join(".local/bin/codex"), &exe).unwrap();
    assert!(f.launch().is_err());
    fs::remove_file(&exe).unwrap();
    fs::copy("/usr/bin/false", &exe).unwrap();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o555)).unwrap();
    assert!(f.launch().is_err());
    assert!(!f.home.join("state/core.sock").exists());
}

#[test]
fn p15_fixture_isolation() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let first = f.health();
    let mut paid = f.job("offline", "sum");
    paid["team"][0]["connection"] = json!("api");
    assert!(
        f.try_rpc("start", paid)
            .unwrap_err()
            .to_string()
            .contains("CLI-only")
    );
    let mut other = Fixture::new();
    let path = other.home.clone();
    other.launch().unwrap();
    assert_ne!(first["pid"], other.health()["pid"]);
    assert!(
        std::panic::catch_unwind(move || {
            let _guard = other;
            panic!("simulated test interruption");
        })
        .is_err()
    );
    assert!(!path.exists());
    assert_eq!(first, f.health());
}

#[test]
fn p15_conversation() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("questions", "p08-live");
    job["interactive_questions"] = json!(true);
    let id = f.start(job);
    let gate = f.gate(id, "clarification");
    assert_eq!(gate["question_id"], "q1");
    f.replay(
        "answer_questions",
        json!({
            "id":id, "question_id":"q1", "version":1, "key":"choice",
            "answers":[{"id":"methods","selected":["email"]}]
        }),
    );
    f.gate(id, "plan");
    let chat = json!({"id":id,"key":"lost","text":"remember-lotus"});
    // Disconnect before reading a single byte of the acknowledgement.
    let mut socket = UnixStream::connect(f.home.join("state/core.sock")).unwrap();
    writeln!(
        socket,
        "{}",
        json!({"jsonrpc":"2.0","id":7,"method":"v1.chat","params":chat})
    )
    .unwrap();
    // Observe the committed send on a second connection. Closing the
    // sender too early could also lose the request, a different fault.
    f.wait("conversation", json!({"id":id}), |v| {
        !v["items"][0].is_null()
    });
    drop(socket);
    f.health();
    let thread = f.wait("conversation", json!({"id":id}), |v| {
        assert_ne!(v["items"][0]["state"], "failed");
        v["items"][0]["answer"] == "blue-42"
    });
    assert_eq!(f.rpc("chat", chat)["replayed"], true);
    assert_eq!(thread["items"].as_array().unwrap().len(), 1);
    assert_eq!(f.gate(id, "plan")["version"], 1);
    let events = f.events(id);
    ordered(
        &events,
        &["question_answered", "lead_message", "lead_answer"],
    );
    f.cancel(id);
    trace(
        include_str!("scenarios/conversation.json"),
        json!({
            "case": "conversation",
            "question_version": gate["version"],
            "messages": count(&events,"lead_message"),
            "answers": count(&events,"lead_answer"),
            "forms": count(&events,"question_answered"),
            "worker_calls": count(&events,"task_started")
        }),
    );
}

#[test]
fn p15_parallel() {
    let mut f = Fixture::new();
    let other = f.second_project();
    f.launch().unwrap();
    let a = f.start(f.job("one", "sum"));
    let mut job = f.job("two", "sum");
    job["project"] = json!(other);
    let b = f.start(job);
    assert_ne!(a, b);
    f.gate(b, "plan");
    f.approve(a);
    f.approve(b);
    for id in [a, b] {
        f.status(id, "awaiting_human");
        let agents = f.get("agents", id);
        let card = |name: &str| {
            agents["cards"]
                .as_array()
                .unwrap()
                .iter()
                .find(|v| v["card_id"] == name)
                .unwrap()
        };
        let second = card("worker:b");
        let events = f.events(id);
        assert_eq!(count(&events, "task_started"), 3);
        trace(
            include_str!("scenarios/parallel.json"),
            json!({
                "case": "parallel",
                "a_calls": card("worker:a")["attempts"].as_array().unwrap().len(),
                "b_calls": second["attempts"].as_array().unwrap().len(),
                "owner": second["owner"],
                "executor": second["executor"],
                "reason": second["attempts"][0]["reason"],
                "revision": f.get("graph",id)["revision"]
            }),
        );
    }
    // Both projects use Claude for A and the retry of B, and agy for B.
    // Count actual process launches independently from the Core journal.
    assert_eq!(f.launches(".claude"), 4);
    assert_eq!(f.launches(".gemini"), 2);
}

#[test]
fn p15_streaming() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("stream", "p10-stream");
    job["team"][0]["provider"] = json!("claude");
    job["team"][0]["fallback_clis"] = json!([{"provider":"codex","model":""}]);
    let id = f.start(job);
    f.gate(id, "plan");
    f.rpc(
        "chat",
        json!({"id":id,"key":"stream","text":"fallback-now"}),
    );
    let params = json!({"id":id,"message_id":1});
    f.wait("reply_preview", params.clone(), |v| {
        v["state"] == "live" && v["text"].as_str().is_some_and(|s| !s.is_empty())
    });
    assert!(f.get("conversation", id)["items"][0]["answer"].is_null());
    f.health();
    f.wait("conversation", json!({"id":id}), |v| {
        v["items"][0]["answer"] == "Fallback answer"
    });
    let preview = f.rpc("reply_preview", params);
    assert_eq!(preview["text"], "Fallback answer");
    let events = f.events(id);
    f.cancel(id);
    let mut job = f.job("steer", "p10-steer");
    job["team"][2]["provider"] = json!("claude");
    let id = f.start(job);
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |s| {
        s["turns"].as_array().is_some_and(|t| !t.is_empty())
    });
    f.rpc(
        "steer",
        json!({"id":id,"key":"change","task_id":"b","text":"Include keyboard navigation"}),
    );
    let gate = f.gate(id, "steering");
    assert_eq!(gate["after"], "second with keyboard navigation");
    f.replay(
        "decide_steering",
        json!({"id":id,"key":"reject","request_id":"s1","version":1,"decision":"reject"}),
    );
    f.status(id, "awaiting_human");
    assert_eq!(f.get("graph", id)["tasks"][1]["task"], "second");
    trace(
        include_str!("scenarios/streaming.json"),
        json!({
            "case": "streaming",
            "generation": preview["generation"],
            "state": preview["state"],
            "answers": count(&events,"lead_answer"),
            "steer_applied": count(&f.events(id),"steer_applied")
        }),
    );
}

#[test]
fn p15_quota() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut claims = vec![];
    for scenario in ["unknown", "known", "cancel"] {
        let reset = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            + if scenario == "cancel" { 10 } else { 5 };
        let before = f.launches(".gemini");
        let mut job = f.job(scenario, "sum");
        if scenario != "unknown" {
            job["goal"] = json!(format!("p11-worker {reset}"));
            job["team"][2]["fallback_workers"] = json!([]);
        }
        let id = f.start(job);
        f.gate(id, "plan");
        f.rpc(
            "set_quota_policy",
            json!({"id":id,"key":"wait","max_wait_seconds":15}),
        );
        f.approve(id);
        if scenario == "cancel" {
            f.wait("quota", json!({"id":id}), |q| {
                q["waits"][0]["state"] == "waiting"
            });
            f.cancel(id);
        } else {
            f.status(id, "awaiting_human");
        }
        let q = f.get("quota", id);
        if scenario == "unknown" {
            assert_eq!(q["waits"], json!([]));
        }
        if scenario == "known" {
            assert_eq!(q["waits"][0]["state"], "resumed");
            assert_eq!(f.get("graph", id)["tasks"][1]["task_attempt"], 2);
            assert!(
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_secs()
                    >= reset
            );
        }
        let retries = count(&f.events(id), "quota_retry_claimed");
        assert_eq!(f.launches(".gemini") - before, 1 + retries);
        claims.push(retries);
    }
    trace(
        include_str!("scenarios/quota.json"),
        json!({
            "case": "quota",
            "unknown": claims[0],
            "known": claims[1],
            "cancelled": claims[2]
        }),
    );
}

#[test]
fn p15_tools() {
    let mut f = Fixture::new();
    common::docs_project(&f.home, &mut f.team);
    f.launch().unwrap();
    common::register_tool(&f.home, "plugin_json");
    let mut launches = vec![];
    for (decision, state) in [("deny", "denied"), ("allow_once", "succeeded")] {
        let mut job = f.job(decision, "p12-lookup");
        job["local_tools"] = json!(true);
        let id = f.start(job);
        assert_eq!(f.gate(id, "tool")["version"], 1);
        f.replay(
            "decide_tool",
            json!({"id":id,"request_id":"t1","version":1,"key":"decision","decision":decision}),
        );
        f.gate(id, "plan");
        assert_eq!(f.get("tools", id)["requests"][0]["state"], state);
        launches.push(count(&f.events(id), "tool_started"));
        f.cancel(id);
    }
    trace(
        include_str!("scenarios/tools.json"),
        json!({
            "case": "tools",
            "denied_launches": launches[0],
            "allowed_launches": launches[1]
        }),
    );
}

#[test]
fn p15_graph() {
    let mut f = Fixture::new();
    common::structural_project(&f.home, &mut f.team);
    f.launch().unwrap();
    let mut job = f.job("graph", "p13-restart");
    job["structural_replans"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |v| {
        v["can_propose_replan"] == true
    });
    f.rpc(
        "propose_replan",
        json!({"id":id,"key":"proposal","text":"split"}),
    );
    assert_eq!(f.gate(id, "replan")["request_id"], "r1");
    let proposal = f.rpc("replan", json!({"id":id,"request_id":"r1"}));
    let decision =
        json!({"id":id,"request_id":"r1","version":1,"key":"choice","decision":"accept"});
    assert_eq!(f.rpc("decide_replan", decision.clone())["graph_version"], 2);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("decide_replan", decision)["replayed"], true);
    assert!(f.try_rpc("changes", json!({"id":id})).is_err());
    let graph = f.get("graph", id);
    let recovery = f.get("recovery_status", id);
    assert_eq!(recovery["checkpoint_tasks"], proposal["retained"]);
    trace(
        include_str!("scenarios/graph.json"),
        json!({
            "case": "graph",
            "retained": recovery["checkpoint_tasks"],
            "invalidated": proposal["invalidated"],
            "split": proposal["replaced"]["b"],
            "version": graph["graph_version"],
            "reviews": count(&f.events(id),"review_approved")
        }),
    );
}

#[test]
fn p15_recover() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("parent", "sum");
    job["manual_recovery"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.gate(id, "recovery");
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(
        f.get("recovery_status", id)["checkpoint_tasks"],
        json!(["a"])
    );
    let cursor = f.get("snapshot", id)["through_seq"].clone();
    let params = json!({"id":id,"key":"child"});
    let child = f.rpc("recover", params.clone())["id"].as_i64().unwrap();
    let replay = f.rpc("recover", params);
    assert_eq!(replay["id"], child);
    // The parent event cursor covers its own journal. A second window must
    // refresh recovery_status independently to discover the new child.
    assert_eq!(f.get("snapshot", id)["through_seq"], cursor);
    let second = f.cli(&["recovery-status", &id.to_string()]);
    assert_eq!(second["state"], "recovered");
    assert_eq!(second["recovered_id"], child);
    assert!(
        f.try_rpc("recover", json!({"id":id,"key":"other-window"}))
            .is_err()
    );
    assert_eq!(f.get("run", child)["parent"], id);
    f.gate(child, "plan");
    assert_eq!(count(&f.events(child), "task_started"), 0);
    f.approve(child);
    f.gate(child, "recovery");
    f.cli(&["reassign-task", &child.to_string(), "1", "b", "Backend"]);
    let run = f.status(child, "awaiting_human");
    let graph = f.get("graph", child);
    let reused = graph["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|t| t["reused"] == true)
        .map(|t| &t["id"])
        .collect::<Vec<_>>();
    let events = f.events(child);
    assert_eq!(count(&events, "plan_approved"), 1);
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 2);
    ordered(
        &events,
        &["plan_approved", "tests_passed", "review_approved"],
    );
    trace(
        include_str!("scenarios/recover.json"),
        json!({
            "case": "recover",
            "parent_status": f.get("run",id)["status"],
            "child_status": run["status"],
            "replayed_receipts": usize::from(replay["replayed"]==true),
            "reused_tasks": reused,
            "fresh_test": count(&events,"tests_passed")==1,
            "fresh_review": count(&events,"review_approved")==1,
            "project_writes": f.changed_projects()
        }),
    );
}

#[test]
fn p15_memory() {
    let mut f = Fixture::new();
    let other = f.second_project();
    let seed = f.seed();
    f.launch().unwrap();
    assert_eq!(support::journal(&f.db()), seed);
    let schema: i64 = f
        .db()
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .unwrap();
    let runs = f.rpc("history", json!({}));
    assert_eq!(runs[0]["parent"], 40);
    let project = f.home.join("project");
    let note = f.rpc(
        "save_note",
        json!({
            "project": project,
            "key": "add",
            "body": "Prefer the saved checkout label."
        }),
    );
    let mut job = f.job("memory", "sum");
    job["lead_notes"] = json!([{"id":note["id"],"version":1,"digest":note["digest"]}]);
    let mut foreign = job.clone();
    foreign["project"] = json!(other);
    foreign["key"] = json!("foreign");
    let notes = f.rpc("memory", json!({"project":other}));
    assert!(f.try_rpc("start", foreign).is_err());
    let id = f.start(job);
    f.gate(id, "plan");
    assert_eq!(
        f.get("context_budget", id)["included_note_ids"],
        json!([note["id"]])
    );
    f.rpc(
        "forget_note",
        json!({
            "project": project,
            "key": "remove",
            "id": note["id"],
            "version": 1
        }),
    );
    f.interrupt();
    f.launch().unwrap();
    assert!(
        f.try_rpc("recover", json!({"id":id,"key":"stale"}))
            .is_err()
    );
    trace(
        include_str!("scenarios/memory.json"),
        json!({
            "case": "memory",
            "schema": schema,
            "runs": runs.as_array().unwrap().len(),
            "other_notes": notes["items"].as_array().unwrap().len(),
            "reason": f.get("recovery_status",id)["state"]
        }),
    );
}

#[test]
fn p15_delivery() {
    let parent = std::env::var_os("OMNI_P15_DELIVERY_PARENT");
    let mut f = match &parent {
        Some(root) => Fixture::in_dir(
            tempfile::Builder::new()
                .prefix("delivery-")
                .tempdir_in(root)
                .unwrap(),
        ),
        None => Fixture::new(),
    };
    let example = std::path::Path::new("examples/modules/typescript");
    let project = f.home.join("project");
    for name in ["a.js", "b.js", "test.js"] {
        fs::remove_file(project.join(name)).unwrap();
    }
    for name in [
        "package.json",
        "tsconfig.json",
        "src/index.ts",
        "src/pricing.ts",
        "tests/order.test.ts",
    ] {
        let dest = project.join(name);
        fs::create_dir_all(dest.parent().unwrap()).unwrap();
        fs::copy(example.join("project").join(name), dest).unwrap();
    }
    f.team = serde_json::from_slice(&fs::read(example.join("team.json")).unwrap()).unwrap();
    f.launch().unwrap();
    let mut job = f.job("checkout", "p15-typescript");
    job["coordinated"] = json!(false);
    job["test"] = json!("tests/order.test.ts");
    let id = f.start(job);
    f.approve(id);
    f.status(id, "awaiting_human");
    let changes = f.get("changes", id);
    let candidate = json!({"id":id,"digest":changes["digest"]});
    f.cli(&[
        "select-patch",
        &id.to_string(),
        changes["digest"].as_str().unwrap(),
    ]);
    let draft = f.rpc("ship_draft", candidate.clone());
    assert_eq!(draft, f.rpc("ship_draft", candidate.clone()));
    assert_eq!(f.get("github_status", id)["pr"], Value::Null);
    // Simulate reconnecting to a P4 draft receipt. Only read the local
    // journal. No terminal GitHub command, credentials or remote are used.
    f.interrupt();
    let receipt = json!({"id":id,"digest":changes["digest"],"repo":"org/demo","kind":"pr","reference":"main",
        "repo_id":"R_test","visibility":"PRIVATE","branch":"codex/topic","base_head":"1".repeat(40),
        "commit":"2".repeat(40),"title_sha256":"3".repeat(64),"body_sha256":"4".repeat(64),
        "state":"verified","url":"https://github.com/org/demo/pull/7"});
    f.db()
        .execute(
            "INSERT INTO events(run_id,phase,agent,kind,message)
         VALUES(?1,'ship','Core','github_verified',?2)",
            rusqlite::params![id, receipt.to_string()],
        )
        .unwrap();
    f.launch().unwrap();
    let status = f.get("github_status", id);
    assert_eq!(status["pr"]["digest"], changes["digest"]);
    assert_eq!(f.cli(&["github-status", &id.to_string()]), status);
    let events = f.events(id);
    ordered(
        &events,
        &[
            "build_passed",
            "tests_passed",
            "review_approved",
            "candidate_accepted",
            "github_verified",
        ],
    );
    assert_eq!(count(&events, "candidate_accepted"), 1);
    assert_eq!(count(&events, "tests_passed"), 1);
    assert_eq!(count(&events, "review_approved"), 1);
    let base = project.join("src/index.ts");
    let saved = fs::read(&base).unwrap();
    fs::write(&base, "// changed after review").unwrap();
    let ship = f.get("ship", id);
    assert_eq!(ship["can_export"], false);
    for method in ["export_patch", "ship_draft"] {
        assert!(f.try_rpc(method, candidate.clone()).is_err());
    }
    assert!(
        f.try_rpc(
            "decide_candidate",
            json!({"id":id,"digest":changes["digest"],"accept":true})
        )
        .is_err()
    );
    fs::write(base, saved).unwrap();
    trace(
        include_str!("scenarios/delivery.json"),
        json!({
            "case": "delivery",
            "builds": count(&events,"build_passed"),
            "files": changes["files"].as_array().unwrap().len(),
            "receipts": count(&events,"github_verified"),
            "state": ship["state"],
            "published": draft["published"]
        }),
    );
    if parent.is_some() {
        assert_eq!(f.get("ship", id)["state"], "ready");
        assert_eq!(f.rpc("ship_draft", candidate), draft);
        f.hand_off();
    }
}

#[test]
fn p15_compatibility() {
    let mut f = Fixture::new();
    f.seed();
    f.launch().unwrap();
    let id = 41;
    let before = f.events(id);
    let legacy = f.legacy_cli(&["health"]);
    assert_eq!(legacy["protocol"], 1);
    assert!(legacy.get("worker_capabilities").is_none());
    assert_eq!(legacy["pid"], f.health()["pid"]);
    assert_eq!(
        legacy["methods"],
        json!(["v1.health", "v1.snapshot", "v1.events"])
    );
    let negotiated = |args: &[&str]| {
        let method = args[0].replace('-', "_");
        legacy["methods"]
            .as_array()
            .unwrap()
            .contains(&json!(format!("v1.{method}")))
            .then(|| f.legacy_cli(args))
    };
    let snapshot = negotiated(&["snapshot", &id.to_string()]).unwrap();
    assert_eq!(snapshot["run"]["status"], "cancelled");
    assert!(snapshot["gate"].is_null());
    assert_eq!(snapshot, f.get("snapshot", id));
    let raw = negotiated(&["events", &id.to_string()]).unwrap();
    assert_eq!(raw, json!(before));
    // A valid write would succeed against the real daemon. The reference
    // client must skip it when the method is missing from health.
    let project = f.home.join("project");
    fs::write(f.home.join("note.json"), r#"{"body":"Legacy client"}"#).unwrap();
    assert!(negotiated(&["save-note", "project", "legacy", "note.json"]).is_none());
    let notes = f.rpc("memory", json!({"project":project}));
    assert_eq!(notes["items"], json!([]));
    let timeline = f.get("timeline", id);
    assert!(!timeline.to_string().contains("unrecognized"));
    let after = f.events(id);
    assert_eq!(before, after);
    trace(
        include_str!("scenarios/compatibility.json"),
        json!({
            "case": "compatibility",
            "unknown": count(&before,"future_observation"),
            "mutations": after.len()-before.len(),
            "visible": count(timeline["items"].as_array().unwrap(),"future_observation")
        }),
    );
}

#[path = "support/reliability.rs"]
mod reliability;

#[path = "e2e/discovery.rs"]
mod discovery;

#[test]
fn worker_dialogue_is_targeted_durable_and_private() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("dialogue", "dialogue-human");
    job["worker_questions"] = json!(true);
    let mut bad = job.clone();
    bad["interactive"] = json!(false);
    assert!(f.try_rpc("start", bad).is_err());
    let id = f.start(job);
    f.approve(id);
    let s = f.wait("snapshot", json!({"id":id}), |v| {
        v["worker_questions"][0]["task_id"] == "a"
            && v["turns"].as_array().unwrap().len() == 1
            && f.launches(".gemini") == 1
    });
    let g = &s["worker_questions"][0];
    assert!(s["gate"].is_null());
    assert_eq!(g["questions"][0]["type"], "single");
    let p = json!({"id":id,"task_id":"a","turn_id":g["turn_id"],"request_id":g["request_id"],"key":"answer-private","answers":[{"id":"method","selected":["one"]}]});
    for (field, bad) in [
        ("task_id", json!("b")),
        ("turn_id", json!(987)),
        ("request_id", json!("expired")),
        ("answers", json!([])),
    ] {
        let mut other = p.clone();
        other[field] = bad;
        assert!(f.try_rpc("worker_answer", other).is_err());
    }
    let task = json!({"id":id,"task_id":"a","turn_id":g["turn_id"]});
    f.rpc("pause_task", task.clone());
    assert!(f.try_rpc("worker_answer", p.clone()).is_err());
    f.rpc("resume_task", task);
    f.db().execute_batch("CREATE TRIGGER block_answer BEFORE INSERT ON events WHEN NEW.kind='worker_answer' BEGIN SELECT RAISE(ABORT,'blocked answer'); END;").unwrap();
    assert!(f.try_rpc("worker_answer", p.clone()).is_err());
    assert_eq!(f.get("snapshot", id)["worker_questions"][0], *g);
    assert_eq!(f.launches(".claude"), 1);
    f.db().execute_batch("DROP TRIGGER block_answer").unwrap();
    assert_eq!(f.rpc("worker_answer", p.clone())["replayed"], false);
    assert_eq!(f.rpc("worker_answer", p.clone())["replayed"], true);
    let mut wrong = p.clone();
    wrong["answers"][0]["selected"] = json!(["two"]);
    assert!(f.try_rpc("worker_answer", wrong).is_err());
    f.status(id, "awaiting_human");
    assert_eq!(f.launches(".claude"), 2);
    let log = f.cli(&["worker-dialogue", &id.to_string(), "a"]);
    assert_eq!(log["items"].as_array().unwrap().len(), 3);
    assert!(log.to_string().contains("private-method"));
    for view in [
        f.get("timeline", id),
        f.get("handoff", id),
        f.get("agents", id),
    ] {
        assert!(!view.to_string().contains("private-method"));
    }
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("worker_answer", p)["replayed"], true);
    assert_eq!(f.get("worker_dialogue", id)["items"], log["items"]);
}

#[test]
fn worker_dialogue_lead_quote_requires_valid_evidence_and_peer_confirmation() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for mode in ["peer", "invalid", "veto", "both"] {
        let mut job = f.job(mode, &format!("dialogue-{mode} Use one unit"));
        job["worker_questions"] = json!(true);
        let id = f.start(job);
        f.approve(id);
        if mode == "peer" {
            f.status(id, "awaiting_human");
            let h = f.get("worker_dialogue", id);
            assert_eq!(h["items"][1]["kind"], "worker_peer_checked");
            assert_eq!(h["items"][2]["kind"], "worker_lead_answer");
            assert_eq!(f.launches(".gemini"), 2);
        } else {
            let n = if mode == "both" { 2 } else { 1 };
            let s = f.wait("snapshot", json!({"id":id}), |v| {
                v["worker_questions"]
                    .as_array()
                    .is_some_and(|a| a.len() == n)
            });
            let g = &s["worker_questions"][0];
            if mode == "both" {
                f.interrupt();
                f.launch().unwrap();
                f.status(id, "interrupted");
                assert_eq!(f.get("recovery_status", id)["state"], "retry_required");
            } else {
                if mode == "veto" {
                    assert_eq!(f.get("worker_dialogue", id)["items"][1]["confirmed"], false);
                }
                f.cancel(id);
            }
            assert!(f.try_rpc("worker_answer",json!({"id":id,"task_id":"a","turn_id":g["turn_id"],"request_id":g["request_id"],"key":"late","answers":[{"id":"method","text":"x"}]})).is_err());
            assert!(
                f.get("snapshot", id)["worker_questions"]
                    .as_array()
                    .is_none_or(Vec::is_empty)
            );
        }
    }
}

#[path = "e2e/execution.rs"]
mod execution;

#[path = "e2e/readiness.rs"]
mod readiness;

#[path = "e2e/worker_isolation.rs"]
mod worker_isolation;

#[path = "e2e/worker_providers.rs"]
mod worker_providers;

#[path = "e2e/worker_budget.rs"]
mod worker_budget;

#[path = "e2e/worker_merge.rs"]
mod worker_merge;

#[path = "e2e/worker_large.rs"]
mod worker_large;

#[path = "e2e/worker_contract.rs"]
mod worker_contract;

#[path = "e2e/worker_readiness.rs"]
mod worker_readiness;

#[path = "e2e/cli_catalog.rs"]
mod cli_catalog;

#[path = "e2e/control_lanes.rs"]
mod control_lanes;

#[path = "e2e/autonomy.rs"]
mod autonomy;
#[path = "e2e/project_read.rs"]
mod project_read;
