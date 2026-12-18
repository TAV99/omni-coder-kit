//! Measure actual calls to offline CLI doubles, including agy's JSON envelope.
use super::*;

fn fixture() -> Fixture {
    let mut f = Fixture::new();
    for name in ["a", "b"] {
        let page = "đ\"\\é".repeat(510);
        let text = format!(
            "// BASE_{}\n//PAGE_ONE_001{page}PAGE_TWO_002{page}",
            name.to_uppercase()
        );
        assert_eq!(text.len(), 12 + 2 * 3072);
        fs::write(f.home.join(format!("project/{name}.js")), text).unwrap();
    }
    f.launch().unwrap();
    f
}

fn job(f: &Fixture, key: &str, goal: &str, limit: u64) -> Value {
    let mut j = f.job(key, goal);
    j["execution_policy"] = json!({"worker_context":"task","workspace":"isolated",
        "max_worker_bytes":limit,
        "worker_tools":{"versions":{"claude":"offline 1.0","agy":"offline 1.0"},
        "max_calls":6,"timeout_seconds":10}});
    j
}

fn run(f: &Fixture, key: &str, goal: &str, limit: u64) -> i64 {
    let id = f.start(job(f, key, goal, limit));
    f.approve(id);
    id
}

fn rows<'a>(report: &'a Value, task: &str) -> Vec<&'a Value> {
    report["attempts"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["task_id"] == task)
        .collect()
}

fn checked(f: &Fixture, id: i64, limit: u64) -> Value {
    f.status(id, "awaiting_human");
    let report = f.get("execution_report", id);
    for task in ["a", "b"] {
        let attempts = rows(&report, task);
        for r in &attempts {
            assert!(r["serialized_bytes"].as_u64().unwrap() <= limit);
            assert!(r["input_bytes"].as_u64().unwrap() <= limit);
        }
        for field in ["input_bytes", "serialized_bytes", "removed_context_bytes"] {
            let sum = attempts
                .iter()
                .map(|r| r[field].as_u64().unwrap())
                .sum::<u64>();
            assert_eq!(report["by_task"][task][field], sum);
        }
    }
    for private in ["PAGE_ONE", "PAGE_TWO", "a.js", "b.js", "đ", "BASE_A"] {
        assert!(!report.to_string().contains(private));
    }
    assert_eq!(f.changed_projects(), 0);
    report
}

#[test]
fn worker_budget_compacts_by_transport_and_rereads_without_new_permissions() {
    let mut f = fixture();
    let goal = "w5-w6";
    let full = checked(&f, run(&f, "full", goal, 65536), 65536);
    let agy = rows(&full, "b");
    assert!(agy[2]["serialized_bytes"].as_u64() > agy[2]["input_bytes"].as_u64());
    let limit = agy[2]["serialized_bytes"].as_u64().unwrap() + 1300;
    let id = run(&f, "small", goal, limit);
    let small = checked(&f, id, limit);
    for task in ["a", "b"] {
        let raw = rows(&full, task);
        let compact = rows(&small, task);
        assert_eq!(compact.len(), 6);
        let sent = |report: &Value| {
            report["by_task"][task]["serialized_bytes"]
                .as_u64()
                .unwrap()
        };
        assert!(sent(&small) < sent(&full));
        println!(
            "W6 {} limit={limit} serialized_bytes={} compacted_bytes={}",
            compact[0]["provider"],
            sent(&full),
            sent(&small)
        );
        assert!(raw.iter().all(|r| r.get("compaction").is_none()));
        for (before, after) in raw.iter().zip(&compact) {
            if before["serialized_bytes"].as_u64().unwrap() <= limit {
                assert_eq!(before["input_bytes"], after["input_bytes"]);
                assert!(after.get("compaction").is_none());
            } else {
                let changes = &after["compaction"];
                assert_eq!(changes["original_input_bytes"], before["input_bytes"]);
                assert_eq!(
                    changes["original_serialized_bytes"],
                    before["serialized_bytes"]
                );
                assert_eq!(
                    after["removed_context_bytes"].as_u64().unwrap(),
                    before["input_bytes"].as_u64().unwrap()
                        - after["input_bytes"].as_u64().unwrap()
                );
            }
        }
    }
    let switched = rows(&small, "b");
    assert_eq!(
        switched[3]["compaction"]["omitted_ranges"],
        json!([{"operation":2,"offset":12,"bytes":3072}])
    );
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("execution_report", id), small);
}

