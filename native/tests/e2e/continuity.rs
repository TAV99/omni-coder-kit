//! Keep fixture loading outside the measured IPC operations.
use super::*;
use std::time::Instant;

fn pair(f: &Fixture) -> i64 {
    let t = open(f, "multi");
    let mut v = draft(f, t);
    let mut runs = vec![];
    for i in 0..2 {
        let mut p = assemble(f, t, &v);
        p["key"] = json!(format!("start-{i}"));
        let id = f.rpc("design_start_plan", p)["id"].as_i64().unwrap();
        runs.push(id);
        f.gate(id, "plan");
        f.cancel(id);
        if i == 0 {
            f.rpc("design_edit",json!({"thread":t,"version":5,"key":"next","design":{"goal":"sum again","approach":"Two modules","acceptance":"Sum is 3"}}));
            v = settled(f, t);
        }
    }
    let page = f.rpc("thread_timeline", json!({"thread":t,"limit":100}));
    for id in runs {
        assert!(
            page["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["run_id"] == id && e["seq"].is_number())
        );
    }
    t
}

#[test]
fn pinned_pages_survive_reconnection_and_a_concurrent_rename() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = pair(&f);
    let snapshot = f.rpc("thread_timeline", json!({"thread":t,"limit":100}));
    assert_eq!(snapshot["has_more"], false);
    let mut page = f.rpc("thread_timeline", json!({"thread":t,"limit":3}));
    let bound = page["through"].clone();
    let mut rows = page["items"].as_array().unwrap().clone();
    f.interrupt();
    f.launch().unwrap();
    f.rpc(
        "thread_rename",
        json!({"thread":t,"version":9,"title":"Đã đổi tên","key":"rename"}),
    );
    while page["has_more"] == true {
        let after = page["next_after"].as_i64().unwrap();
        page = f.rpc(
            "thread_timeline",
            json!({"thread":t,"limit":3,"after":after,"through":bound}),
        );
        assert!(page["next_after"].as_i64().unwrap() > after);
        rows.extend_from_slice(page["items"].as_array().unwrap());
    }
    assert_eq!(Value::Array(rows), snapshot["items"]);
    assert_eq!(page["next_after"], bound);
    let tail = f.rpc("thread_timeline", json!({"thread":t,"after":bound}));
    assert_eq!(tail["items"].as_array().unwrap().len(), 1);
    assert_eq!(tail["items"][0]["kind"], "thread_rename");
}

fn measure(f: &Fixture, method: &str, params: Value) -> Value {
    let home = f.home.join("state");
    let mut samples = vec![];
    let mut result = Value::Null;
    for _ in 0..21 {
        let now = Instant::now();
        let v = omni_native::client::request(&home, method, params.clone()).unwrap();
        samples.push(now.elapsed().as_micros());
        if !result.is_null() {
            assert_eq!(result, v);
        }
        result = v;
    }
    samples.sort_unstable();
    println!(
        "{method} {} p50={}us p95={}us",
        params["query"], samples[10], samples[19]
    );
    result
}

