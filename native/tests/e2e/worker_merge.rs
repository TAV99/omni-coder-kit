//! Offline W7 service lifecycle and exact-byte delivery checks.
use super::*;

fn job(f: &Fixture, key: &str) -> Value {
    let mut j = f.job(key, key);
    j["execution_policy"] = json!({"workspace":"isolated","worker_context":"task","worker_artifacts":true,
        "worker_tools":{"versions":{"claude":"offline 1.0","agy":"offline 1.0"},"max_calls":4,"timeout_seconds":10}});
    j
}

fn big(f: &Fixture) {
    for name in ["a", "b"] {
        fs::write(
            f.home.join(format!("project/{name}.js")),
            format!(
                "// BASE_{}\n//PRIVATE_PADDING{}\n",
                name.to_uppercase(),
                "đ".repeat(110000)
            ),
        )
        .unwrap();
    }
}

#[test]
fn worker_merge_large_private_receipts_bind_human_decision_and_base() {
    let mut f = Fixture::new();
    big(&f);
    f.launch().unwrap();
    let id = f.start(job(&f, "w5-w7-large"));
    f.approve(id);
    let run = f.status(id, "awaiting_human");
    assert!(!run.to_string().contains("PRIVATE_PADDING"));
    let events = f.events(id);
    let mut receipts = 0;
    for event in &events {
        let msg = event["message"].as_str().unwrap();
        assert!(msg.len() <= 65536 && !msg.contains("PRIVATE_PADDING"));
        if matches!(event["kind"].as_str(), Some("proposal" | "task_completed")) {
            let v: Value = serde_json::from_str(msg).unwrap();
            assert_eq!(v["artifact"]["sha256"].as_str().unwrap().len(), 64);
            assert!(v["artifact"]["bytes"].as_u64().unwrap() > 200000);
            receipts += 1;
        }
    }
    assert_eq!(receipts, 4);
    let changes = f.get("changes", id);
    let args = json!({"id":id,"digest":changes["digest"]});
    assert!(f.try_rpc("export_patch", args.clone()).is_err());
    f.rpc(
        "decide_candidate",
        json!({"id":id,"digest":changes["digest"],"accept":true}),
    );
    assert!(
        f.rpc("export_patch", args.clone())["patch"]
            .as_str()
            .unwrap()
            .contains("module.exports=1;")
    );
    let path = f.home.join("project/a.js");
    let before = fs::read(&path).unwrap();
    fs::write(&path, "changed").unwrap();
    let stale = f.try_rpc("export_patch", args.clone());
    fs::write(path, before).unwrap();
    assert!(stale.is_err());
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("changes", id), changes);
    f.db().execute("UPDATE worker_artifacts SET payload=x'00' WHERE seq=(SELECT min(seq) FROM worker_artifacts)",[]).unwrap();
    assert!(f.try_rpc("export_patch", args).is_err());
}

fn shared() -> Fixture {
    let mut f = Fixture::new();
    for a in &mut f.team[1..=2] {
        a.scope = "a.js".into();
        a.shared_files = vec!["a.js".into()];
    }
    fs::write(
        f.home.join("project/a.js"),
        format!(
            "module.exports=0+0;\n//PRIVATE_PADDING{}\n",
            "z".repeat(100000)
        ),
    )
    .unwrap();
    fs::write(
        f.home.join("project/test.js"),
        "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js'),3));",
    )
    .unwrap();
    f.launch().unwrap();
    f
}

#[test]
fn worker_merge_denies_resolution_outside_conflict_or_discarding_a_version() {
    let f = shared();
    for key in ["w7-shared-conflict-outside", "w7-shared-conflict-discard"] {
        let id = f.start(job(&f, key));
        f.approve(id);
        let run = f.status(id, "failed");
        assert_eq!(run["error_code"], "worker_tool_denied", "{key} {run}");
        let events = f.events(id);
        assert_eq!(count(&events, "conflict_detected"), 1);
        assert_eq!(count(&events, "task_completed"), 1);
        assert_eq!(count(&events, "file_merged"), 0);
        assert_eq!(count(&events, "review_approved"), 0);
        assert_eq!(f.changed_projects(), 0);
    }
}