#[test]
fn worker_budget_preserves_the_latest_anchor_or_blocks_before_cli() {
    let f = fixture();
    let goal = "w5-w6";
    let full = checked(&f, run(&f, "reference", goal, 65536), 65536);
    let limit = rows(&full, "b")[2]["serialized_bytes"].as_u64().unwrap() - 1;
    let id = run(&f, "blocked", goal, limit);
    assert_eq!(f.status(id, "failed")["error_code"], "worker_context_limit");
    let report = f.get("execution_report", id);
    let attempts = rows(&report, "b");
    assert_eq!(attempts.len(), 3);
    assert_eq!(attempts[2]["status"], "blocked");
    assert_eq!(attempts[2]["serialized_bytes"], limit + 1);
    assert_eq!(report["by_task"]["b"]["calls"], 2);
    assert_eq!(report["by_task"]["b"]["blocked"], 1);
    let events = f.events(id);
    assert_eq!(count(&events, "quota_retry_claimed"), 0);
    assert_eq!(count(&events, "replan_requested"), 0);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn worker_budget_rebuilds_after_quota_switch_with_dependency_intact() {
    let f = fixture();
    let limit = 10000;
    let id = run(&f, "replace", "w5-replace-w6", limit);
    let report = checked(&f, id, limit);
    let attempts = rows(&report, "b");
    assert_eq!(rows(&report, "a").len(), 6);
    assert_eq!(attempts.len(), 8);
    assert_eq!(attempts[1]["provider"], "agy");
    assert_eq!(attempts[1]["status"], "error");
    assert!(attempts[2..].iter().all(|r| r["provider"] == "claude"));
    assert!(attempts[2..].iter().any(|r| r.get("compaction").is_some()));
    assert_eq!(count(&f.events(id), "replan_requested"), 1);
}

#[test]
fn worker_budget_keeps_the_answer_when_resuming_a_compacted_turn() {
    let f = fixture();
    let mut j = job(&f, "question", "w5-w6-question", 10000);
    j["worker_questions"] = json!(true);
    let id = f.start(j);
    f.approve(id);
    let s = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"][0]["task_id"] == "a"
    });
    let q = &s["worker_questions"][0];
    f.replay("worker_answer",json!({"id":id,"task_id":"a","turn_id":q["turn_id"],
        "request_id":q["request_id"],"key":"answer","answers":[{"id":"method","selected":["two"]}]}));
    let report = checked(&f, id, 10000);
    let a = rows(&report, "a");
    assert_eq!(a.len(), 6);
    assert!(
        a[3..]
            .iter()
            .all(|r| r["compaction"].is_object() && r["turn_id"] == q["turn_id"])
    );
    assert_eq!(count(&f.events(id), "worker_answer"), 1);
}

#[test]
fn worker_budget_reports_a_blocked_compaction_without_charging_for_it() {
    let mut f = fixture();
    let id = run(&f, "blocked", "w5-w6-block", 10000);
    assert_eq!(f.status(id, "failed")["error_code"], "worker_context_limit");
    let report = f.get("execution_report", id);
    for task in ["a", "b"] {
        let attempts = rows(&report, task);
        assert_eq!(attempts.len(), 4);
        let last = attempts[3];
        assert_eq!(last["status"], "blocked");
        assert!(last["serialized_bytes"].as_u64().unwrap() > 10000);
        assert_eq!(
            last["compaction"]["omitted_ranges"],
            json!([{"operation":2,"offset":12,"bytes":3072}])
        );
        assert_eq!(report["by_task"][task]["removed_context_bytes"], 0);
        assert_eq!(report["by_task"][task]["calls"], 3);
        assert_eq!(report["by_task"][task]["blocked"], 1);
    }
    assert_eq!(count(&f.events(id), "replan_requested"), 0);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.get("execution_report", id), report);
}
