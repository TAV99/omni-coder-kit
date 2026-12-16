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
