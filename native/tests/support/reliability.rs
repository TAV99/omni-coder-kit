//! Crash and write-failure checks against an isolated service with P15 doubles.
use super::{Fixture, count};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::{
    fs, thread,
    time::{Duration, Instant},
};

// The regular CLI deliberately returns just the human-readable message.
fn rejected_start(f: &Fixture, job: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    f.preflight().unwrap();
    let mut socket =
        std::os::unix::net::UnixStream::connect(f.home.join("state/core.sock")).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    writeln!(
        socket,
        "{}",
        json!({"jsonrpc":"2.0","id":7,"method":"v1.start","params":job})
    )
    .unwrap();
    let line = BufReader::new(socket).lines().next().unwrap().unwrap();
    let response: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(response["id"], 7);
    assert_eq!(response["error"]["code"], -32000);
    assert_eq!(response["error"]["message"], "Service is busy");
    response
}

#[test]
fn ordinary_capacity_refusal_does_not_request_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut runs = vec![];
    for n in 0..4 {
        let path = f.home.join(format!("project-{n}"));
        fs::create_dir(&path).unwrap();
        for file in ["a.js", "b.js", "test.js"] {
            fs::copy(f.home.join("project").join(file), path.join(file)).unwrap();
        }
        let mut job = f.job(&format!("busy-{n}"), "sum");
        job["project"] = json!(path);
        let id = f.start(job);
        f.gate(id, "plan");
        runs.push(id);
    }
    let response = rejected_start(&f, f.job("overflow", "sum"));
    assert_eq!(response["error"]["data"]["reason"], "service_busy");
    assert!(f.health().get("restart_required").is_none());
    for id in runs {
        f.cancel(id);
        assert!(f.get("run", id).get("error_code").is_none());
    }
}

fn waiting() -> (Fixture, i64, Connection) {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let id = f.start(f.job("first", "sum"));
    f.gate(id, "plan");
    let db = Connection::open(f.home.join("state/core.sqlite3")).unwrap();
    (f, id, db)
}

#[test]
fn crash_reaps_worker_and_its_scratch_before_restart() {
    let mut f = Fixture::new();
    f.team[2].provider = "claude".into();
    f.launch().unwrap();
    let id = f.start(f.job("slow", "p10-steer"));
    f.approve(id);
    f.wait("health", json!({}), |_| f.launches(".claude") > 0);
    thread::sleep(Duration::from_millis(80));
    let start = Instant::now();
    f.interrupt();
    assert!(
        start.elapsed() < Duration::from_secs(1),
        "worker survived its owner"
    );
    let tmp = f.home.join("tmp");
    while fs::read_dir(&tmp).unwrap().any(|e| {
        e.unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with("omni-")
    }) {
        assert!(start.elapsed() < Duration::from_secs(1), "scratch leaked");
        thread::sleep(Duration::from_millis(20));
    }
    f.launch().unwrap();
    f.status(id, "interrupted");
}

#[test]
fn terminal_write_retries_without_duplicate_events() {
    let (f, id, db) = waiting();
    db.execute_batch(
        "CREATE TRIGGER reject BEFORE INSERT ON events WHEN NEW.kind='cancelled'
        BEGIN SELECT RAISE(ABORT,'temporary fault'); END;",
    )
    .unwrap();
    f.get("cancel", id);
    thread::sleep(Duration::from_millis(160));
    let running = f.rpc("health", json!({}))["running"].clone();
    db.execute_batch("DROP TRIGGER reject").unwrap();
    assert_eq!(running, 1);
    f.status(id, "cancelled");
    assert_eq!(count(&f.events(id), "cancelled"), 1);
    f.cancel(f.start(f.job("other", "sum")));
}

#[test]
fn failed_terminal_transition_releases_project_safely() {
    let (f, id, db) = waiting();
    db.execute_batch(
        "CREATE TRIGGER reject BEFORE UPDATE OF status ON runs WHEN NEW.status='cancelled'
        BEGIN SELECT RAISE(ABORT,'persistent fault'); END;",
    )
    .unwrap();
    f.get("cancel", id);
    f.wait("health", json!({}), |h| h["running"] == 0);
    db.execute_batch("DROP TRIGGER reject").unwrap();
    assert_eq!(f.get("run", id)["status"], "interrupted");
    assert_eq!(
        f.get("snapshot", id)["run"]["error_code"],
        "settlement_failed"
    );
    assert_eq!(count(&f.events(id), "interrupted"), 1);
    assert_eq!(count(&f.events(id), "cancelled"), 0);
    f.cancel(f.start(f.job("other", "sum")));
}

#[test]
fn health_does_not_queue_behind_a_writer() {
    let (f, id, db) = waiting();
    db.execute_batch("BEGIN IMMEDIATE").unwrap();
    thread::scope(|s| {
        let writer = s.spawn(|| f.get("cancel", id));
        thread::sleep(Duration::from_millis(75));
        let readers = (0..3)
            .map(|_| s.spawn(|| f.rpc("health", json!({}))))
            .collect::<Vec<_>>();
        thread::sleep(Duration::from_millis(300));
        let responsive = readers.iter().all(|r| r.is_finished()) && !writer.is_finished();
        db.execute_batch("ROLLBACK").unwrap();
        writer.join().unwrap();
        for r in readers {
            assert_eq!(r.join().unwrap()["running"], 1);
        }
        assert!(responsive, "health waited on SQLite");
    });
    f.status(id, "cancelled");
}

