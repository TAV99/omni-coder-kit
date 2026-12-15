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
    f.gate(id, "plan");
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("design_start_plan", start.clone())["replayed"], true);
    let mut other = start.clone();
    other["key"] = json!("second");
    assert!(f.try_rpc("design_start_plan", other).is_err());
    f.approve(id);
    f.status(id, "awaiting_human");
    assert_eq!(f.launches(".claude"), 2);
    assert_eq!(f.launches(".gemini"), 1);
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
