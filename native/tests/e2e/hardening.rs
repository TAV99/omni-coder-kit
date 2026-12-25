//! Bounded offline probes for the Lead reliability runner.
use super::*;
use std::{process::Command, sync::Barrier, thread, time::Instant};

fn calls(f: &Fixture) -> usize {
    [".codex", ".claude", ".gemini"]
        .map(|p| f.launches(p))
        .iter()
        .sum()
}

// Only emit scalar measurements after the daemon, doubles and test directory are gone.
fn finish(mut f: Fixture, case: &str, metrics: Value) {
    let pid = f.health()["pid"].as_u64().unwrap();
    let ps = Command::new("/bin/ps")
        .args(["-o", "rss=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    assert!(ps.status.success());
    let rss = std::str::from_utf8(&ps.stdout)
        .unwrap()
        .trim()
        .parse::<u64>()
        .unwrap();
    let bytes = |name| fs::metadata(f.home.join("state").join(name)).unwrap().len();
    let db_bytes = bytes("core.sqlite3");
    let wal_bytes = bytes("core.sqlite3-wal");
    f.interrupt();
    let db = f.db();
    assert_eq!(
        db.query_row("PRAGMA integrity_check", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "ok"
    );
    assert!(
        !db.prepare("PRAGMA foreign_key_check")
            .unwrap()
            .exists([])
            .unwrap()
    );
    drop(db);
    let launches = calls(&f);
    let home = f.home.clone();
    drop(f);
    assert!(!home.exists());
    println!(
        "OMNI_HARDENING {}",
        json!({
            "case":case,"rss_kib":rss,"db_bytes":db_bytes,"wal_bytes":wal_bytes,
            "cli_calls":launches,"cleanup":true,"metrics":metrics
        })
    );
}

fn percentiles(values: Vec<u64>) -> Value {
    assert_eq!(values.len(), 21);
    nearest_rank(values)
}

fn nearest_rank(mut values: Vec<u64>) -> Value {
    assert!(!values.is_empty());
    values.sort_unstable();
    let at = |p: usize| values[(p * values.len()).div_ceil(100) - 1];
    json!({"p50_us":at(50),"p95_us":at(95)})
}

#[test]
#[ignore = "long transcript and concurrent IPC profile"]
fn a_long_transcripts() {
    for size in [200, 2000] {
        let mut f = Fixture::new();
        f.launch().unwrap();
        let t = open(&f, "long");
        let other = open(&f, "other");
        let project = f.home.join("project");
        let mut db = f.db();
        let tx = db.transaction().unwrap();
        let body = "Dữ liệu thử nghiệm. ".repeat(64);
        for i in 1..=size {
            let suffix = if i == 1 { "Điều phối API" } else { "" };
            tx.prepare_cached("INSERT INTO discovery_steps(thread,version,op,key_hash,request_hash,input,output,state)
                 VALUES (?1,?2,'discovery_send',?2,'synthetic',json_object('text',?3),json_object('reply','ready'),'done')")
                 .unwrap().execute((t,i,format!("{body}{suffix}"))).unwrap();
        }
        tx.execute("UPDATE discovery_threads SET revision=?2, snapshot=json_object('has_chat',json('true')) WHERE id=?1",(t,size)).unwrap();
        tx.commit().unwrap();
        let search = |q: &str| f.rpc("discovery_list", json!({"project":project,"query":q}));
        let expected = search("Điều phối api");
        assert_eq!(expected.as_array().unwrap().len(), 1);
        assert_eq!(expected[0]["thread"], t);
        assert!(!expected.to_string().contains("Điều phối"));
        assert_eq!(search("điều phối api"), expected);
        assert_eq!(search("ĐIỀU PHỐI API"), expected);
        assert_eq!(search("dieu phoi api"), json!([]));
        let mut serial = vec![];
        let mut misses = vec![];
        let mut reads = vec![];
        let mut writes = vec![];
        let bound = f.rpc("thread_timeline", json!({"thread":t}))["through"].clone();
        let mut after = 0;
        let mut seen = 0;
        // Each iteration races one search and two independent writers. The
        // original cursor must stay fixed even when its thread is renamed.
        for i in 0..21 {
            let start = Instant::now();
            assert_eq!(search("Điều phối api")[0]["thread"], t);
            serial.push(start.elapsed().as_micros() as u64);
            let start = Instant::now();
            assert_eq!(search("no-match-in-this-library"), json!([]));
            misses.push(start.elapsed().as_micros() as u64);
            let ready = Barrier::new(3);
            let rename = |id, version| {
                ready.wait();
                let start = Instant::now();
                f.rpc("thread_rename",json!({"thread":id,"version":version,"key":format!("rename-{i}"),"title":format!("Title {i}")}));
                start.elapsed().as_micros() as u64
            };
            thread::scope(|s| {
                let one = s.spawn(|| rename(t, size + i));
                let two = s.spawn(|| rename(other, i));
                ready.wait();
                let start = Instant::now();
                let absent = search("no-match-in-this-library");
                let us = start.elapsed().as_micros() as u64;
                writes.push(one.join().unwrap().max(two.join().unwrap()));
                reads.push(us);
                assert_eq!(absent, json!([]));
            });
            let page = f.rpc(
                "thread_timeline",
                json!({"thread":t,"after":after,"through":bound,"limit":100}),
            );
            for entry in page["items"].as_array().unwrap() {
                seen += 1;
                assert_eq!(entry["version"], seen);
                assert!(entry["cursor"].as_i64().unwrap() > after);
                after = entry["cursor"].as_i64().unwrap();
            }
            assert_eq!(page["next_after"], after);
            assert_eq!(page["has_more"], seen < size);
        }
        assert_eq!(seen, size);
        assert_eq!(json!(after), bound);
        let tail = f.rpc("thread_timeline", json!({"thread":t,"after":after}));
        assert_eq!(tail["items"].as_array().unwrap().len(), 21);
        assert_eq!(settled(&f, other)["version"], 21);
        assert_eq!(calls(&f), 0);
        drop(db);
        finish(
            f,
            "search",
            json!({"steps":size,"serial_hit":percentiles(serial),
            "serial_miss":percentiles(misses),"concurrent_miss":percentiles(reads),"slower_writer":percentiles(writes)}),
        );
    }
}

#[test]
fn b_replacement_budget_and_cancel() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut revisions = 0;
    let mut replacement_bytes = 0;
    let mut replacement_calls = 0;
    for round in 0..3 {
        for goal in ["fail-replacement", "hold-replan"] {
            let mut job = f.job(&format!("cycle-{round}-{goal}"), goal);
            job["execution_policy"] =
                json!({"max_parallel":if round==1 {1} else {2},"worker_context":"task"});
            let lead_before = f.launches(".codex");
            let id = f.start(job);
            f.approve(id);
            let cancel = goal == "hold-replan";
            if cancel {
                f.wait("snapshot", json!({"id":id}), |_| {
                    f.launches(".codex") == lead_before + 2
                });
                f.cancel(id);
            } else {
                let run = f.wait("run", json!({"id":id}), |v| {
                    v["status"] == "failed" || v["status"] == "awaiting_human"
                });
                assert_eq!(run["error_code"], "recovery_exhausted");
            }
            let events = f.events(id);
            assert_eq!(
                count(&events, "replan_requested"),
                if cancel { 1 } else { 2 }
            );
            assert_eq!(count(&events, "graph_revised"), if cancel { 0 } else { 2 });
            assert_eq!(count(&events, "task_completed"), 1);
            assert_eq!(count(&events, "task_started"), if cancel { 2 } else { 4 });
            assert_eq!(count(&events, "review_approved"), 0);
            let report = f.get("execution_report", id);
            check_usage(&report);
            assert_eq!(report["by_task"]["a"]["calls"], 1);
            assert_eq!(report["by_task"]["b"]["calls"], if cancel { 1 } else { 3 });
            revisions += count(&events, "graph_revised");
            for attempt in report["attempts"].as_array().unwrap() {
                if attempt["task_id"] == "b" && attempt["agent"] == "Backend" {
                    replacement_bytes += attempt["input_bytes"].as_u64().unwrap();
                    replacement_calls += 1;
                }
            }
            let before = calls(&f);
            restart(&mut f);
            assert_eq!(f.events(id), events);
            assert_eq!(f.get("execution_report", id), report);
            assert_eq!(calls(&f), before);
        }
    }
    assert_eq!(replacement_calls, 6);
    finish(
        f,
        "replan",
        json!({"exhausted_runs":3,"cancelled_runs":3,"revisions":revisions,
               "replacement_calls":replacement_calls,"replacement_bytes":replacement_bytes}),
    );
}

fn restart(f: &mut Fixture) {
    let before = calls(f);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(calls(f), before, "restart dispatched a provider");
}

#[test]
fn c_discovery_to_plan_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "stages");
    let proposal = draft(&f, t);
    restart(&mut f);
    assert_eq!(settled(&f, t), proposal);
    let start = assemble(&f, t, &proposal);
    let preview = settled(&f, t);
    restart(&mut f);
    assert_eq!(settled(&f, t), preview);
    let mut stale = start.clone();
    stale["digest"] = proposal["design"]["digest"].clone();
    assert!(f.try_rpc("design_start_plan", stale).is_err());
    assert_eq!(f.rpc("history", json!({})), json!([]));
    let id = f.rpc("design_start_plan", start.clone())["id"]
        .as_i64()
        .unwrap();
    f.gate(id, "plan");
    for _ in 0..2 {
        restart(&mut f);
        assert_eq!(
            f.rpc("design_start_plan", start.clone()),
            json!({"id":id,"replayed":true})
        );
        assert_eq!(f.get("run", id)["status"], "interrupted");
        assert!(
            f.try_rpc("approve_plan", json!({"id":id,"version":1}))
                .is_err()
        );
        assert_eq!(count(&f.events(id), "interrupted"), 1);
        assert_eq!(settled(&f, t)["runs"].as_array().unwrap().len(), 1);
        assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    }
    finish(f, "gates", json!({"restarts":4}));
}

#[test]
fn c_inflight_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut restarts = 0;
    for (goal, completed) in [
        ("dialogue-human", 1),
        ("hold-replan", 1),
        ("hold-review", 2),
        ("sum", 2),
    ] {
        let mut job = f.job(goal, goal);
        job["execution_policy"] = json!({"max_parallel":2,"worker_context":"task"});
        job["worker_questions"] = json!(goal == "dialogue-human");
        let initial = f.launches(".codex");
        let id = f.start(job.clone());
        f.approve(id);
        let mut question = Value::Null;
        match goal {
            "dialogue-human" => {
                let s = f.wait("snapshot", json!({"id":id}), |s| {
                    s["worker_questions"][0]["task_id"] == "a"
                        && s["turns"].as_array().is_some_and(|v| v.len() == 1)
                        && count(&f.events(id), "task_completed") == 1
                });
                question = s["worker_questions"][0].clone();
            }
            "sum" => {
                f.status(id, "awaiting_human");
            }
            _ => {
                let review = goal == "hold-review";
                f.wait("snapshot", json!({"id":id}), |_| {
                    f.launches(".codex") == initial + if review { 3 } else { 2 }
                });
                assert_eq!(
                    count(
                        &f.events(id),
                        if review {
                            "tests_passed"
                        } else {
                            "replan_requested"
                        }
                    ),
                    1
                );
            }
        }
        let previous = f.events(id);
        assert_eq!(count(&previous, "task_completed"), completed, "{goal}");
        if !question.is_null() {
            assert_eq!(count(&previous, "turn_finished"), 1);
        }
        for _ in 0..2 {
            restart(&mut f);
            restarts += 1;
            assert_eq!(
                f.rpc("start", job.clone()),
                json!({"id":id,"replayed":true})
            );
            let current = f.events(id);
            assert!(current.starts_with(&previous));
            assert_eq!(current.len(), previous.len() + usize::from(goal != "sum"));
            assert_eq!(count(&current, "interrupted"), usize::from(goal != "sum"));
            assert_eq!(
                count(&current, "review_approved"),
                usize::from(goal == "sum")
            );
            assert_eq!(
                f.get("run", id)["status"],
                if goal == "sum" {
                    "awaiting_human"
                } else {
                    "interrupted"
                }
            );
            if goal != "sum" && question.is_null() {
                assert_eq!(
                    f.get("recovery_status", id)["checkpoint_tasks"]
                        .as_array()
                        .unwrap()
                        .len(),
                    completed,
                    "{goal}"
                );
            }
            if !question.is_null() {
                assert_eq!(f.get("recovery_status", id)["state"], "retry_required");
                assert_eq!(f.get("recovery_status", id)["checkpoint_tasks"], json!([]));
                let late = json!({
                    "id":id, "task_id":"a", "turn_id":question["turn_id"],
                    "request_id":question["request_id"], "key":"expired",
                    "answers":[{"id":"method","selected":["one"]}]
                });
                assert!(f.try_rpc("worker_answer", late).is_err());
            }
        }
    }
    finish(f, "inflight", json!({"restarts":restarts}));
}

