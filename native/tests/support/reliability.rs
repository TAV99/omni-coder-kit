//! Crash and write-failure checks against an isolated service with P15 doubles.
use super::{Fixture, count};
use rusqlite::Connection;
use serde_json::json;
use std::{
    fs, thread,
    time::{Duration, Instant},
};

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
    assert!(f.try_rpc("start", job).is_err());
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
