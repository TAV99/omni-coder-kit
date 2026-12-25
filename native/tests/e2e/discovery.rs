//! The only providers on this daemon's search path are offline P15 doubles.
use super::*;

fn open(f: &Fixture) -> i64 {
    let project = f.home.join("project");
    let r = f.cli(&[
        "discovery-open",
        project.to_str().unwrap(),
        "codex",
        "first",
    ]);
    let id = r["thread"].as_i64().unwrap();
    assert_eq!(r["version"], 0);
    assert_eq!(
        f.rpc(
            "discovery_open",
            json!({"project":project,"provider":"codex","key":"first"})
        )["thread"],
        id
    );
    assert_eq!(f.launches(".codex"), 0);
    id
}

fn read(f: &Fixture, t: i64) -> Value {
    f.wait("discovery_read", json!({"thread":t}), |r| {
        r["pending"] == false
    })
}
fn approve(f: &Fixture, t: i64) -> Value {
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":0,"key":"goal","text":"private discovery phrase"}),
    );
    assert_eq!(read(f, t)["version"], 1);
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":1,"key":"draft"}),
    );
    let d = read(f, t);
    assert_eq!(d["design"]["goal"], "sum");
    let decision = json!({"thread":t,"version":2,"key":"review","digest":d["design"]["digest"],"decision":"approve"});
    f.rpc("design_decide", decision.clone());
    assert_eq!(f.rpc("design_decide", decision)["replayed"], true);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("history", json!({})), json!([]));
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    json!({"thread":t,"version":3,"key":"team","preset":"Pool","test":"test.js"})
}

#[test]
fn discovery_review_and_assembly_end_to_end() {
    let mut f = Fixture::new();
    let mut unused = f.team[1].clone();
    unused.name = "Unused".into();
    unused.scope = "unused.js".into();
    f.team.push(unused);
    f.team[2].fallback_workers.push("Unused".into());
    f.launch().unwrap();
    let t = open(&f);
    let proposal = approve(&f, t);
    f.rpc("team_propose", proposal);
    let p = read(&f, t);
    let preview = &p["assembly"];
    assert_eq!(preview["team"].as_array().unwrap().len(), 4);
    assert_eq!(preview["team"][2]["fallback_workers"], json!(["Backend"]));
    assert!(!preview.to_string().contains("private discovery phrase"));
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    let mut start = json!({"thread":t,"key":"launch","version":4,"digest":"wrong"});
    assert!(f.try_rpc("design_start_plan", start.clone()).is_err());
    start["digest"] = preview["digest"].clone();
    let id = f.rpc("design_start_plan", start.clone())["id"]
        .as_i64()
        .unwrap();
    assert!(preview.get("execution_policy").is_none());
    assert!(f.gate(id, "plan").get("execution_policy").is_none());
    assert_eq!(f.get("execution_report", id)["enabled"], false);
    assert_eq!(f.get("task_workspaces", id)["enabled"], false);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("design_start_plan", start.clone())["replayed"], true);
    let mut other = start.clone();
    other["key"] = json!("second");
    assert!(f.try_rpc("design_start_plan", other).is_err());
    f.approve(id);
    f.status(id, "awaiting_human");
    assert_eq!(f.launches(".claude"), 2);
    assert_eq!(f.launches(".gemini"), 1);
    let r = f.rpc("provider_registry", json!({"thread":t,"preset":"Pool"}));
    assert_eq!(r["profiles"][1]["primary"]["responses"], 2);
    assert_eq!(r["profiles"][2]["primary"]["last_outcome"], "quota");
    assert!(r["profiles"][2]["primary"]["quota"]["observed_at"].is_number());
    assert!(!r.to_string().contains("private discovery phrase"));
    assert!(
        !f.get("run", id)
            .to_string()
            .contains("private discovery phrase")
    );
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("design_start_plan", start)["id"], id);
    assert_eq!(read(&f, t)["run_id"], id);
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 1);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn discovery_questions_revision_and_paging() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let input = json!({"thread":t,"version":0,"key":"ask","text":"ask-choices"});
    f.rpc("discovery_send", input.clone());
    assert_eq!(f.rpc("discovery_send", input)["replayed"], true);
    let r = read(&f, t);
    assert_eq!(r["questions"][0]["type"], "multiple");
    assert!(
        f.try_rpc(
            "design_propose",
            json!({"thread":t,"version":1,"key":"early"})
        )
        .is_err()
    );
    let mut answer = json!({"thread":t,"version":1,"key":"answer","answers":[{"id":"methods","selected":["email","email"]}]});
    assert!(f.try_rpc("discovery_send", answer.clone()).is_err());
    answer["answers"][0]["selected"] = json!(["apple", "email"]);
    f.rpc("discovery_send", answer.clone());
    let r = read(&f, t);
    assert_eq!(
        r["entries"][1]["input"]["answers"][0]["selected"],
        json!(["email", "apple"])
    );
    assert!(r["questions"].is_null());
    assert_eq!(f.rpc("discovery_send", answer)["replayed"], true);
    assert_eq!(f.launches(".codex"), 2);
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":2,"key":"proposal"}),
    );
    let d = read(&f, t);
    let mut decision =
        json!({"thread":t,"version":3,"digest":"wrong","decision":"reject","key":"deny"});
    assert!(f.try_rpc("design_decide", decision.clone()).is_err());
    decision["digest"] = d["design"]["digest"].clone();
    f.rpc("design_decide", decision.clone());
    decision["key"] = json!("stale");
    decision["decision"] = json!("approve");
    assert!(f.try_rpc("design_decide", decision).is_err());
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":4,"key":"new","text":"change layout"}),
    );
    assert!(read(&f, t)["design"].is_null());
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":5,"key":"revision"}),
    );
    assert_ne!(read(&f, t)["design"]["digest"], d["design"]["digest"]);
    let page = f.rpc("discovery_read", json!({"thread":t,"before":4,"limit":2}));
    assert_eq!(page["entries"][0]["version"], 2);
    assert_eq!(page["next_before"], 2);
    assert_eq!(
        f.rpc("discovery_list", json!({"project":f.home.join("project")}))[0]["thread"],
        t
    );
    assert_eq!(
        f.rpc("discovery_list", json!({"project":f.home})),
        json!([])
    );
}

