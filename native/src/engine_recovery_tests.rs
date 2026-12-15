//! Restart a real SQLite store at a partial wave boundary. Only the CLI turns
//! are scripted. Core builds the new workspace, runs Node and settles the job.
use super::*;
use crate::store::{Job, Started, Store};
use serde_json::json;
use std::{fs, sync::Mutex};

#[test]
fn explicit_retry_reuses_only_a_matching_interrupted_snapshot() {
    let home = crate::private_scratch().unwrap();
    let project = crate::private_scratch().unwrap();
    let root = project.path().canonicalize().unwrap();
    fs::write(root.join("a.js"), "module.exports=0;").unwrap();
    fs::write(root.join("b.js"), "module.exports=0;").unwrap();
    fs::write(root.join("test.js"),"const test=require('node:test');test('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));").unwrap();
    let mut team = crate::default_team();
    for (agent, path) in team[1..3].iter_mut().zip(["a.js", "b.js"]) {
        agent.permission = "edit".into();
        agent.scope = path.into();
    }
    let mut db = Store::open(home.path()).unwrap();
    for mode in ["initial", "changed-grant", "changed-base", "same"] {
        let mut roster = team.clone();
        if mode == "changed-grant" {
            roster[1].fallback_workers.push("Frontend".into());
        }
        fs::write(
            root.join("a.js"),
            if mode == "changed-base" {
                "module.exports=99;"
            } else {
                "module.exports=0;"
            },
        )
        .unwrap();
        let job = Job {
            interactive: false,
            interactive_questions: false,
            worker_questions: false,
            execution_policy: None,
            structural_replans: false,
            lead_notes: Vec::new(),
            local_tools: false,
            manual_recovery: false,
            key: mode.into(),
            project: root.clone(),
            goal: "sum".into(),
            team: roster,
            coordinated: true,
            rehearsal: false,
            test: Some("test.js".into()),
            allow_paid: false,
            parent: (mode != "initial").then_some(1),
            share_handoff: false,
        };
        let Started::New(launch) = db.start(job, true).unwrap() else {
            panic!()
        };
        let id = launch.id;
        let log = Mutex::new(Vec::new());
        let result = execute(
            &root,
            Brief {
                quota: None,
                source: None,
                interactive: None,
                coordinated: true,
                goal: "sum",
                test: Some("test.js"),
                handoff: "",
                resume: launch.resume,
            },
            &launch.job.team,
            false,
            &AtomicBool::new(false),
            &|p, a, k, m| {
                log.lock().unwrap().push((
                    p.to_string(),
                    a.to_string(),
                    k.to_string(),
                    m.to_string(),
                ))
            },
            &|a, _| {
                assert_eq!(a.connection, "cli");
                match a.role.as_str() {
                    "lead" => {
                        assert_ne!(mode, "same");
                        Ok(json!({"tasks":[
                        {"id":"a","worker":"Backend","task":"first","depends_on":[],"writes":["a.js"]},
                        {"id":"b","worker":"Frontend","task":"second","depends_on":[],"writes":["b.js"]}
                    ]}).to_string())
                    }
                    "reviewer" => Ok(json!({"verdict":"APPROVE","notes":"sum tested"}).to_string()),
                    _ => {
                        let (path, n) = if a.name == "Backend" {
                            assert_ne!(mode, "same");
                            ("a.js", 1)
                        } else {
                            if mode == "initial" {
                                bail!("quota exceeded");
                            }
                            ("b.js", 2)
                        };
                        Ok(json!({"summary":"ok","files":[{"path":path,"content":format!("module.exports={n};")}]}).to_string())
                    }
                }
            },
        );
        let log = log.into_inner().unwrap();
        for (p, a, k, m) in &log {
            db.update(id, p, a, k, m).unwrap();
        }
        if mode == "initial" {
            assert!(result.is_err());
            drop(db);
            db = Store::open(home.path()).unwrap();
            let view = db.graph(id).unwrap();
            assert_eq!(view["status"], "interrupted");
            assert_eq!(view["tasks"][0]["status"], "completed");
            assert_eq!(view["tasks"][1]["reason"], "quota");
            continue;
        }
        assert!(result.is_ok(), "{mode}: {result:?}");
        assert_eq!(
            log.iter().filter(|e| e.2 == "task_reused").count(),
            usize::from(mode == "same")
        );
        for kind in ["tests_passed", "review_approved"] {
            assert_eq!(log.iter().filter(|e| e.2 == kind).count(), 1);
        }
        db.finish(id, result).unwrap();
        assert_eq!(db.run(id).unwrap()["status"], "awaiting_human");
        assert_eq!(db.graph(id).unwrap()["tasks"][0]["reused"], mode == "same");
    }
    assert_eq!(
        fs::read_to_string(root.join("a.js")).unwrap(),
        "module.exports=0;"
    );
}