// Check the projection against the individual adapter samples. A skipped call
// has no attempt and a blocked prompt has no provider cost.
fn check_usage(report: &Value) {
    let attempts = report["attempts"].as_array().unwrap();
    let mut last = 0;
    for item in attempts {
        let seq = item["seq"].as_u64().unwrap();
        assert!(seq > last);
        last = seq;
    }
    let check = |totals: &Value, rows: Vec<&Value>| {
        let sent: Vec<_> = rows.iter().filter(|a| a["status"] != "blocked").collect();
        assert_eq!(totals["calls"], sent.len());
        assert_eq!(totals["blocked"], rows.len() - sent.len());
        assert_eq!(
            totals["errors"],
            sent.iter().filter(|a| a["status"] == "error").count()
        );
        for field in [
            "input_bytes",
            "serialized_bytes",
            "output_bytes",
            "removed_context_bytes",
        ] {
            let bytes = sent
                .iter()
                .map(|a| a[field].as_u64().unwrap_or(0))
                .sum::<u64>();
            assert_eq!(totals[field], bytes);
        }
        for side in ["input", "output"] {
            let tokens = sent
                .iter()
                .map(|a| a[format!("{side}_bytes")].as_u64().unwrap_or(0).div_ceil(4))
                .sum::<u64>();
            assert_eq!(totals[format!("estimated_{side}_tokens")], tokens);
        }
    };
    check(&report["totals"], attempts.iter().collect());
    for (group, field) in [
        ("by_task", "task_id"),
        ("by_provider", "provider"),
        ("by_role", "role"),
    ] {
        let groups = report[group].as_object().unwrap();
        for name in attempts.iter().filter_map(|a| a[field].as_str()) {
            assert!(groups.contains_key(name));
        }
        for (key, totals) in groups {
            let selected: Vec<_> = attempts.iter().filter(|a| a[field] == *key).collect();
            assert!(!selected.is_empty());
            check(totals, selected);
        }
    }
}