#[test]
fn discovery_preset_drift_and_invalid_worker_choices() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let mut selection = approve(&f, t);
    for workers in [
        json!([]),
        json!(["Backend", "Backend"]),
        json!(["Lead"]),
        json!(["New"]),
    ] {
        selection["workers"] = workers;
        assert!(f.try_rpc("team_propose", selection.clone()).is_err());
    }
    selection["workers"] = json!(["Backend"]);
    f.rpc("team_propose", selection);
    let p = read(&f, t);
    assert_eq!(p["assembly"]["team"].as_array().unwrap().len(), 3);
    assert_eq!(f.launches(".codex"), 2);
    let start = json!({"thread":t,"version":4,"key":"launch","digest":p["assembly"]["digest"]});
    f.seed_catalog("claude", &["different"]);
    f.team[1].model = "different".into();
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    assert!(f.try_rpc("design_start_plan", start).is_err());
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn discovery_interruption_and_untrusted_output() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let send = json!({"key":"slow","thread":t,"version":0,"text":"slow-discovery"});
    f.rpc("discovery_send", send.clone());
    let mut conflict = send.clone();
    conflict["text"] = json!("changed");
    assert!(f.try_rpc("discovery_send", conflict).is_err());
    assert!(f.try_rpc("stop", json!({})).is_err());
    assert_eq!(
        f.rpc("discovery_read", json!({"thread":t}))["pending"],
        true
    );
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("discovery_send", send)["replayed"], true);
    let r = read(&f, t);
    assert_eq!(r["entries"][0]["state"], "interrupted");
    f.rpc(
        "discovery_send",
        json!({"thread":t,"key":"invalid","version":1,"text":"inject-grant"}),
    );
    let r = read(&f, t);
    assert_eq!(r["entries"][1]["state"], "failed");
    assert!(r["design"].is_null());
    assert!(
        f.try_rpc(
            "design_propose",
            json!({"thread":t,"key":"early","version":2})
        )
        .is_err()
    );
    let project = f.home.join("project");
    fs::rename(&project, f.home.join("old")).unwrap();
    fs::create_dir(&project).unwrap();
    assert!(f.try_rpc("discovery_read", json!({"thread":t})).is_err());
    fs::remove_dir(&project).unwrap();
    fs::rename(f.home.join("old"), &project).unwrap();
}

#[test]
fn discovery_concurrent_decisions_and_atomic_plan_start() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let proposal = approve(&f, t);
    f.rpc("team_propose", proposal);
    let digest = read(&f, t)["assembly"]["digest"].clone();
    let params = json!({"thread":t,"version":4,"key":"launch","digest":digest});
    let db = f.db();
    db.execute_batch("CREATE TRIGGER fail_plan_link BEFORE INSERT ON discovery_steps WHEN NEW.op='design_start_plan'
        BEGIN SELECT RAISE(ABORT, 'fixture'); END;").unwrap();
    assert!(f.try_rpc("design_start_plan", params.clone()).is_err());
    assert_eq!(f.rpc("history", json!({})), json!([]));
    assert_eq!(read(&f, t)["version"], 4);
    db.execute_batch("DROP TRIGGER fail_plan_link").unwrap();
    let home = f.home.join("state");
    let attempt = |key: &str| {
        let mut p = params.clone();
        p["key"] = json!(key);
        omni_native::client::request(&home, "design_start_plan", p)
    };
    let (a, b) = std::thread::scope(|s| {
        let a = s.spawn(|| attempt("first-window"));
        (attempt("second-window"), a.join().unwrap())
    });
    assert_ne!(a.is_ok(), b.is_ok());
    let id = a.or(b).unwrap()["id"].as_i64().unwrap();
    f.gate(id, "plan");
    assert_eq!(read(&f, t)["run_id"], id);
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 1);
    f.cancel(id);
}