fn seed_to(f: &Fixture, t: i64, total: i64) {
    let mut db = f.db();
    let tx = db.transaction().unwrap();
    let count: i64 = tx
        .query_row("SELECT count(*) FROM discovery_threads", [], |r| r.get(0))
        .unwrap();
    for n in count + 1..=total {
        tx.prepare_cached("INSERT INTO discovery_threads(project,identity,provider,model,open_key,revision,snapshot)
            SELECT project,identity,provider,model,'sample-'||?2,1,json_object('has_chat',json('true'),'title','Sample '||?2)
            FROM discovery_threads WHERE id=?1").unwrap().execute([t,n]).unwrap();
        tx.prepare_cached("INSERT INTO discovery_steps(thread,version,op,key_hash,request_hash,input,output,state)
            VALUES(?1,1,'discovery_send','k','r',json_object('text','Brief '||?1),json_object('reply','Ready'),'done')")
            .unwrap().execute([tx.last_insert_rowid()]).unwrap();
    }
    tx.commit().unwrap();
}

#[test]
#[ignore = "opt-in offline library benchmark"]
fn profile_thread_library() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = pair(&f);
    let project = f.home.join("project");
    for total in [1000, 10000] {
        seed_to(&f, t, total);
        let bytes: i64 = f
            .db()
            .query_row(
                "SELECT page_count*page_size FROM pragma_page_count(),pragma_page_size()",
                [],
                |r| r.get(0),
            )
            .unwrap();
        f.interrupt();
        let boot = Instant::now();
        f.launch().unwrap();
        println!(
            "threads={total} db={bytes}B restart_to_health={}us",
            boot.elapsed().as_micros()
        );
        let first = measure(&f, "discovery_list", json!({"project":project}));
        assert_eq!(first.as_array().unwrap().len(), 50);
        let hit = measure(
            &f,
            "discovery_list",
            json!({"project":project,"query":"private discovery phrase"}),
        );
        assert_eq!(hit.as_array().unwrap().len(), 1);
        assert_eq!(hit[0]["thread"], t);
        assert!(!hit.to_string().contains("private discovery phrase"));
        assert_eq!(
            measure(
                &f,
                "discovery_list",
                json!({"project":project,"query":"absent"})
            ),
            json!([])
        );
        measure(&f, "discovery_read", json!({"thread":t}));
        measure(&f, "thread_timeline", json!({"thread":t,"limit":50}));
        let mut before = i64::MAX;
        let mut seen = 0;
        let now = Instant::now();
        loop {
            let page = omni_native::client::request(
                &f.home.join("state"),
                "discovery_list",
                json!({"project":project,"before":before}),
            )
            .unwrap();
            let items = page.as_array().unwrap();
            if items.is_empty() {
                break;
            }
            assert!(items.len() <= 50);
            for item in items {
                let id = item["thread"].as_i64().unwrap();
                assert!(id < before);
                before = id;
                seen += 1;
            }
        }
        assert_eq!(seen, total);
        println!("all_pages={}us", now.elapsed().as_micros());
        let mut timings = vec![];
        for i in 0..21 {
            let parent = first[i]["thread"].clone();
            let now = Instant::now();
            let child=f.rpc("thread_fork",json!({"thread":parent,"version":1,"key":"fork","at_version":1,"title":"Alternative"}))["child"].clone();
            for (version, archived) in [true, false].into_iter().enumerate() {
                f.rpc("thread_archive",json!({"thread":child,"version":version,"key":format!("archive-{version}"),"archived":archived}));
            }
            timings.push(now.elapsed().as_micros());
            assert_eq!(settled(&f, child.as_i64().unwrap())["archived"], false);
        }
        timings.sort_unstable();
        println!(
            "fork_archive_restore p50={}us p95={}us",
            timings[10], timings[19]
        );
    }
}

fn linked_dialogue(f: &Fixture, goal: &str) -> (i64, i64) {
    let thread = open(f, "linked");
    prompt(f, thread, "private discovery phrase");
    f.rpc(
        "design_edit",
        json!({
            "thread":thread, "version":1, "key":"edit",
            "design":{"goal":goal,"approach":"Two modules","acceptance":"Sum is three"}
        }),
    );
    let start = assemble(f, thread, &settled(f, thread));
    let id = f.rpc("design_start_plan", start)["id"].as_i64().unwrap();
    f.approve(id);
    (thread, id)
}

#[test]
fn thread_controls_reference_the_right_worker_on_a_pinned_page() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let (t, id) = linked_dialogue(&f, "dialogue-both");
    let snapshot = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"]
            .as_array()
            .is_some_and(|q| q.len() == 2)
    });
    let q = &snapshot["worker_questions"][0];
    let task = json!({"id":id,"task_id":q["task_id"],"turn_id":q["turn_id"]});
    let cursor = f.rpc("thread_timeline", json!({"thread":t}))["through"].clone();
    f.rpc("pause_task", task.clone());
    f.rpc("resume_task", task.clone());
    let first = f.rpc(
        "thread_timeline",
        json!({"thread":t,"after":cursor,"limit":1}),
    );
    assert_eq!(first["has_more"], true);
    f.rpc("cancel_task", task);
    let second = f.rpc(
        "thread_timeline",
        json!({
            "thread":t,"after":first["next_after"],"through":first["through"]
        }),
    );
    assert_eq!(second["has_more"], false);
    assert_eq!(second["next_after"], first["through"]);
    let tail = f.rpc(
        "thread_timeline",
        json!({"thread":t,"after":first["through"]}),
    );
    for (page, kind) in [
        (&first, "pause_task"),
        (&second, "resume_task"),
        (&tail, "cancel_task"),
    ] {
        let row = &page["items"][0];
        assert_eq!(row["kind"], kind);
        assert_eq!(row["run_id"], id);
        assert_eq!(row["task_id"], q["task_id"], "{kind}");
        assert_eq!(row["turn_id"], q["turn_id"], "{kind}");
        assert!(!page.to_string().contains("private-method"));
    }
    f.cancel(id);
}