#[test]
fn d_context_cost() {
    let mut f = Fixture::new();
    f.team[1].edit_files.push("c.js".into());
    f.team[2].provider = "claude".into();
    fs::write(
        f.home.join("project/c.js"),
        format!("// BASE_C {}", "ệ".repeat(4096)),
    )
    .unwrap();
    f.launch().unwrap();
    let mut metrics = json!({});
    for mode in ["full", "task"] {
        let mut job = f.job(mode, "execution-split");
        job["execution_policy"] = json!({"worker_context":mode,"max_parallel":2});
        let before = calls(&f);
        let id = f.start(job.clone());
        f.approve(id);
        f.status(id, "awaiting_human");
        let report = f.get("execution_report", id);
        check_usage(&report);
        assert_eq!(report["totals"]["calls"], calls(&f) - before);
        for task in ["z", "a", "tail"] {
            assert_eq!(report["by_task"][task]["calls"], 1);
        }
        let worker = &report["by_role"]["worker"];
        metrics[mode] = json!({"input_bytes":worker["input_bytes"],"estimated_tokens":worker["estimated_input_tokens"],"removed":worker["removed_context_bytes"]});
        restart(&mut f);
        assert_eq!(f.rpc("start", job)["replayed"], true);
        assert_eq!(calls(&f) - before, 5);
        assert_eq!(f.get("execution_report", id), report);
    }
    let bytes = |mode: &str| metrics[mode]["input_bytes"].as_u64().unwrap();
    assert_eq!(metrics["full"]["removed"], 0);
    // Two editors drop an unrelated file. All three skip empty prompt
    // fields, but the downstream task still receives its dependency.
    let removed = metrics["task"]["removed"].as_u64().unwrap();
    assert!(removed >= 12288);
    assert!(bytes("full") - bytes("task") >= removed + 300);
    let mut job = f.job("blocked", "execution-split");
    job["execution_policy"] = json!({"max_worker_bytes":1024,"max_parallel":1});
    let id = f.start(job);
    f.approve(id);
    assert_eq!(f.status(id, "failed")["error_code"], "worker_context_limit");
    let report = f.get("execution_report", id);
    check_usage(&report);
    assert_eq!(report["totals"]["blocked"], 1);
    assert_eq!(report["by_role"]["worker"]["calls"], 0);
    finish(f, "context", metrics);
}