#[test]
fn discovery_cli_edit_requires_fresh_review_and_retains_only_named_routes() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let id = t.to_string();
    f.cli(&[
        "discovery-send",
        &id,
        "0",
        "discuss",
        "private discovery phrase",
    ]);
    assert_eq!(read(&f, t)["version"], 1);
    f.cli(&["design-propose", &id, "1", "plan"]);
    let old = read(&f, t);
    let old_digest = old["design"]["digest"].as_str().unwrap();
    f.cli(&["design-decide", &id, "2", "original", old_digest, "approve"]);
    let draft = json!({"goal":"sum","approach":"Two scoped modules","acceptance":"Tổng bằng ba"});
    fs::write(f.home.join("design.json"), draft.to_string()).unwrap();
    f.cli(&["design-edit", &id, "3", "edit", "design.json"]);
    let updated = f.cli(&["discovery-read", &id]);
    assert_eq!(updated["approved"], false);
    assert_eq!(updated["design"]["acceptance"], "Tổng bằng ba");
    assert_ne!(updated["design"]["digest"], old_digest);
    assert_eq!(f.launches(".codex"), 2);
    assert!(
        f.try_rpc(
            "design_decide",
            json!({"thread":t,"version":4,"key":"again","digest":old_digest,"decision":"approve"})
        )
        .is_err()
    );
    f.cli(&[
        "design-decide",
        &id,
        "4",
        "again",
        updated["design"]["digest"].as_str().unwrap(),
        "approve",
    ]);
    f.cli(&["save", "Pool", "team.json"]);
    let team = json!({"thread":t,"version":5,"key":"bad","preset":"Pool","test":"../test.js"});
    assert!(f.try_rpc("team_propose", team).is_err());
    f.cli(&[
        "team-propose",
        &id,
        "5",
        "choose",
        "Pool",
        "test.js",
        "Backend",
        "Frontend",
    ]);
    assert_eq!(f.launches(".codex"), 2);
    let state = read(&f, t);
    let start = f.cli(&[
        "design-start-plan",
        &id,
        "6",
        "begin",
        state["assembly"]["digest"].as_str().unwrap(),
    ]);
    let run = start["id"].as_i64().unwrap();
    f.gate(run, "plan");
    f.cancel(run);
    assert_eq!(
        f.cli(&["discovery-list", f.home.join("project").to_str().unwrap()])[0]["thread"],
        t
    );
}

#[test]
fn discovery_cancel_is_scoped_and_pending_turns_do_not_block_health() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let input = json!({"thread":t,"version":0,"key":"slow","text":"slow-discovery"});
    f.rpc("discovery_send", input.clone());
    assert_eq!(f.health()["running"], 1);
    assert!(
        f.try_rpc("discovery_cancel", json!({"thread":t,"version":0}))
            .is_err()
    );
    f.cli(&["discovery-cancel", &t.to_string(), "1"]);
    let page = read(&f, t);
    assert_eq!(page["entries"][0]["state"], "cancelled");
    assert_eq!(f.rpc("discovery_send", input)["replayed"], true);
    assert_eq!(f.health()["running"], 0);
    assert!(
        f.try_rpc(
            "discovery_send",
            json!({"thread":t,"version":1,"key":"api","text":"test","allow_paid":true})
        )
        .is_err()
    );
    assert!(
        f.try_rpc(
            "discovery_send",
            json!({"thread":t,"version":1,"key":"secret","text":"password=do-not-store"})
        )
        .is_err()
    );
    assert_eq!(read(&f, t)["version"], 1);
}

#[test]
fn discovery_rejects_forged_rosters_and_private_material() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let proposal = approve(&f, t);
    let mut forged = proposal.clone();
    forged["workers"] = Value::Null;
    assert!(f.try_rpc("team_propose", forged).is_err());
    let mut team = f.team.clone();
    f.seed_catalog("codex", &["rogue"]);
    f.seed_catalog("claude", &["invalid-selection"]);
    team[0].model = "rogue".into();
    f.rpc("save_team", json!({"name":"Pool","team":team}));
    assert!(f.try_rpc("team_propose", proposal.clone()).is_err());
    team[0].model.clear();
    team[1].model = "invalid-selection".into();
    f.rpc("save_team", json!({"name":"Pool","team":team}));
    f.rpc("team_propose", proposal);
    let r = read(&f, t);
    assert_eq!(r["entries"][3]["state"], "failed");
    assert_eq!(r["entries"][3]["output"]["reason"], "invalid_proposal");
    assert!(r["assembly"].is_null());
    assert_eq!(f.launches(".codex"), 3);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn discovery_four_busy_slots_replay_and_release() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let project = f.home.join("project");
    let mut inputs = vec![];
    for i in 0..5 {
        let t = f.rpc(
            "discovery_open",
            json!({"project":project,"provider":"codex","key":format!("t{i}")}),
        )["thread"]
            .clone();
        let req = json!({"thread":t,"version":0,"key":"send","text":"slow-discovery"});
        if i < 4 {
            f.rpc("discovery_send", req.clone());
        } else {
            assert!(f.try_rpc("discovery_send", req.clone()).is_err());
            assert_eq!(f.rpc("discovery_read", json!({"thread":t}))["version"], 0);
        }
        inputs.push(req);
    }
    assert_eq!(f.health()["running"], 4);
    assert_eq!(f.rpc("discovery_send", inputs[0].clone())["replayed"], true);
    for req in &inputs[..4] {
        f.rpc(
            "discovery_cancel",
            json!({"thread":req["thread"],"version":1}),
        );
    }
    for req in &inputs[..4] {
        assert_eq!(
            read(&f, req["thread"].as_i64().unwrap())["entries"][0]["state"],
            "cancelled"
        );
    }
    assert_eq!(f.health()["running"], 0);
}