#[test]
fn worker_merge_policy_requires_worker_tools_and_legacy_keeps_source_limit() {
    let mut f = Fixture::new();
    big(&f);
    f.launch().unwrap();
    let mut invalid = job(&f, "invalid");
    invalid["execution_policy"]
        .as_object_mut()
        .unwrap()
        .remove("worker_tools");
    let error = f.try_rpc("start", invalid).unwrap_err();
    assert!(
        error
            .to_string()
            .contains("Private artifacts require worker tools"),
        "{error}"
    );
    let mut legacy = job(&f, "w5-legacy");
    legacy["execution_policy"]
        .as_object_mut()
        .unwrap()
        .remove("worker_artifacts");
    let id = f.start(legacy);
    f.status(id, "failed");
    assert_eq!(count(&f.events(id), "turn_started"), 0);
}

#[test]
fn worker_merge_shared_byte_offsets_are_independent_of_order_and_conflicts_are_reviewed() {
    let f = shared();
    let mut digests = vec![];
    for key in ["w7-shared", "w7-shared-reverse", "w7-shared-conflict"] {
        let id = f.start(job(&f, key));
        f.approve(id);
        f.status(id, "awaiting_human");
        let events = f.events(id);
        assert_eq!(
            count(&events, "conflict_detected"),
            usize::from(key.ends_with("conflict"))
        );
        assert_eq!(count(&events, "file_merged"), 1);
        assert_eq!(count(&events, "task_completed"), 2);
        assert_eq!(count(&events, "tests_passed"), 1);
        assert_eq!(count(&events, "review_approved"), 1);
        let changes = f.get("changes", id);
        let proof = f.rpc("evidence", json!({"id":id,"digest":changes["digest"]}));
        digests.push(proof["evidence"]["digest"].as_str().unwrap().to_string());
    }
    assert_eq!(digests[0], digests[1]);
    assert_ne!(digests[0], digests[2]);
}

fn crash(f: &mut Fixture, goal: &str, at: &str) -> i64 {
    let id = f.start(job(f, goal));
    f.approve(id);
    let db = f.db();
    f.wait("run", json!({"id":id}), |_| {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND kind=?2)",
            rusqlite::params![id, at],
            |r| r.get::<_, bool>(0),
        )
        .unwrap()
    });
    drop(db);
    f.interrupt();
    id
}

fn resume(f: &mut Fixture, id: i64, expected: Value) {
    f.launch().unwrap();
    let status = f.get("recovery_status", id);
    assert_eq!(status["state"], "available");
    assert_eq!(status["checkpoint_tasks"], expected);
    let request = json!({"id":id,"key":format!("resume-{id}")});
    let child = f.rpc("recover", request.clone())["id"].as_i64().unwrap();
    assert_eq!(f.rpc("recover", request)["id"], child);
    assert_eq!(
        f.gate(child, "plan")["execution_policy"]["worker_artifacts"],
        true
    );
    assert_eq!(count(&f.events(child), "task_completed"), 0);
    f.approve(child);
    f.status(child, "awaiting_human");
    let events = f.events(child);
    assert_eq!(count(&events, "task_completed"), 2);
    assert_eq!(
        count(&events, "task_reused"),
        expected.as_array().unwrap().len()
    );
    assert_eq!(count(&events, "tests_passed"), 1);
    assert_eq!(count(&events, "review_approved"), 1);
    assert_eq!(f.get("ship", child)["state"], "pending_decision");
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn worker_merge_crashes_on_both_sides_of_publication_never_inherit_decisions() {
    let mut f = Fixture::new();
    big(&f);
    f.launch().unwrap();
    let id = crash(&mut f, "w5-w7-before", "turn_started");
    resume(&mut f, id, json!([]));
    let id = crash(&mut f, "w5-w7-hold", "tests_passed");
    resume(&mut f, id, json!(["a", "b"]));
}

#[test]
fn worker_merge_discards_bad_receipts_and_transitive_dependents_only() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    for case in ["missing", "hash", "dep"] {
        let goal = format!("w5-w7-hold-{case}");
        let id = crash(
            &mut f,
            if case == "dep" { "w5-w7-dep" } else { &goal },
            "tests_passed",
        );
        let db = f.db();
        let seq:i64=db.query_row("SELECT seq FROM events WHERE run_id=?1 AND kind='task_completed' AND json_extract(message,'$.id')='a'",[id],|r|r.get(0)).unwrap();
        if case == "hash" {
            db.execute("UPDATE events SET message=json_set(message,'$.artifact.sha256','tampered') WHERE seq=?1",[seq]).unwrap();
        } else {
            db.execute("DELETE FROM worker_artifacts WHERE seq=?1", [seq])
                .unwrap();
        }
        drop(db);
        resume(
            &mut f,
            id,
            if case == "dep" {
                json!([])
            } else {
                json!(["b"])
            },
        );
    }
}