fn scratch_count(f: &Fixture) -> usize {
    fs::read_dir(f.home.join("tmp"))
        .unwrap()
        .map(Result::unwrap)
        .filter(|e| e.file_name().to_string_lossy().starts_with("omni-"))
        .count()
}

#[test]
fn e_linked_recovery_integrity() {
    let mut f = Fixture::new();
    let other = f.second_project();
    f.launch().unwrap();
    let t = open(&f, "linked");
    let isolated = f.rpc(
        "discovery_open",
        json!({"project":other,"provider":"codex","key":"linked"}),
    )["thread"]
        .clone();
    assert_ne!(isolated, t);
    prompt(&f, t, "private discovery phrase");
    f.rpc("design_edit",json!({"thread":t,"version":1,"key":"edit","design":{"goal":"hold-replan","approach":"Two modules","acceptance":"Sum is three"}}));
    let design = settled(&f, t);
    f.rpc("design_decide",json!({"thread":t,"key":"approve","version":2,"decision":"approve","digest":design["design"]["digest"]}));
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    f.rpc("team_propose",json!({"thread":t,"version":3,"key":"pool","preset":"Pool","test":"test.js",
        "workers":["Backend","Frontend"],"execution_policy":{"max_parallel":1,"worker_context":"task","workspace":"git_worktree"}}));
    let preview = settled(&f, t);
    let initial = f.launches(".codex");
    let id = f.rpc(
        "design_start_plan",
        json!({"thread":t,"version":4,"key":"start","digest":preview["assembly"]["digest"]}),
    )["id"]
        .as_i64()
        .unwrap();
    f.approve(id);
    f.wait("snapshot", json!({"id":id}), |_| {
        f.launches(".codex") == initial + 2
    });
    restart(&mut f);
    let residue = scratch_count(&f);
    assert_eq!(
        f.get("recovery_status", id)["checkpoint_tasks"],
        json!(["a"])
    );
    let parent = f.get("task_workspaces", id);
    let original = &parent["items"][0];
    assert_eq!(original["task_id"], "a");
    let requests: Vec<_> = (0..4)
        .map(|i| json!({"id":id,"key":format!("window-{i}")}))
        .collect();
    let claims = race(&f, "recover", requests);
    let children: Vec<_> = claims.into_iter().flatten().collect();
    assert_eq!(children.len(), 1);
    let child = children[0]["id"].as_i64().unwrap();
    f.gate(child, "plan");
    assert_eq!(count(&f.events(child), "task_started"), 0);
    assert_eq!(f.get("recovery_status", id)["recovered_id"], child);
    assert_eq!(f.get("run", child)["parent"], id);
    // Freeze a cursor before the fresh approval. Walk its pages as workers
    // append events. Catch up after restart and compare both parts to SQLite.
    let bound = f.rpc("thread_timeline", json!({"thread":t,"limit":1}))["through"]
        .as_i64()
        .unwrap();
    f.approve(child);
    let mut cursors = Vec::new();
    read_cursors(&f, t, Some(bound), &mut cursors);
    assert_eq!(cursors.last(), Some(&bound));
    f.status(child, "awaiting_human");
    let report = f.get("execution_report", child);
    check_usage(&report);
    assert_eq!(report["reused_tasks"], 1);
    assert!(report["by_task"]["a"].is_null());
    assert_eq!(report["by_task"]["b"]["calls"], 2);
    assert_eq!(f.launches(".claude"), 2);
    let ws = f.get("task_workspaces", child);
    assert_eq!(ws["items"].as_array().unwrap().len(), 2);
    assert_eq!(ws["items"][0]["reused"], true);
    assert_eq!(ws["items"][0]["result_tree"], original["result_tree"]);
    assert_eq!(ws["items"][0]["files"], original["files"]);
    assert!(
        f.try_rpc(
            "task_diff",
            json!({"id":child,"seq":original["seq"],"path":"a.js"})
        )
        .is_err()
    );
    assert_eq!(
        scratch_count(&f),
        residue,
        "new scratch after normal recovery"
    );
    assert!(!f.home.join("project/.git").exists());
    restart(&mut f);
    assert_eq!(f.get("task_workspaces", id), parent);
    assert_eq!(f.get("task_workspaces", child), ws);
    assert_eq!(f.get("execution_report", child), report);
    assert_eq!(settled(&f, t)["runs"].as_array().unwrap().len(), 2);
    assert_eq!(
        f.rpc(
            "discovery_list",
            json!({"project":other,"query":"private discovery phrase"})
        ),
        json!([])
    );
    assert_eq!(
        f.rpc("thread_timeline", json!({"thread":isolated}))["items"],
        json!([])
    );
    let db = f.db();
    for sql in [
        "SELECT 1 FROM events e JOIN thread_runs r ON e.run_id=r.run LEFT JOIN thread_feed f ON f.event=e.seq WHERE f.thread IS NULL OR f.thread<>r.thread",
        "SELECT 1 FROM thread_runs t JOIN runs r ON t.run=r.id JOIN discovery_threads d ON t.thread=d.id WHERE d.project<>r.project",
        "SELECT 1 FROM thread_feed f WHERE f.event IS NULL AND NOT EXISTS(SELECT 1 FROM discovery_steps s WHERE s.thread=f.thread AND s.version=f.version)",
        "SELECT 1 FROM runs WHERE status IN ('running','paused','cancelling')",
    ] {
        assert!(!db.prepare(sql).unwrap().exists([]).unwrap());
    }
    drop(db);
    for v in [&report, &ws] {
        assert_private_fields_absent(&f, v);
    }
    read_cursors(&f, t, None, &mut cursors);
    let expected = f
        .db()
        .prepare("SELECT cursor FROM thread_feed WHERE thread=?1 ORDER BY cursor")
        .unwrap()
        .query_map([t], |r| r.get::<_, i64>(0))
        .unwrap()
        .collect::<rusqlite::Result<Vec<_>>>()
        .unwrap();
    assert_eq!(cursors, expected);
    assert!(cursors.last().unwrap() > &bound);
    finish(
        f,
        "integrity",
        json!({"reused_tasks":report["reused_tasks"],"post_crash_scratch":residue,
        "retry_worker_bytes":report["by_role"]["worker"]["input_bytes"],"retry_worker_calls":report["by_role"]["worker"]["calls"]}),
    );
}