#[test]
fn unwritable_journal_reports_restart_and_recovers_once() {
    let (mut f, id, db) = waiting();
    db.execute_batch("CREATE TRIGGER reject BEFORE UPDATE OF status ON runs WHEN NEW.status IN ('cancelled','interrupted')
        BEGIN SELECT RAISE(ABORT,'blocked journal'); END;").unwrap();
    f.get("cancel", id);
    let h = f.wait("health", json!({}), |h| h["running"] == 0);
    assert_eq!(h["restart_required"], true);
    db.execute_batch("DROP TRIGGER reject").unwrap();
    drop(db);
    let mut job = f.job("different", "sum");
    job["project"] = json!(f.second_project());
    assert_eq!(
        f.rpc("start", f.job("first", "sum")),
        json!({"id":id,"replayed":true})
    );
    let response = rejected_start(&f, job);
    assert_eq!(response["error"]["data"]["reason"], "restart_required");
    f.interrupt();
    f.launch().unwrap();
    assert!(f.health().get("restart_required").is_none());
    f.status(id, "interrupted");
    assert_eq!(count(&f.events(id), "interrupted"), 1);
}

#[test]
fn settling_keeps_the_slot_but_cannot_accept_mutations() {
    let (f, id, db) = waiting();
    db.execute_batch(
        "CREATE TRIGGER reject BEFORE UPDATE OF status ON runs WHEN NEW.status='awaiting_human'
        BEGIN SELECT RAISE(ABORT,'temporary fault'); END;",
    )
    .unwrap();
    f.approve(id);
    f.wait("run", json!({"id":id}), |v| v["phase"] == "accept");
    thread::sleep(Duration::from_millis(150));
    assert_eq!(f.rpc("health", json!({}))["running"], 1);
    assert!(f.try_rpc("stop", json!({})).is_err());
    let policy = json!({"id":id,"key":"too-late","max_wait_seconds":1});
    assert!(f.try_rpc("set_quota_policy", policy).is_err());
    assert!(f.try_rpc("cancel", json!({"id":id})).is_err());
    db.execute_batch("DROP TRIGGER reject").unwrap();
    f.status(id, "awaiting_human");
    let events = f.events(id);
    assert_eq!(count(&events, "quota_policy_changed"), 0);
    assert_eq!(count(&events, "awaiting_human"), 1);
    assert_eq!(count(&events, "review_approved"), 1);
}

#[test]
fn multiple_choice_is_canonical_and_replayable_after_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("multiple", "p08-multiple");
    job["interactive_questions"] = json!(true);
    let id = f.start(job);
    let first = f.wait("snapshot", json!({"id":id}), |v| !v["gate"].is_null());
    let gate = &first["gate"];
    assert_eq!(gate["kind"], "clarification");
    assert_eq!(gate["questions"][0]["type"], "multiple");
    let answer = |choices: Value| {
        json!({
            "id":id,"question_id":gate["question_id"],"version":gate["version"],"key":"multi",
            "answers":[{"id":"methods","selected":choices}]
        })
    };
    for invalid in [json!([]), json!(["apple", "apple"]), json!(["unknown"])] {
        assert!(f.try_rpc("answer_questions", answer(invalid)).is_err());
    }
    assert_eq!(f.get("snapshot", id)["gate"], *gate);
    let valid = answer(json!(["apple", "email"]));
    f.replay("answer_questions", valid.clone());
    f.gate(id, "plan");
    let saved = f.get("questions", id);
    assert_eq!(
        saved["groups"][0]["answers"][0]["selected"],
        json!(["email", "apple"])
    );
    assert_eq!(count(&f.events(id), "task_started"), 0);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("answer_questions", valid)["replayed"], true);
    assert_eq!(count(&f.events(id), "question_answered"), 1);
    assert_eq!(f.get("run", id)["error_code"], "service_interrupted");
}

#[test]
fn quota_without_a_replacement_has_a_stable_run_code() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("exhausted", "sum");
    job["team"][2]["fallback_workers"] = json!([]);
    let id = f.start(job);
    f.approve(id);
    let run = f.status(id, "failed");
    assert!(
        run["error"]
            .as_str()
            .unwrap()
            .contains("No authorized CLI worker")
    );
    assert_eq!(run["error_code"], "quota_exhausted");
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("snapshot", id)["run"], run);
}

#[test]
fn revoked_sign_in_preserves_sibling_without_replanning() {
    let mut f = Fixture::new();
    f.team[2].provider = "claude".into();
    f.launch().unwrap();
    let id = f.start(f.job("revoked", "p15-auth"));
    f.approve(id);
    let run = f.wait("run", json!({"id":id}), |v| v["status"] != "running");
    assert_eq!(run["status"], "failed");
    assert_eq!(run["error_code"], "auth_required", "{}", run["error"]);
    assert_eq!(f.get("snapshot", id)["run"], run);
    assert_eq!(f.get("graph", id)["tasks"][0]["status"], "completed");
    assert_eq!(f.get("graph", id)["retries_remaining"], 2);
    assert_eq!(count(&f.events(id), "replan_requested"), 0);
    assert_eq!(f.launches(".claude"), 2);
}