#[test]
fn passive_routing_refreshes_grants_without_adding_access() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "routes");
    let design = draft(&f, t);
    f.rpc(
        "design_decide",
        json!({"thread":t,"version":2,"key":"approve",
        "digest":design["design"]["digest"],"decision":"approve"}),
    );
    let save = |f: &Fixture| {
        f.rpc("save_team", json!({"name":"Pool","team":f.team}));
        f.rpc("provider_registry", json!({"thread":t,"preset":"Pool"}))
    };
    f.seed_catalog("agy", &["alternate"]);
    f.team[0].fallback_clis.push(omni_native::FallbackCli {
        provider: "agy".into(),
        model: "alternate".into(),
        effort: String::new(),
    });
    let registry = save(&f);
    assert_eq!(
        registry["profiles"][0]["fallback_clis"][0]["installed"],
        true
    );
    let mut route = json!({"thread":t,"version":3,"key":"route","preset":"Pool","test":"test.js",
        "routing":[{"specialty":"API","prefer":["Frontend","Backend"],"paths":["a.js"]}]});
    f.team[1].scope = "changed.js".into();
    let revised = save(&f);
    assert_eq!(revised["profiles"][1]["scope"], "changed.js");
    assert!(f.try_rpc("team_route", route.clone()).is_err());
    route["routing"][0]["paths"] = json!(["changed.js"]);
    f.rpc("team_route", route);
    let view = settled(&f, t);
    let team = &view["assembly"]["team"];
    assert_eq!(*team, json!([f.team[0], f.team[1], f.team[3]]));
    assert!(
        view["assembly"]["reason"]
            .as_str()
            .unwrap()
            .contains("outside grant")
    );
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn reassignment_expires_the_old_question_and_keeps_the_completed_sibling() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let (t, id) = linked_dialogue(&f, "dialogue-transfer");
    let pending = |executor: &str| {
        f.wait("snapshot", json!({"id":id}), |s| {
            s["worker_questions"][0]["executor"] == executor
        })
    };
    let first = pending("Frontend");
    let old = &first["worker_questions"][0];
    assert_eq!(old["task_id"], "api_route");
    let answer = |q: &Value| {
        json!({
            "id":id,"task_id":q["task_id"],"turn_id":q["turn_id"],"request_id":q["request_id"],
            "key":"answer-route","answers":[{"id":"method","selected":["one"]}]
        })
    };
    let history = json!({"id":id,"task_id":"api_route","through":first["through_seq"]});
    let before = f.rpc("worker_dialogue", history.clone());
    assert_eq!(before["items"].as_array().unwrap().len(), 2);
    f.rpc(
        "stop_turn",
        json!({"id":id,"task_id":"api_route","turn_id":old["turn_id"]}),
    );
    let gate = f.gate(id, "recovery");
    assert!(f.try_rpc("worker_answer", answer(old)).is_err());
    f.rpc(
        "reassign_task",
        json!({
            "id":id,"task_id":"api_route","version":gate["version"],"worker":"Backend"
        }),
    );
    let next = pending("Backend");
    let active = &next["worker_questions"][0];
    assert_eq!(active["task_id"], "api_route");
    assert_ne!(old["turn_id"], active["turn_id"]);
    assert_ne!(old["request_id"], active["request_id"]);
    assert!(f.try_rpc("worker_answer", answer(old)).is_err());
    let mut crossed = answer(active);
    crossed["request_id"] = old["request_id"].clone();
    assert!(f.try_rpc("worker_answer", crossed).is_err());
    f.get("pause", id);
    assert!(f.try_rpc("worker_answer", answer(active)).is_err());
    f.get("resume", id);
    assert_eq!(f.rpc("worker_answer", answer(active))["replayed"], false);
    f.status(id, "awaiting_human");
    let cards = f.get("agents", id);
    let attempts = |task: &str| {
        let rows: Vec<_> = cards["cards"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|c| c["task_id"] == task)
            .collect();
        assert_eq!(rows.len(), 1);
        rows[0]["attempts"].as_array().unwrap()
    };
    assert_eq!(attempts("a").len(), 1);
    let turns = attempts("api_route");
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0]["executor"], "Frontend");
    assert_eq!(turns[1]["executor"], "Backend");
    let feed = f.rpc("thread_timeline", json!({"thread":t,"limit":100}));
    assert!(!feed.to_string().contains("private-method"));
    let items = feed["items"].as_array().unwrap();
    for kind in ["stop_turn", "recovery_selected", "worker_answer"] {
        let item = items
            .iter()
            .find(|e| e["kind"] == kind)
            .expect("task reference");
        assert_eq!(item["task_id"], "api_route", "{kind}");
        if kind == "stop_turn" {
            assert_eq!(item["turn_id"], old["turn_id"]);
        }
        if kind == "worker_answer" {
            assert_eq!(item["turn_id"], active["turn_id"]);
        }
    }
    f.interrupt();
    f.launch().unwrap();
    assert!(f.rpc("worker_dialogue", history) == before);
    assert_eq!(f.rpc("worker_answer", answer(active))["replayed"], true);
    let mut changed = answer(active);
    changed["answers"][0]["selected"] = json!(["two"]);
    assert!(f.try_rpc("worker_answer", changed).is_err());
    assert_eq!(count(&f.events(id), "worker_answer"), 1);
    assert_eq!(f.changed_projects(), 0);
}