fn assert_private_fields_absent(f: &Fixture, v: &Value) {
    let encoded = v.to_string();
    for private in [
        "private discovery phrase",
        "module.exports",
        "BASE_A",
        f.home.to_str().unwrap(),
    ] {
        assert!(!encoded.contains(private), "private data in projection");
    }
}

// Pin every page in a traversal to one bound, including the catch-up pass.
fn read_cursors(f: &Fixture, t: i64, mut through: Option<i64>, cursors: &mut Vec<i64>) {
    loop {
        let after = cursors.last().copied().unwrap_or(0);
        let page = f.rpc(
            "thread_timeline",
            json!({"thread":t,"after":after,"through":through,"limit":5}),
        );
        assert_private_fields_absent(f, &page);
        let bound = *through.get_or_insert_with(|| page["through"].as_i64().unwrap());
        assert_eq!(page["through"], bound);
        for row in page["items"].as_array().unwrap() {
            let cursor = row["cursor"].as_i64().unwrap();
            assert!(cursor > cursors.last().copied().unwrap_or(0) && cursor <= bound);
            cursors.push(cursor);
        }
        assert_eq!(page["next_after"], *cursors.last().unwrap());
        if page["has_more"] == false {
            break;
        }
        assert!(*cursors.last().unwrap() > after);
    }
}

fn pending_with_sibling(f: &Fixture, id: i64) -> Value {
    let snapshot = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"][0]["task_id"] == "a" && count(&f.events(id), "task_completed") == 1
    });
    snapshot["worker_questions"][0].clone()
}