#[test]
fn worker_merge_rolls_back_partial_publication_and_collects_only_orphans() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let db = f.db();
    db.execute_batch("CREATE TRIGGER no_body BEFORE INSERT ON worker_artifacts BEGIN SELECT RAISE(ABORT,'offline fault'); END;").unwrap();
    let id = f.start(job(&f, "w5-w7-abort"));
    f.approve(id);
    f.status(id, "failed");
    assert_eq!(count(&f.events(id), "task_completed"), 0);
    assert_eq!(
        db.query_row("SELECT count(*) FROM worker_artifacts", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    db.execute_batch("DROP TRIGGER no_body;").unwrap();
    let legacy = f.start(f.job("legacy", "sum"));
    f.approve(legacy);
    f.status(legacy, "awaiting_human");
    let before = f.get("changes", legacy);
    f.interrupt();
    db.execute_batch("DROP TABLE worker_artifacts;").unwrap();
    f.launch().unwrap();
    assert_eq!(f.get("changes", legacy), before);
    let live = f.start(job(&f, "w5-w7-gc"));
    f.approve(live);
    f.status(live, "awaiting_human");
    let changes = f.get("changes", live);
    f.interrupt();
    db.execute_batch(
        "PRAGMA foreign_keys=OFF; INSERT INTO worker_artifacts VALUES(-1,'orphan',x'ff');",
    )
    .unwrap();
    f.launch().unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM worker_artifacts", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        4
    );
    assert_eq!(f.get("changes", live), changes);
    assert_eq!(f.get("changes", legacy), before);
}

#[test]
fn private_wave_rewinds_only_to_verified_outputs_in_a_new_child() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    let mut j = job(&f, "w5-w7-hold");
    j["execution_policy"]["max_parallel"] = json!(1);
    let id = f.start(j);
    f.approve(id);
    let db = f.db();
    f.wait("run", json!({"id":id}), |_| {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND kind='tests_passed')",
            [id],
            |r| r.get::<_, bool>(0),
        )
        .unwrap()
    });
    drop(db);
    f.interrupt();
    f.launch_workers(false).unwrap();
    let status = f.get("recovery_status", id);
    assert_eq!(status["waves"].as_array().unwrap().len(), 2);
    let point = &status["waves"][0];
    let mut req = json!({"id":id,"key":"rewind-one","wave":point});
    req["wave"]["digest"] = json!("forged");
    assert!(f.try_rpc("recover", req.clone()).is_err());
    req["wave"] = point.clone();
    let child = f.rpc("recover", req.clone())["id"].as_i64().unwrap();
    assert_eq!(f.rpc("recover", req)["id"], child);
    f.approve(child);
    f.status(child, "awaiting_human");
    let events = f.events(child);
    assert_eq!(count(&events, "task_reused"), 1);
    assert_eq!(count(&events, "tests_passed"), 1);
    assert_eq!(count(&events, "review_approved"), 1);
    assert_eq!(f.get("ship", child)["state"], "pending_decision");
    assert_eq!(f.changed_projects(), 0);
}
