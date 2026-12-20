//! Lead P3. Keep private discussion, design review, team selection and plan approval separate.
use super::*;

#[test]
fn recommendation_cannot_publish_an_obsolete_preset() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "drift");
    let design = draft(&f, t);
    // Only the recommendation sees this worker model. The P15 double holds its reply.
    f.seed_catalog("claude", &["slow-discovery", "updated-model"]);
    f.team[1].model = "slow-discovery".into();
    let previous = assemble(&f, t, &design);
    let request =
        json!({"thread":t,"version":4,"key":"recommend","preset":"Pool","test":"test.js"});
    f.rpc("team_propose", request.clone());
    let pending = f.wait("discovery_read", json!({"thread":t}), |v| {
        v["pending"] == true && f.launches(".codex") == 3
    });
    assert!(pending["assembly"].is_null());
    assert!(f.try_rpc("design_start_plan", previous).is_err());
    f.team[1].model = "updated-model".into();
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    assert_eq!(
        f.rpc("discovery_read", json!({"thread":t}))["pending"],
        true
    );

    let failed = settled(&f, t);
    let entry = &failed["entries"][4];
    assert_eq!(entry["state"], "failed");
    assert_eq!(entry["output"], json!({"reason":"invalid_proposal"}));
    assert!(failed["assembly"].is_null() && failed["run_id"].is_null());
    assert_eq!(failed["design"], design["design"]);
    assert_eq!(failed["approved"], true);
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("team_propose", request)["replayed"], true);
    assert_eq!(settled(&f, t), failed);

    // Explicit selection uses the current preset without another provider turn.
    f.rpc(
        "team_propose",
        json!({"thread":t,"version":5,"key":"select","preset":"Pool",
        "test":"test.js","workers":["Frontend","Backend"]}),
    );
    let preview = settled(&f, t);
    let a = &preview["assembly"];
    assert_eq!(a["team"], json!(f.team));
    assert!(a.get("worker_questions").is_none() && a.get("execution_policy").is_none());
    assert_eq!(f.launches(".codex"), 3);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn shared_goal_limit_and_rejection_apply_to_the_exact_design_revision() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "design-size");
    let suffix = "\n\nThiết kế\nTwo modules\n\nTiêu chí nghiệm thu\nSum is three";
    let goal = "ệ".repeat(2600);
    let goal = format!("{goal}{}", "x".repeat(8192 - goal.len() - suffix.len()));
    let design = json!({"goal":goal,"approach":"Two modules","acceptance":"Sum is three"});
    let mut edit = json!({"thread":t,"version":0,"key":"edit","design":design});
    assert!(f.try_rpc("design_edit", edit.clone()).is_err());
    let initial = prompt(&f, t, "private discovery phrase");
    edit["version"] = json!(1);
    let mut oversized = edit.clone();
    oversized["design"]["goal"] = json!(format!("{goal}x"));
    let error = f.try_rpc("design_edit", oversized).unwrap_err();
    assert!(error.to_string().contains("8192"));
    assert_eq!(settled(&f, t), initial);
    f.rpc("design_edit", edit.clone());
    let first = settled(&f, t);
    let original = &first["design"]["digest"];
    let reject =
        json!({"thread":t,"version":2,"key":"reject","digest":original,"decision":"reject"});
    f.rpc("design_decide", reject.clone());
    assert!(settled(&f, t)["design"].is_null());

    // Identical content submitted again still needs its own decision.
    edit["version"] = json!(3);
    edit["key"] = json!("revise");
    f.rpc("design_edit", edit);
    let revised = settled(&f, t);
    let current = &revised["design"]["digest"];
    assert_ne!(current, original);
    let mut approve =
        json!({"thread":t,"version":4,"key":"approve","digest":original,"decision":"approve"});
    assert!(f.try_rpc("design_decide", approve.clone()).is_err());
    approve["digest"] = current.clone();
    f.rpc("design_decide", approve);
    assert_eq!(f.rpc("design_decide", reject)["replayed"], true);
    let reviewed = settled(&f, t);
    assert_eq!(reviewed["approved"], true);
    assert_eq!(reviewed["entries"][2]["input"]["decision"], "reject");
    assert!(reviewed["assembly"].is_null());
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    f.rpc(
        "team_propose",
        json!({"thread":t,"version":5,"key":"select","preset":"Pool",
        "test":"test.js","workers":["Backend","Frontend"]}),
    );
    let preview = settled(&f, t);
    assert_eq!(preview["assembly"]["goal"], format!("{goal}{suffix}"));
    assert_eq!(f.launches(".codex"), 1);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn late_design_receipts_cannot_restore_a_cancelled_proposal() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "late-design");
    prompt(&f, t, "private discovery phrase");
    let mut edit = json!({"thread":t,"version":1,"key":"local",
        "design":{"goal":"sum","approach":"slow-discovery","acceptance":"Sum is three"}});
    f.rpc("design_edit", edit.clone());
    let old = settled(&f, t);
    let proposal = json!({"thread":t,"version":2,"key":"redraft"});
    f.rpc("design_propose", proposal.clone());
    let pending = f.wait("discovery_read", json!({"thread":t}), |v| {
        v["pending"] == true && f.launches(".codex") == 2
    });
    assert!(pending["design"].is_null());
    edit["version"] = json!(3);
    edit["key"] = json!("replacement");
    edit["design"]["approach"] = json!("Local revision");
    assert!(f.try_rpc("design_edit", edit.clone()).is_err());
    f.rpc("discovery_cancel", json!({"thread":t,"version":3}));
    assert_eq!(settled(&f, t)["entries"][2]["state"], "cancelled");
    f.rpc("design_edit", edit);
    let revised = settled(&f, t);
    assert_ne!(old["design"]["digest"], revised["design"]["digest"]);
    assert_eq!(revised["approved"], false);
    assert_eq!(
        f.rpc("design_propose", proposal),
        json!({"thread":t,"version":3,"replayed":true})
    );
    assert_eq!(settled(&f, t), revised);
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn roster_preserves_shared_owners_reviewer_scope_and_pins() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "grants");
    let v = draft(&f, t);
    f.rpc(
        "design_decide",
        json!({"thread":t,"version":2,"key":"approve",
        "digest":v["design"]["digest"],"decision":"approve"}),
    );
    f.team[2].edit_files.push("a.js".into());
    let save = |f: &Fixture| json!({"name":"Pool","team":f.team});
    assert!(f.try_rpc("save_team", save(&f)).is_err());
    for worker in &mut f.team[1..=2] {
        worker.shared_files.push("a.js".into());
    }
    f.team[3].permission = "read".into();
    f.team[3].scope = "test.js".into();
    f.team[1].skills.push("api".into());
    f.team[1].skill_pins.insert("api".into(), "a".repeat(64));
    f.rpc("save_team", save(&f));
    let mut select = json!({"thread":t,"version":3,"key":"select","preset":"Pool",
        "test":"test.js","workers":["Backend"]});
    assert!(f.try_rpc("team_propose", select.clone()).is_err());
    select["workers"] = json!(["Frontend", "Backend"]);
    f.rpc("team_propose", select);
    let preview = settled(&f, t);
    assert_eq!(preview["assembly"]["team"], json!(f.team));
    f.team[1].skill_pins.insert("api".into(), "b".repeat(64));
    f.rpc("save_team", save(&f));
    assert!(
        f.try_rpc(
            "design_start_plan",
            json!({"thread":t,"version":4,"key":"start",
        "digest":preview["assembly"]["digest"]})
        )
        .is_err()
    );
    assert_eq!(settled(&f, t), preview);
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn simultaneous_receipt_recovery_creates_one_plan_without_releasing_workers() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "single-plan");
    let v = draft(&f, t);
    let mut start = assemble(&f, t, &v);
    let preview = settled(&f, t);
    // P3 uses a fresh preview with worker questions off, even after a previous opt-in.
    f.rpc(
        "team_propose",
        json!({"thread":t,"version":4,"key":"final","preset":"Pool",
        "test":"test.js","workers":["Frontend","Backend"],
        "execution_policy":{"worker_context":"task","max_parallel":2}}),
    );
    let reviewed = settled(&f, t);
    start["version"] = reviewed["version"].clone();
    for stale in [&v["design"]["digest"], &preview["assembly"]["digest"]] {
        start["digest"] = stale.clone();
        assert!(f.try_rpc("design_start_plan", start.clone()).is_err());
    }
    start["digest"] = reviewed["assembly"]["digest"].clone();
    let receipts: Vec<_> = race(&f, "design_start_plan", vec![start.clone(); 4])
        .into_iter()
        .map(Result::unwrap)
        .collect();
    let id = receipts[0]["id"].as_i64().unwrap();
    assert_eq!(
        receipts.iter().filter(|r| r["replayed"] == false).count(),
        1
    );
    assert!(receipts.iter().all(|r| r["id"] == id));
    let gate = f.gate(id, "plan");
    assert_eq!(
        gate["execution_policy"],
        reviewed["assembly"]["execution_policy"]
    );
    let linked = settled(&f, t);
    assert_eq!(linked["run_id"], id);
    assert_eq!(linked["runs"].as_array().unwrap().len(), 1);
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 1);
    assert!(
        f.try_rpc("approve_plan", json!({"id":id,"version":linked["version"]}))
            .is_err()
    );
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    let approve = json!({"id":id,"version":gate["version"]});
    f.rpc("approve_plan", approve.clone());
    assert!(f.try_rpc("approve_plan", approve).is_err());
    f.status(id, "awaiting_human");
    assert_eq!(
        f.rpc("design_start_plan", start),
        json!({"id":id,"replayed":true})
    );
    assert_eq!(f.changed_projects(), 0);
}