fn single_answer(id: i64, q: &Value) -> Value {
    json!({"id":id,"task_id":"a","turn_id":q["turn_id"],"request_id":q["request_id"],
           "key":"answer-private","answers":[{"id":"method","selected":["one"]}]})
}

#[test]
fn g_interrupted_question_requires_fresh_plan_and_keeps_independent_work() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("parent", "dialogue-human");
    job["worker_questions"] = json!(true);
    job["execution_policy"] =
        json!({"max_parallel":2,"worker_context":"task","workspace":"git_worktree"});
    let parent = f.start(job.clone());
    f.approve(parent);
    let q = pending_with_sibling(&f, parent);
    let original = f.get("task_workspaces", parent)["items"][0].clone();
    assert_eq!(original["task_id"], "b");
    restart(&mut f);
    assert_eq!(f.get("recovery_status", parent)["state"], "retry_required");
    assert!(
        f.try_rpc("recover", json!({"id":parent,"key":"auto"}))
            .is_err()
    );
    let before = f.launches(".codex");
    job["key"] = json!("child");
    job["parent"] = json!(parent);
    let child = f.start(job);
    f.gate(child, "plan");
    assert_eq!(f.launches(".codex"), before + 1);
    assert_eq!(count(&f.events(child), "plan_restored"), 0);
    assert_eq!(count(&f.events(child), "task_started"), 0);
    f.approve(child);
    let live = pending_with_sibling(&f, child);
    assert!(
        f.try_rpc("worker_answer", single_answer(parent, &q))
            .is_err()
    );
    assert_eq!(f.launches(".gemini"), 1);
    let proof = f.get("task_workspaces", child)["items"][0].clone();
    assert_eq!(proof["reused"], true);
    assert_eq!(proof["result_tree"], original["result_tree"]);
    assert_eq!(proof["files"], original["files"]);
    f.replay("worker_answer", single_answer(child, &live));
    f.status(child, "awaiting_human");
    let report = f.get("execution_report", child);
    check_usage(&report);
    assert_eq!(report["reused_tasks"], 1);
    assert!(report["by_task"]["b"].is_null());
    assert_eq!(count(&f.events(child), "tests_passed"), 1);
    assert_eq!(count(&f.events(child), "review_approved"), 1);
    restart(&mut f);
    assert_eq!(f.get("execution_report", child), report);
}

#[test]
fn h_literal_vietnamese_search_keeps_archive_and_cursor_boundaries() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let project = f.home.join("project");
    let first = open(&f, "first");
    let second = open(&f, "second");
    for id in [first, second] {
        f.rpc(
            "thread_rename",
            json!({"thread":id,"version":0,"key":"rename","title":"ĐIỀU phối 100%_API"}),
        );
    }
    let query = json!({"project":project,"query":"điều PHỐI 100%_api"});
    let hits = f.rpc("discovery_list", query.clone());
    assert_eq!(hits.as_array().unwrap().len(), 2);
    assert_eq!(hits[0]["thread"], second);
    let mut page = query.clone();
    page["before"] = json!(second);
    assert_eq!(f.rpc("discovery_list", page), json!([hits[1]]));
    assert_eq!(
        f.rpc(
            "discovery_list",
            json!({"project":project,"query":"100__api"})
        ),
        json!([])
    );
    assert!(
        f.try_rpc(
            "discovery_list",
            json!({"project":project,"query":"ệ".repeat(67)})
        )
        .is_err()
    );
    f.rpc(
        "thread_archive",
        json!({"thread":second,"version":1,"key":"archive","archived":true}),
    );
    restart(&mut f);
    assert_eq!(f.rpc("discovery_list", query.clone()), json!([hits[1]]));
    let mut archived = query;
    archived["archived"] = json!(true);
    assert_eq!(f.rpc("discovery_list", archived)[0]["thread"], second);
    assert_eq!(calls(&f), 0);
}