#[test]
fn thread_links_runs_pages_and_reopens_without_disclosing_transcripts() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let mut proposal = approve(&f, t);
    proposal["workers"] = json!(["Backend", "Frontend"]);
    f.rpc("team_propose", proposal);
    let digest = read(&f, t)["assembly"]["digest"].clone();
    let start = f.rpc(
        "design_start_plan",
        json!({"thread":t,"version":4,"key":"start","digest":digest}),
    );
    let id = start["id"].as_i64().unwrap();
    f.gate(id, "plan");
    assert!(
        f.try_rpc(
            "thread_archive",
            json!({"thread":t,"version":5,"key":"hide","archived":true})
        )
        .is_err()
    );
    let page = f.rpc("thread_timeline", json!({"thread":t,"limit":2}));
    assert_eq!(page["has_more"], true);
    let bound = page["through"].clone();
    f.approve(id);
    f.status(id, "awaiting_human");
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":5,"key":"next","text":"continue-from-run"}),
    );
    let next = read(&f, t);
    assert_eq!(next["entries"][5]["output"]["reply"], "Prior run verified");
    let old = f.rpc(
        "thread_timeline",
        json!({"thread":t,"after":page["next_after"],"through":bound}),
    );
    assert!(
        old["items"]
            .as_array()
            .unwrap()
            .iter()
            .all(|x| x["kind"] != "review_approved")
    );
    let page = f.rpc(
        "thread_timeline",
        json!({"thread":t,"after":bound,"limit":100}),
    );
    assert!(!page.to_string().contains("private discovery phrase"));
    assert!(
        page["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| x["kind"] == "review_approved" && x["run_id"] == id)
    );
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(read(&f, t)["runs"][0]["id"], id);
    assert_eq!(
        f.rpc(
            "thread_timeline",
            json!({"thread":t,"after":bound,"limit":100})
        ),
        page
    );
    // Continue on the same thread after reconnect, with a new reviewed roster.
    f.rpc("design_edit",json!({"thread":t,"version":6,"key":"edit-next","design":{"goal":"dialogue-human","approach":"Two modules","acceptance":"Sum is 3"}}));
    let design = read(&f, t)["design"]["digest"].clone();
    f.rpc(
        "design_decide",
        json!({"thread":t,"version":7,"key":"accept-next","digest":design,"decision":"approve"}),
    );
    let policy = f.home.join("policy.json");
    fs::write(&policy, r#"{"max_parallel":1,"workspace":"git_worktree"}"#).unwrap();
    let routing = f.home.join("routes.json");
    fs::write(&routing,json!([{"specialty":"API","prefer":["Backend"],"paths":["a.js"]},{"specialty":"Page","prefer":["Frontend"],"paths":["b.js"]}]).to_string()).unwrap();
    f.cli(&[
        "team-route",
        &t.to_string(),
        "8",
        "team-next",
        "Pool",
        "test.js",
        routing.to_str().unwrap(),
        "--worker-questions",
        "--execution-policy",
        policy.to_str().unwrap(),
    ]);
    let a = read(&f, t)["assembly"].clone();
    assert_eq!(a["worker_questions"], true);
    assert_eq!(a["execution_policy"]["max_parallel"], 1);
    assert_eq!(a["execution_policy"]["workspace"], "git_worktree");
    let second = f.rpc(
        "design_start_plan",
        json!({"thread":t,"version":9,"key":"start-next","digest":a["digest"]}),
    )["id"]
        .as_i64()
        .unwrap();
    assert_ne!(id, second);
    assert_eq!(
        f.gate(second, "plan")["execution_policy"],
        a["execution_policy"]
    );
    f.approve(second);
    let pending = f.wait("snapshot", json!({"id":second}), |s| {
        s["worker_questions"][0]["task_id"] == "a"
    });
    let req = &pending["worker_questions"][0];
    let file = f.home.join("answer.json");
    fs::write(&file, r#"[{"id":"method","selected":["one"]}]"#).unwrap();
    f.cli(&[
        "worker-answer",
        &second.to_string(),
        "a",
        &req["turn_id"].to_string(),
        req["request_id"].as_str().unwrap(),
        "second-answer",
        file.to_str().unwrap(),
    ]);
    f.status(second, "awaiting_human");
    assert_eq!(
        f.get("task_workspaces", second)["items"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    let runs = read(&f, t)["runs"].clone();
    assert_eq!(runs[0]["id"], second);
    assert_eq!(runs[1]["id"], id);
    let page = f.rpc(
        "thread_timeline",
        json!({"thread":t,"after":page["through"],"limit":100}),
    );
    assert!(
        page["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["run_id"] == second && v["kind"] == "worker_answer" && v["task_id"] == "a")
    );
    assert!(!page.to_string().contains("private-method"));
    assert_eq!(f.changed_projects(), 0);
    // Simulate opening a store created before the thread index existed.
    f.interrupt();
    f.db()
        .execute_batch(
            "DROP TRIGGER thread_event; DROP TRIGGER thread_run_child;
        DROP TRIGGER thread_step_finish; DROP TRIGGER thread_step_insert;
        DROP TABLE thread_feed; DROP TABLE thread_runs;",
        )
        .unwrap();
    f.launch().unwrap();
    assert_eq!(read(&f, t)["runs"], runs);
    let mut ids = vec![];
    let mut after = json!(0);
    loop {
        let page = f.rpc("thread_timeline", json!({"thread":t,"after":after}));
        for v in page["items"].as_array().unwrap() {
            if v["kind"] == "review_approved" {
                ids.push(v["run_id"].as_i64().unwrap());
            }
        }
        if page["has_more"] == false {
            break;
        }
        after = page["next_after"].clone();
    }
    assert_eq!(ids, vec![id, second]);
}

#[test]
fn thread_library_forks_only_a_reviewable_prefix() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    approve(&f, t);
    let id = t.to_string();
    f.cli(&["thread-rename", &id, "3", "name", "Sign-in feature"]);
    let fork =
        json!({"thread":t,"version":4,"key":"branch","at_version":1,"title":"Separate trial"});
    let receipt = f.rpc("thread_fork", fork.clone());
    let child = receipt["child"].as_i64().unwrap();
    assert_eq!(f.rpc("thread_fork", fork)["child"], child);
    let state = read(&f, child);
    assert_eq!(state["origin"]["thread"], t);
    assert_eq!(state["version"], 0);
    assert_eq!(state["approved"], false);
    assert!(state["design"].is_null() && state["run_id"].is_null());
    assert_eq!(f.launches(".codex"), 2);
    f.rpc(
        "discovery_send",
        json!({"thread":child,"version":0,"key":"fork-chat","text":"verify-branch"}),
    );
    assert_eq!(
        read(&f, child)["entries"][0]["output"]["reply"],
        "Branch verified"
    );
    let archive = json!({"thread":t,"version":5,"key":"hide","archived":true});
    f.rpc("thread_archive", archive.clone());
    assert_eq!(f.rpc("thread_archive", archive)["replayed"], true);
    let search = json!({"project":f.home.join("project"),"query":"SIGN-IN"});
    assert_eq!(f.rpc("discovery_list", search.clone()), json!([]));
    assert!(
        f.try_rpc(
            "discovery_send",
            json!({"thread":t,"version":6,"key":"no","text":"hidden"})
        )
        .is_err()
    );
    f.cli(&["thread-archive", &id, "6", "show", "off"]);
    assert_eq!(f.rpc("discovery_list", search)[0]["thread"], t);
    assert_eq!(
        f.rpc(
            "discovery_list",
            json!({"project":f.home.join("project"),"query":"private discovery"})
        )
        .as_array()
        .unwrap()
        .len(),
        1
    );
}

#[test]
fn registry_is_passive_and_routes_only_authorized_profiles() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let mut p = approve(&f, t);
    let before = f.launches(".codex");
    let r = f.cli(&["provider-registry", &t.to_string(), "Pool"]);
    assert_eq!(r["profiles"][1]["primary"]["installed"], true);
    assert_eq!(r["profiles"][1]["primary"]["auth_evidence"], "unknown");
    assert!(r["profiles"][1]["primary"]["quota"].is_null());
    assert_eq!(r["profiles"][2]["fallback_workers"], json!(["Backend"]));
    for names in [
        json!(["Ghost", "Backend"]),
        json!(["Lead"]),
        json!(["Backend", "Backend"]),
        json!(["Frontend"]),
    ] {
        p["routing"] = json!([{"specialty":"API","prefer":names,"paths":["a.js"]}]);
        assert!(f.try_rpc("team_route", p.clone()).is_err());
    }
    p["routing"] = json!([{"specialty":"API","prefer":["Frontend","Backend"],"paths":["a.js"]}]);
    f.rpc("team_route", p.clone());
    assert_eq!(f.rpc("team_route", p)["replayed"], true);
    let a = &read(&f, t)["assembly"];
    assert_eq!(a["team"].as_array().unwrap().len(), 3);
    assert_eq!(a["team"][1]["name"], "Backend");
    assert!(a["reason"].as_str().unwrap().contains("Frontend"));
    assert_eq!(before, f.launches(".codex"));
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn m_specialties_require_exact_write_grants_and_atomic_selection() {
    let mut f = Fixture::new();
    let mut reader = f.team[2].clone();
    reader.name = "Reader".into();
    reader.permission = "read".into();
    reader.fallback_workers.clear();
    f.team.push(reader);
    f.team[2].create_files.push("new.js".into());
    f.launch().unwrap();
    let t = open(&f);
    let mut p = approve(&f, t);
    let before = f.launches(".codex");
    let edit = json!({"specialty":"Edit","paths":["b.js"],"prefer":["Reader","Frontend"]});
    for invalid in [
        edit.clone(),
        json!({"specialty":"Other","paths":["a.js","b.js"],"prefer":["Backend","Frontend"]}),
        json!({"specialty":"Other","paths":["b.js"],"prefer":["Reader"]}),
        json!({"specialty":"Other","prefer":["Frontend","Ghost"]}),
        json!({"specialty":"Other","prefer":["Frontend","Frontend"]}),
    ] {
        p["routing"] = json!([edit, invalid]);
        assert!(f.try_rpc("team_route", p.clone()).is_err());
        let state = read(&f, t);
        assert_eq!(state["version"], 3);
        assert!(state["assembly"].is_null());
    }
    p["routing"] = json!([edit,{"specialty":"Create","paths":["new.js"],"prefer":["Frontend"]}]);
    f.rpc("team_route", p);
    let assembly = &read(&f, t)["assembly"];
    let mut expected = f.team[2].clone();
    expected.fallback_workers.clear();
    assert_eq!(assembly["team"], json!([f.team[0], expected, f.team[3]]));
    let reason = assembly["reason"].as_str().unwrap();
    assert!(reason.contains("Reader (outside grant)"));
    assert_eq!(reason.matches("selected Frontend").count(), 2);
    assert_eq!(before, f.launches(".codex"));
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn registry_routes_around_known_resets_and_rejected_sign_in() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    approve(&f, t);
    let reset = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 3600;
    let edit = |version: i64, goal: String| {
        f.rpc("design_edit",json!({"thread":t,"version":version,"key":format!("edit-{version}"),"design":{"goal":goal,"approach":"Two modules","acceptance":"Sum is 3"}}));
        let digest = read(&f, t)["design"]["digest"].clone();
        f.rpc("design_decide",json!({"thread":t,"version":version+1,"key":format!("accept-{version}"),"digest":digest,"decision":"approve"}));
    };
    edit(3, format!("p11-worker {reset} p15-auth"));
    f.rpc("team_propose",json!({"thread":t,"version":5,"key":"pair","preset":"Pool","test":"test.js","workers":["Backend","Frontend"]}));
    let digest = read(&f, t)["assembly"]["digest"].clone();
    let id = f.rpc(
        "design_start_plan",
        json!({"thread":t,"version":6,"key":"start","digest":digest}),
    )["id"]
        .as_i64()
        .unwrap();
    f.approve(id);
    let run = f.wait("run", json!({"id":id}), |r| r["status"] != "running");
    assert_eq!(run["status"], "failed");
    let profiles =
        f.rpc("provider_registry", json!({"thread":t,"preset":"Pool"}))["profiles"].clone();
    assert_eq!(profiles[2]["primary"]["quota"]["reset_at"], reset);
    assert_eq!(profiles[2]["primary"]["blocked"], "quota_until_reset");
    assert_eq!(profiles[1]["primary"]["blocked"], "auth_required");
    edit(7, "new attempt".into());
    let mut route = json!({"thread":t,"version":9,"key":"replace","preset":"Pool","test":"test.js",
        "routing":[{"specialty":"Implementation","prefer":["Frontend","Backend"]}]});
    assert!(f.try_rpc("team_route", route.clone()).is_err());
    let mut team = f.team.clone();
    let mut extra = team[1].clone();
    extra.name = "Alternate".into();
    extra.scope = "extra.js".into();
    extra.provider = "codex".into();
    team.push(extra);
    f.rpc("save_team", json!({"name":"Expanded","team":team}));
    route["preset"] = json!("Expanded");
    route["routing"][0]["prefer"] = json!(["Frontend", "Backend", "Alternate"]);
    let calls = f.launches(".codex");
    f.rpc("team_route", route);
    let assembly = read(&f, t)["assembly"].clone();
    assert!(
        assembly["team"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["name"] == "Alternate")
    );
    assert_eq!(f.launches(".codex"), calls);
    let other = f.rpc(
        "discovery_open",
        json!({"project":f.home.join("project"),"key":"unrelated","provider":"codex"}),
    );
    let empty = f.rpc(
        "provider_registry",
        json!({"thread":other["thread"],"preset":"Pool"}),
    );
    assert_eq!(empty["profiles"][1]["primary"]["auth_evidence"], "unknown");
    assert!(empty["profiles"][2]["primary"]["quota"].is_null());
}

#[test]
fn discovery_policy_survives_start_and_replay() {
    check_reviewed_execution(false);
}

#[test]
fn discovery_routed_policy_survives_start_and_replay() {
    check_reviewed_execution(true);
}

fn check_reviewed_execution(routed: bool) {
    let mut f = Fixture::new();
    f.team[3].permission = "read".into();
    f.team[3].scope = "test.js".into();
    f.launch().unwrap();
    let t = open(&f);
    let mut p = approve(&f, t);
    let calls = f.launches(".codex");
    p["worker_questions"] = json!(true);
    p["execution_policy"] = json!({
        "max_parallel":1,"worker_context":"task",
        "max_worker_bytes":65536,"workspace":"git_worktree"
    });
    if routed {
        p["routing"] = json!([
            {"specialty":"API","prefer":["Backend"],"paths":["a.js"]},
            {"specialty":"Web","prefer":["Frontend"],"paths":["b.js"]}
        ]);
        f.rpc("team_route", p);
    } else {
        p["workers"] = json!(["Backend", "Frontend"]);
        f.rpc("team_propose", p);
    }
    let preview = read(&f, t);
    let a = &preview["assembly"];
    assert_eq!(a["worker_questions"], true);
    let policy = &a["execution_policy"];
    assert_eq!(policy["max_parallel"], 1);
    assert_eq!(policy["worker_context"], "task");
    assert_eq!(policy["max_worker_bytes"], 65536);
    assert_eq!(policy["workspace"], "git_worktree");
    assert_eq!(policy["order"], "critical_path");
    assert_eq!(f.launches(".codex"), calls);
    let start =
        json!({"thread":t,"version":preview["version"],"key":"launch","digest":a["digest"]});
    let id = f.replay("design_start_plan", start.clone())["id"]
        .as_i64()
        .unwrap();
    let gate = f.gate(id, "plan");
    let run = f.get("run", id);
    assert_eq!(run["team"], a["team"]);
    assert_eq!(run["goal"], a["goal"]);
    assert_eq!(run["worker_questions"], true);
    assert_eq!(&run["execution_policy"], policy);
    assert_eq!(&gate["execution_policy"], policy);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.get("task_workspaces", id)["items"], json!([]));

    f.approve(id);
    f.status(id, "awaiting_human");
    let report = f.get("execution_report", id);
    assert_eq!(report["enabled"], true);
    assert_eq!(&report["execution_policy"], policy);
    assert_eq!(report["by_provider"]["agy"]["errors"], 1);
    assert_eq!(report["by_task"]["a"]["calls"], 1);
    assert_eq!(report["by_task"]["b"]["calls"], 2);
    let usage = report.to_string();
    for private in [
        "BASE_A",
        "BASE_B",
        "module.exports",
        "node:test",
        "private discovery phrase",
    ] {
        assert!(!usage.contains(private));
    }
    let workspaces = f.get("task_workspaces", id);
    let items = workspaces["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    let task = items.iter().find(|v| v["task_id"] == "b").unwrap();
    assert_eq!(task["executor"], "Backend");
    let diff = f.rpc(
        "task_diff",
        json!({"id":id,"seq":task["seq"],"path":"b.js"}),
    );
    let patch = diff["diff"].as_str().unwrap();
    assert!(patch.contains("-// BASE_B") && patch.contains("+module.exports=2;"));
    let events = f.events(id);
    ordered(
        &events,
        &["workspace_merged", "tests_passed", "review_approved"],
    );
    assert!(
        events
            .iter()
            .any(|e| e["kind"] == "review_approved" && e["message"] == "Checked both merged files")
    );

    f.interrupt();
    f.launch().unwrap();
    let replay = f.rpc("design_start_plan", start);
    assert_eq!(replay["id"], id);
    assert_eq!(replay["replayed"], true);
    assert_eq!(f.get("execution_report", id), report);
    assert_eq!(f.get("task_workspaces", id), workspaces);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn discovery_rejects_invalid_limits_and_superseded_assembly_digests() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let mut p = approve(&f, t);
    let before = f.launches(".codex");
    // No explicit workers here. A valid recommendation would spend a Lead turn.
    p["execution_policy"] = json!({"max_worker_bytes":1023});
    assert!(f.try_rpc("team_propose", p.clone()).is_err());
    assert_eq!(read(&f, t)["version"], p["version"]);
    assert_eq!(f.launches(".codex"), before);

    p["workers"] = json!(["Backend", "Frontend"]);
    p["execution_policy"] = json!({"max_worker_bytes":65536});
    f.rpc("team_propose", p.clone());
    let mut previous = read(&f, t);
    for (key, field, value) in [
        (
            "limit",
            "execution_policy",
            json!({"max_worker_bytes":32768}),
        ),
        ("questions", "worker_questions", json!(true)),
    ] {
        p["version"] = previous["version"].clone();
        p["key"] = json!(key);
        p[field] = value;
        f.rpc("team_propose", p.clone());
        let current = read(&f, t);
        let stale = &previous["assembly"]["digest"];
        assert_ne!(current["assembly"]["digest"], *stale);
        // Use the latest version so rejection depends on the old digest.
        let start = json!({"thread":t,"version":current["version"],"key":format!("old-{key}"),"digest":stale});
        assert!(f.try_rpc("design_start_plan", start).is_err());
        previous = current;
    }
    assert_eq!(f.rpc("history", json!({})), json!([]));
    assert_eq!(f.launches(".codex"), before);
}

#[test]
fn discovery_lost_start_receipt_replays_one_link_after_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f);
    let mut p = approve(&f, t);
    p["execution_policy"] = json!({"max_parallel":1});
    f.rpc("team_propose", p);
    let preview = read(&f, t);
    let start = json!({"thread":t,"version":preview["version"],"key":"lost","digest":preview["assembly"]["digest"]});
    let mut socket = UnixStream::connect(f.home.join("state/core.sock")).unwrap();
    writeln!(
        socket,
        "{}",
        json!({"jsonrpc":"2.0","id":7,"method":"v1.design_start_plan","params":start})
    )
    .unwrap();
    // Observe the committed link on a second connection without consuming the receipt.
    let linked = f.wait("discovery_read", json!({"thread":t}), |v| {
        v["run_id"].is_number()
    });
    drop(socket);
    let id = linked["run_id"].as_i64().unwrap();
    f.gate(id, "plan");
    let lead_calls = f.launches(".codex");
    f.interrupt();
    f.launch().unwrap();
    let receipt = f.rpc("design_start_plan", start);
    assert_eq!(receipt["replayed"], true);
    assert_eq!(receipt["id"], id);
    let thread = read(&f, t);
    assert_eq!(thread["runs"].as_array().unwrap().len(), 1);
    assert_eq!(thread["runs"][0]["id"], id);
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 1);
    assert_eq!(f.get("run", id)["status"], "interrupted");
    assert_eq!(f.launches(".codex"), lead_calls);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn isolated_default_discovery_freezes_pins_before_plan() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    let t = open(&f);
    let proposal = approve(&f, t);
    f.rpc("team_propose", proposal.clone());
    let p = read(&f, t);
    let preview = &p["assembly"];
    let policy = &preview["execution_policy"];
    assert_eq!(policy["worker_artifacts"], true);
    assert_eq!(policy["workspace"], "isolated");
    assert_eq!(policy["worker_tools"]["versions"]["claude"], "offline 1.0");
    assert_eq!(f.rpc("team_propose", proposal)["replayed"], true);
    let start = json!({"thread":t,"key":"launch","version":4,"digest":preview["digest"]});
    let version = f.home.join(".claude/omni-check");
    std::fs::write(&version, "v2").unwrap();
    assert!(f.try_rpc("design_start_plan", start.clone()).is_err());
    assert_eq!(f.rpc("history", json!({})), json!([]));
    std::fs::remove_file(version).unwrap();
    let id = f.rpc("design_start_plan", start)["id"].as_i64().unwrap();
    assert_eq!(f.gate(id, "plan")["execution_policy"], *policy);
    f.cancel(id);
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn isolated_default_discovery_to_local_delivery_review() {
    let mut f = Fixture::new();
    let home = f.home.clone();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("/usr/bin/git")
            .env_clear()
            .env("HOME", &home)
            .env("PATH", "/usr/bin:/bin")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .current_dir(home.join("project"))
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "{args:?} {out:?}");
        String::from_utf8(out.stdout)
            .unwrap()
            .trim_end()
            .to_string()
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["add", "a.js", "b.js", "test.js"]);
    git(&["config", "--local", "user.name", "Test"]);
    git(&["config", "--local", "user.email", "test@example.invalid"]);
    git(&["commit", "-qm", "fixture"]);
    f.launch_workers(false).unwrap();
    let head = git(&["rev-parse", "HEAD"]);
    let before = git(&["status", "--porcelain"]);
    let t = open(&f);
    approve(&f, t);
    f.rpc("design_edit",json!({"thread":t,"version":3,"key":"edit","design":{"goal":"w5-claude","approach":"Two modules","acceptance":"Sum is 3"}}));
    let digest = read(&f, t)["design"]["digest"].clone();
    f.rpc(
        "design_decide",
        json!({"thread":t,"version":4,"key":"accept","digest":digest,"decision":"approve"}),
    );
    f.rpc("team_propose",json!({"thread":t,"version":5,"key":"pair","preset":"Pool","test":"test.js","workers":["Backend","Frontend"]}));
    let digest = read(&f, t)["assembly"]["digest"].clone();
    let id = f.rpc(
        "design_start_plan",
        json!({"thread":t,"version":6,"key":"start","digest":digest}),
    )["id"]
        .as_i64()
        .unwrap();
    f.approve(id);
    f.status(id, "awaiting_human");
    let changes = f.get("changes", id);
    f.rpc(
        "decide_candidate",
        json!({"id":id,"digest":changes["digest"],"accept":true}),
    );
    let ready = f.get("git_status", id);
    assert_eq!(ready["state"], "ready", "{ready}");
    assert_eq!(ready["head"], head);
    assert_eq!(ready["digest"], changes["digest"]);
    assert!(ready["tested_digest"].is_string());
    assert!(ready["project"].is_string());
    assert_eq!(git(&["status", "--porcelain"]), before);
    assert_eq!(git(&["branch", "--list"]), "* main");
}