#[test]
fn recovery_survives_a_second_crash_before_restored_outputs_are_republished() {
    let home = crate::private_scratch().unwrap();
    let project = crate::private_scratch().unwrap();
    let root = project.path().canonicalize().unwrap();
    let mut db = Store::open(home.path()).unwrap();
    let job = Job {
        interactive: false,
        interactive_questions: false,
        worker_questions: false,
        execution_policy: None,
        structural_replans: false,
        lead_notes: Vec::new(),
        local_tools: false,
        manual_recovery: false,
        key: "parent".into(),
        project: root.clone(),
        goal: "Review".into(),
        team: crate::default_team(),
        coordinated: false,
        rehearsal: true,
        test: None,
        allow_paid: false,
        parent: None,
        share_handoff: false,
    };
    let digest = current_digest(&job).unwrap();
    let tasks=json!(["Backend","Frontend"].iter().map(|name|json!({"id":name,"worker":name,"task":"analysis","depends_on":[],"writes":[]})).collect::<Vec<_>>());
    let checkpoint = json!({"digest":digest,"tasks":tasks}).to_string();
    let Started::New(first) = db.start(job, true).unwrap() else {
        panic!()
    };
    db.update(first.id, "plan", "Core", "session_plan", &checkpoint)
        .unwrap();
    for name in ["Backend", "Frontend"] {
        db.update(first.id, "plan", name, "assignment", "analysis")
            .unwrap();
        db.update(first.id, "cook", name, "proposal", "first version")
            .unwrap();
    }
    drop(db);
    let mut db = Store::open(home.path()).unwrap();
    let mut saved = db.recovery(first.id).unwrap();
    saved.preflight();
    let Started::New(child) = db.recover(saved, "child".into(), true).unwrap() else {
        panic!()
    };
    db.update(child.id, "plan", "Core", "session_plan", &checkpoint)
        .unwrap();
    db.update(child.id, "cook", "Backend", "proposal", "first version")
        .unwrap();
    drop(db);
    let mut db = Store::open(home.path()).unwrap();
    let mut saved = db.recovery(child.id).unwrap();
    saved.preflight();
    assert_eq!(
        json!(saved.status)["checkpoint_tasks"],
        json!(["Backend", "Frontend"])
    );
    let Started::New(last) = db.recover(saved, "last".into(), true).unwrap() else {
        panic!()
    };
    let events = Mutex::new(Vec::new());
    let last_id = last.id;
    let result = run_job(
        *last,
        home.path(),
        &AtomicBool::new(false),
        &|p, a, k, m| {
            events
                .lock()
                .unwrap()
                .push((p.to_owned(), a.to_owned(), k.to_owned(), m.to_owned()))
        },
        None,
        &std::sync::Arc::default(),
    );
    let events = events.into_inner().unwrap();
    assert_eq!(
        events.iter().filter(|e| e.2 == "proposal_reused").count(),
        2
    );
    for (p, a, k, m) in events {
        db.update(last_id, &p, &a, &k, &m).unwrap();
    }
    db.finish(last_id, result).unwrap();
    assert_eq!(db.run(last_id).unwrap()["status"], "awaiting_human");
}