#[test]
fn j_racing_retries_reuse_once_and_stop_on_policy_or_source_drift() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("initial", "dialogue-human");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"max_parallel":2,"worker_context":"task"});
    let mut id = f.start(job.clone());
    f.approve(id);
    let mut q = pending_with_sibling(&f, id);
    let mut reused = 0;
    let mut repeats = 0;
    let path = f.home.join("project/b.js");
    let original = fs::read(&path).unwrap();
    let changed = "// BASE_B edited";
    for round in 1..=5 {
        restart(&mut f);
        assert_eq!(count(&f.events(id), "interrupted"), 1);
        assert_eq!(f.get("recovery_status", id)["state"], "retry_required");
        assert!(f.try_rpc("worker_answer", single_answer(id, &q)).is_err());
        let expected = match round {
            3 => {
                job["execution_policy"]["max_worker_bytes"] = json!(32768);
                0
            }
            5 => {
                fs::write(&path, changed).unwrap();
                0
            }
            _ => 1,
        };
        job["parent"] = json!(id);
        job["key"] = json!(format!("retry-{round}"));
        let responses = race(&f, "start", vec![job.clone(); 4])
            .into_iter()
            .collect::<anyhow::Result<Vec<_>>>()
            .unwrap();
        let child = responses[0]["id"].as_i64().unwrap();
        assert!(responses.iter().all(|r| r["id"] == child));
        assert_eq!(
            responses.iter().filter(|r| r["replayed"] == false).count(),
            1
        );
        repeats += responses.iter().filter(|r| r["replayed"] == true).count();
        f.gate(child, "plan");
        assert_eq!(count(&f.events(child), "plan_restored"), 0);
        assert_eq!(count(&f.events(child), "task_started"), 0);
        let before = f.launches(".gemini");
        f.approve(child);
        q = pending_with_sibling(&f, child);
        assert_eq!(f.launches(".gemini") - before, 1 - expected);
        let report = f.get("execution_report", child);
        check_usage(&report);
        assert_eq!(report["reused_tasks"], expected);
        reused += count(&f.events(child), "task_reused");
        id = child;
    }
    assert_eq!((reused, repeats), (3, 15));
    f.cancel(id);
    restart(&mut f);
    assert_eq!(f.get("run", id)["status"], "cancelled");
    assert!(f.try_rpc("worker_answer", single_answer(id, &q)).is_err());
    assert_eq!(count(&f.events(id), "review_approved"), 0);
    assert_eq!(fs::read_to_string(&path).unwrap(), changed);
    fs::write(path, original).unwrap();
    let sibling_calls = f.launches(".gemini");
    assert_eq!(sibling_calls, 3);
    finish(
        f,
        "stress",
        json!({"restarts":6,"replayed_starts":repeats,"reused_tasks":reused,"sibling_calls":sibling_calls}),
    );
}

#[test]
fn j_answered_worker_is_never_reused_on_dialogue_retry() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("both", "dialogue-both");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"max_parallel":2});
    let parent = f.start(job.clone());
    f.approve(parent);
    let gates = f.wait("snapshot", json!({"id":parent}), |s| {
        s["worker_questions"]
            .as_array()
            .is_some_and(|q| q.len() == 2)
    });
    let a = gates["worker_questions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["task_id"] == "a")
        .unwrap();
    let mut answer = single_answer(parent, a);
    answer["answers"] = json!([{"id":"method","text":"Use one unit"}]);
    f.replay("worker_answer", answer);
    f.wait("snapshot", json!({"id":parent}), |s| {
        s["worker_questions"][0]["task_id"] == "b"
            && count(&f.events(parent), "task_completed") == 1
    });
    restart(&mut f);
    job["parent"] = json!(parent);
    job["key"] = json!("ask-both-again");
    let child = f.start(job);
    f.approve(child);
    f.wait("snapshot", json!({"id":child}), |s| {
        s["worker_questions"]
            .as_array()
            .is_some_and(|q| q.len() == 2)
    });
    assert_eq!(count(&f.events(child), "task_reused"), 0);
    assert_eq!(count(&f.events(child), "worker_answer"), 0);
    f.cancel(child);
}