/// The provider double exits with an error when a prompt of a run or of the team
/// choice contains the private phrase, so a finished run proves both prompts clean.
#[test]
fn k3b_lead_choice_starts_only_what_was_reviewed_and_keeps_the_talk_private() {
    let mut f = Fixture::new();
    let lead = f.team.iter_mut().find(|a| a.role == "lead").unwrap();
    lead.provider = "claude".into();
    lead.model.clear();
    lead.effort.clear();
    lead.fallback_clis = vec![omni_native::FallbackCli {
        provider: "codex".into(),
        model: String::new(),
        effort: String::new(),
    }];
    f.launch().unwrap();
    let t = open(&f);
    let mut request = approve(&f, t);
    f.rpc(
        "thread_note",
        json!({"thread":t,"version":3,"key":"note","text":"private discovery phrase"}),
    );
    assert_eq!(read(&f, t)["approved"], true);
    request["version"] = json!(4);
    // The conversation is with Codex and the saved Lead is Claude.
    assert!(f.try_rpc("team_propose", request.clone()).is_err());
    let lead = |v: &Value| {
        let team = v["assembly"]["team"].as_array().unwrap();
        team.iter().find(|a| a["role"] == "lead").unwrap().clone()
    };
    request["lead"] = json!("preset");
    request["workers"] = json!(["Backend", "Frontend"]);
    f.rpc("team_propose", request.clone());
    let first = read(&f, t);
    assert_eq!(lead(&first)["provider"], "claude");
    assert_eq!(lead(&first)["fallback_clis"][0]["provider"], "codex");
    request["lead"] = json!("conversation");
    request["version"] = first["version"].clone();
    request["key"] = json!("team-2");
    request.as_object_mut().unwrap().remove("workers");
    f.rpc("team_propose", request);
    let second = read(&f, t);
    assert_eq!(lead(&second)["provider"], "codex");
    assert!(
        lead(&second)["fallback_clis"]
            .as_array()
            .is_none_or(|v| v.is_empty())
    );
    assert_ne!(first["assembly"]["digest"], second["assembly"]["digest"]);

    let start = |digest: &Value, key: &str| json!({"thread":t,"key":key,"version":second["version"],"digest":digest});
    // The digest of the other choice is stale, and so is a preset saved since the review.
    let stale = start(&first["assembly"]["digest"], "stale");
    assert!(f.try_rpc("design_start_plan", stale).is_err());
    let mut changed = f.team.clone();
    changed[1].scope = "other.js".into();
    f.rpc("save_team", json!({"name":"Pool","team":changed}));
    let digest = &second["assembly"]["digest"];
    assert!(
        f.try_rpc("design_start_plan", start(digest, "changed"))
            .is_err()
    );
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    let id = f.rpc("design_start_plan", start(digest, "launch"))["id"]
        .as_i64()
        .unwrap();
    f.approve(id);
    f.status(id, "awaiting_human");
    assert!(f.launches(".claude") + f.launches(".gemini") > 0);
    assert_eq!(f.rpc("team", json!({"name":"Pool"})), json!(f.team));
    for view in [f.get("run", id), f.get("snapshot", id)] {
        assert!(!view.to_string().contains("private discovery phrase"));
    }
}