// Stay below the per-thread chat limit. The second project has its own
// matching message, so a search leaking across projects fails both ways.
fn seed_sessions(f: &Fixture, threads: &[i64], control: i64) {
    let mut db = f.db();
    let tx = db.transaction().unwrap();
    let body = "Dữ liệu thử nghiệm. ".repeat(16);
    let large = "ệ".repeat(1333);
    for &t in threads.iter().chain([&control]) {
        for version in 1..=200 {
            let text = match version {
                1 if t == threads[0] || t == control => "Điều phối API".into(),
                192 if t == threads[0] => format!("{large} Two modules"),
                193 if t == threads[0] => format!("{large} private discovery phrase"),
                194..=200 if t == threads[0] => format!("{large} {version}"),
                _ => format!("{body} {t}/{version}"),
            };
            tx.prepare_cached("INSERT INTO discovery_steps(thread,version,op,key_hash,request_hash,input,output,state)
                 VALUES (?1,?2,'discovery_send',?2,'synthetic',json_object('text',?3),json_object('reply','ready'),'done')")
                .unwrap().execute((t,version,text)).unwrap();
        }
        tx.execute("UPDATE discovery_threads SET revision=200, snapshot=json_object('has_chat',json('true')) WHERE id=?1",[t]).unwrap();
    }
    tx.commit().unwrap();
}

fn timed_rpc(f: &Fixture, method: &str, params: Value, samples: &mut Vec<u64>) -> Value {
    let start = Instant::now();
    let result = f.rpc(method, params);
    samples.push(start.elapsed().as_micros() as u64);
    result
}

// Walk the public timeline forward and the corresponding private history
// backward, checking every version without retaining the whole transcript.
fn session_pages(f: &Fixture, t: i64, timeline: &mut Vec<u64>, history: &mut Vec<u64>) {
    let mut after = 0;
    let mut through = None;
    for start in [1, 101] {
        let page = timed_rpc(
            f,
            "thread_timeline",
            json!({"thread":t,"after":after,"through":through,"limit":100}),
            timeline,
        );
        assert_private_fields_absent(f, &page);
        let bound = *through.get_or_insert_with(|| page["through"].as_i64().unwrap());
        assert_eq!(page["through"], bound);
        let rows = page["items"].as_array().unwrap();
        assert_eq!(rows.len(), 100);
        for (version, row) in (start..).zip(rows) {
            assert_eq!(row["version"], version);
            let cursor = row["cursor"].as_i64().unwrap();
            assert!(cursor > after && cursor <= bound);
            after = cursor;
        }
        assert_eq!(page["next_after"], after);
        assert_eq!(page["has_more"], start == 1);
    }
    assert_eq!(through, Some(after));
    let mut before = None;
    for last in (1..=20).rev().map(|page| page * 10) {
        let page = timed_rpc(
            f,
            "discovery_read",
            json!({"thread":t,"before":before,"limit":10}),
            history,
        );
        assert_eq!(page["thread"], t);
        assert_eq!(page["version"], 200);
        let rows = page["entries"].as_array().unwrap();
        assert_eq!(rows.len(), 10);
        for (version, row) in (last - 9..=last).zip(rows) {
            assert_eq!(row["version"], version);
            assert_eq!(row["state"], "done");
        }
        before = (last > 10).then_some(last - 9);
        assert_eq!(page["next_before"], json!(before));
    }
}

#[test]
#[ignore = "offline long-session search, history and replay profile"]
fn n_long_sessions() {
    const SAMPLES: usize = 7;
    for steps in [5000, 20000] {
        let mut f = Fixture::new();
        let project = f.home.join("project");
        let other = f.second_project();
        f.launch().unwrap();
        let threads: Vec<_> = (0..steps / 200)
            .map(|i| open(&f, &format!("session-{i}")))
            .collect();
        let control = f.rpc(
            "discovery_open",
            json!({"project":other,"provider":"codex","key":"session-0"}),
        )["thread"]
            .as_i64()
            .unwrap();
        seed_sessions(&f, &threads, control);
        let t = threads[0];
        let hits = f.rpc(
            "discovery_list",
            json!({"project":other,"query":"điều phối api"}),
        );
        assert_eq!(hits.as_array().unwrap().len(), 1);
        assert_eq!(hits[0]["thread"], control);
        let mut hit = vec![];
        let mut miss = vec![];
        for _ in 0..SAMPLES {
            let matches = timed_rpc(
                &f,
                "discovery_list",
                json!({"project":project,"query":"ĐIỀU PHỐI api"}),
                &mut hit,
            );
            assert_eq!(matches.as_array().unwrap().len(), 1);
            assert_eq!(matches[0]["thread"], t);
            assert_eq!(
                timed_rpc(
                    &f,
                    "discovery_list",
                    json!({"project":project,"query":"Không có kết quả 🙂"}),
                    &mut miss
                ),
                json!([])
            );
        }
        let mut timeline = vec![];
        let mut history = vec![];
        for &id in &threads {
            session_pages(&f, id, &mut timeline, &mut history);
        }

        // A fork copies every exchange. Nine large turns exceed the 32 KiB sent
        // with a message, so only the latest eight go. The double checks that
        // turn 193 reaches the actual Lead prompt and 192 does not.
        let fork = f.rpc(
            "thread_fork",
            json!({"thread":t,"version":200,"at_version":200,"key":"fork","title":"Continuation"}),
        );
        let child = fork["child"].as_i64().unwrap();
        let copied: (i64, i64, i64) = f
            .db()
            .query_row(
                "SELECT count(*),min(version),max(version) FROM discovery_copied WHERE thread=?1",
                [child],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(copied, (200, -200, -1));
        assert_eq!(
            f.rpc("discovery_read", json!({"thread":child}))["context"],
            json!({"note":null,"from":-8,"dropped":true})
        );
        let sent: String = f
            .db()
            .query_row(
                "SELECT json_extract(payload,'$.data') FROM discovery_context WHERE thread=?1",
                [child],
                |r| r.get(0),
            )
            .unwrap();
        let pairs = serde_json::from_str::<Value>(&sent).unwrap()["history"]
            .as_array()
            .unwrap()
            .len();
        assert_eq!(pairs, 8);
        assert!(sent.len() <= 32768);
        let send = json!({"thread":child,"version":0,"text":"verify-branch","key":"continue"});
        assert_eq!(f.rpc("discovery_send", send.clone())["replayed"], false);
        let saved = settled(&f, child);
        assert_eq!(saved["entries"][0]["output"]["reply"], "Branch verified");
        restart(&mut f);
        let mut replay = vec![];
        for _ in 0..SAMPLES {
            let receipt = timed_rpc(&f, "discovery_send", send.clone(), &mut replay);
            assert_eq!(receipt, json!({"thread":child,"version":1,"replayed":true}));
        }
        assert_eq!(settled(&f, child), saved);
        assert_eq!(calls(&f), 1);
        finish(
            f,
            "sessions",
            json!({
                "steps":steps,"projects":2,"threads":threads.len()+1,"samples":SAMPLES,
                "unicode_hit":nearest_rank(hit),"unicode_miss":nearest_rank(miss),
                "timeline":nearest_rank(timeline),"history":nearest_rank(history),"replay":nearest_rank(replay),
                "history_pairs":pairs,"history_bytes":sent.len(),"estimated_tokens":sent.len().div_ceil(4)
            }),
        );
    }
}
