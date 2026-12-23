use super::*;
use std::sync::{Barrier, Mutex, atomic::Ordering};

type Entry = (String, String, String, String);
type Log = Vec<Entry>;

fn plan() -> String {
    json!({"tasks":[
        {"id":"a","worker":"Backend","task":"first","depends_on":[],"writes":[]},
        {"id":"b","worker":"Frontend","task":"second","depends_on":[],"writes":[]},
        {"id":"c","worker":"Backend","task":"compose","depends_on":["a","b"],"writes":[]}
    ]})
    .to_string()
}

fn exercise(team: &[Agent], cancel: &AtomicBool, invoke: &Invoke<'_>) -> (Result<Merged>, Log) {
    let events = Mutex::new(vec![(
        "plan".into(),
        "Lead".into(),
        "task_graph".into(),
        plan(),
    )]);
    let mut graph = Graph::parse(&plan(), team).unwrap();
    graph.bind_base(hash("test-base"));
    let inputs = team
        .iter()
        .map(|a| (a.name.as_str(), "{}".into()))
        .collect();
    let result = graph.execute(&Round {
        routes: &Default::default(),
        correction_target: vec![],
        answer: &|_| {},
        interactive: None,
        team,
        inputs: &inputs,
        goal: "feature",
        stage: "cook",
        guidance: "",
        attempt: 1,
        feedback: "",
        prior: &HashMap::new(),
        cancel,
        invoke,
        emit: &|p, a, k, m| {
            events
                .lock()
                .unwrap()
                .push((p.into(), a.into(), k.into(), m.into()))
        },
    });
    (result, events.into_inner().unwrap())
}

fn replay(team: &[Agent], log: &[Entry]) -> Result<Replay> {
    let mut tracker = Replay::default();
    for (p, a, k, m) in log {
        tracker.record(team, p, a, k, m)?;
    }
    Ok(tracker)
}

#[test]
fn quota_replans_a_parallel_failure_without_repeating_the_completed_sibling() {
    let team = crate::default_team();
    let ready = Barrier::new(2);
    let (result, log) = exercise(&team, &AtomicBool::new(false), &|a, p| {
        if a.role == "lead" {
            assert!(p.contains("quota") && !p.contains("PRIVATE"));
            return Ok(
                json!({"changes":[{"id":"b","worker":"Backend","depends_on":["a"]}]}).to_string(),
            );
        }
        if a.name == "Frontend" {
            ready.wait();
            bail!("CLI usage limit reached PRIVATE")
        }
        if p.contains("\"id\":\"a\"") {
            ready.wait();
        } else {
            assert!(p.contains("first done"));
        }
        Ok(json!({"summary":"first done","files":[]}).to_string())
    });
    assert!(result.is_ok(), "{:?}", result.err());
    assert_eq!(log.iter().filter(|e| e.2 == "task_started").count(), 4);
    assert!(!format!("{log:?}").contains("PRIVATE"));
    let tracker = replay(&team, &log).unwrap();
    tracker.verify(&Files::new()).unwrap();
    let view = tracker.view(1, "awaiting_human");
    assert_eq!(view["revision"], 1);
    assert_eq!(view["tasks"][1]["executor"], "Backend");
    assert_eq!(view["tasks"][1]["depends_on"], json!(["a"]));
    let mut forged = log.clone();
    forged.retain(|e| e.2 != "graph_revised");
    assert!(replay(&team, &forged).is_err());
}

#[test]
fn cancellation_exhaustion_and_invalid_revisions_stop_before_review() {
    let team = crate::default_team();
    for (mode, revisions) in [
        ("cancel", 0),
        ("cycle", 0),
        ("reviewer", 0),
        ("finished", 0),
        ("exhaust", 2),
    ] {
        let cancel = AtomicBool::new(false);
        let (result, log) = exercise(&team, &cancel, &|a, p| {
            if a.role == "lead" {
                let change = match mode {
                    "cycle" => json!({"id":"b","worker":"Backend","depends_on":["c"]}),
                    "reviewer" => json!({"id":"b","worker":"Review"}),
                    "finished" => json!({"id":"a","worker":"Frontend"}),
                    _ => {
                        json!({"id":"b","worker":if p.contains("\"revision\":1"){"Frontend"}else{"Backend"}})
                    }
                };
                return Ok(json!({"changes":[change]}).to_string());
            }
            if p.contains("\"id\":\"b\"") {
                if mode == "cancel" {
                    cancel.store(true, Ordering::SeqCst);
                }
                bail!("timeout")
            }
            Ok(json!({"summary":"ok","files":[]}).to_string())
        });
        assert!(result.is_err());
        assert_eq!(
            log.iter().filter(|e| e.2 == "graph_revised").count(),
            revisions,
            "{mode}"
        );
        assert!(!log.iter().any(|e| e.2 == "workspace_merged"));
        if mode == "exhaust" {
            let tracker = replay(&team, &log).unwrap();
            assert_eq!(tracker.view(1, "failed")["retries_remaining"], 0);
        }
    }
}

#[test]
fn quota_errors_are_classified_across_cli_event_formats() {
    for (provider, reply) in [
        (
            "codex",
            json!({"type":"turn.failed","error":{"message":"You've hit your usage limit PRIVATE"}}),
        ),
        (
            "agy",
            json!({"event":"result","result":{"status":"FAILED","error":"RESOURCE_EXHAUSTED PRIVATE"}}),
        ),
    ] {
        let err = crate::provider::cli_reply(provider, &reply.to_string())
            .unwrap_err()
            .to_string();
        assert!(
            err.contains("usage limit") && !err.contains("PRIVATE"),
            "{err}"
        );
    }
}

#[test]
fn a_quota_cannot_authorize_other_scopes_or_fall_back_to_the_same_provider() {
    for mode in ["scope", "provider", "api", "reviewer", "self", "duplicate"] {
        let mut team = crate::default_team();
        for a in &mut team[1..3] {
            a.permission = "read".into();
            a.scope = format!("{}.py", a.name);
        }
        match mode {
            "provider" => {
                team[1].provider = team[2].provider.clone();
                team[2].fallback_workers = vec!["Backend".into()];
            }
            "api" => {
                team[1].connection = "api".into();
                team[1].model = "model".into();
                team[2].fallback_workers = vec!["Backend".into()];
            }
            "reviewer" => team[2].fallback_workers = vec!["Review".into()],
            "self" => team[2].fallback_workers = vec!["Frontend".into()],
            "duplicate" => team[2].fallback_workers = vec!["Backend".into(), "Backend".into()],
            _ => {}
        }
        if !matches!(mode, "scope" | "provider") {
            assert!(crate::validate_team(&team).is_err(), "{mode}");
            continue;
        }
        crate::validate_team(&team).unwrap();
        let (result, log) = exercise(&team, &AtomicBool::new(false), &|a, _| {
            if a.name == "Frontend" {
                bail!("usage limit");
            }
            assert_eq!(a.name, "Backend");
            Ok(json!({"summary":"done","files":[]}).to_string())
        });
        assert!(
            result
                .err()
                .unwrap()
                .to_string()
                .contains("No authorized CLI worker")
        );
        let tracker = replay(&team, &log).unwrap();
        let view = tracker.view(1, "failed");
        assert_eq!(view["tasks"][0]["status"], "completed");
        assert_eq!(view["tasks"][2]["status"], "blocked");
        assert_eq!(view["tasks"][1]["reason"], "quota");
        assert!(tracker.verify(&Files::new()).is_err());
    }
}

#[test]
fn invalidating_any_root_also_invalidates_all_of_its_descendants() {
    let team = crate::default_team();
    let mut graph = Graph::parse(&plan(), &team).unwrap();
    graph.tasks.push(Task {
        id: "d".into(),
        worker: "Frontend".into(),
        task: "finalize".into(),
        depends_on: vec!["c".into()],
        writes: vec![],
    });
    let invalid = graph.invalidated(&["b".into()]).unwrap();
    assert_eq!(invalid, HashSet::from(["b".into(), "c".into(), "d".into()]));
    for bad in [vec![], vec!["a".into(), "a".into()], vec!["unknown".into()]] {
        assert!(graph.invalidated(&bad).is_err());
    }
}

#[test]
fn a_restart_preserves_the_validated_executor_of_a_completed_fallback() {
    let team = crate::default_team();
    let (_, mut log) = exercise(&team, &AtomicBool::new(false), &|agent, _| match agent
        .name
        .as_str()
    {
        "Frontend" => bail!("usage limit"),
        "Lead" => Ok(json!({"changes":[{"id":"b","worker":"Backend"}]}).to_string()),
        _ => Ok(json!({"summary":"done","files":[]}).to_string()),
    });
    let stop = log
        .iter()
        .position(|e| e.2 == "task_started" && e.3.contains("\"id\":\"c\""))
        .unwrap();
    log.truncate(stop);
    let mut graph = replay(&team, &log).unwrap().resume().unwrap();
    assert_eq!(graph.executor(&graph.tasks[1]), "Backend");
    let mut retry = log[..1].to_vec();
    let events = Mutex::new(Vec::new());
    let inputs = team
        .iter()
        .map(|a| (a.name.as_str(), "{}".into()))
        .collect();
    graph
        .execute(&Round {
            routes: &Default::default(),
            correction_target: vec![],
            answer: &|_| {},
            interactive: None,
            team: &team,
            inputs: &inputs,
            goal: "feature",
            stage: "cook",
            guidance: "",
            attempt: 1,
            feedback: "",
            prior: &HashMap::new(),
            cancel: &AtomicBool::new(false),
            emit: &|p, a, k, m| {
                events
                    .lock()
                    .unwrap()
                    .push((p.into(), a.into(), k.into(), m.into()))
            },
            invoke: &|a, p| {
                assert!(a.name == "Backend" && p.contains("\"id\":\"c\""));
                Ok(json!({"summary":"combined","files":[]}).to_string())
            },
        })
        .unwrap();
    retry.extend(events.into_inner().unwrap());
    // Stop immediately after workspace_opened. The child only has digests.
    let mut interrupted = replay(&team, &retry[..2]).unwrap();
    assert!(interrupted.missing_restores());
    interrupted
        .fill_restores(replay(&team, &log).unwrap())
        .unwrap();
    assert!(!interrupted.missing_restores());
    let saved = interrupted.recover().unwrap();
    assert_eq!(saved.checkpoint_tasks(), ["a", "b"]);
    assert_eq!(saved.executor(&saved.tasks[1]), "Backend");
    assert_eq!(retry.iter().filter(|e| e.2 == "task_reused").count(), 2);
    replay(&team, &retry)
        .unwrap()
        .verify(&Files::new())
        .unwrap();
}

#[test]
fn invalid_worker_json_gets_a_clean_retry_and_cannot_forge_replay() {
    let team = crate::default_team();
    let (result, log) = exercise(&team, &AtomicBool::new(false), &|a, p| {
        if a.role == "lead" {
            assert!(p.contains("invalid_output") && !p.contains("PRIVATE"));
            return Ok(json!({"changes":[{"id":"b","worker":"Backend"}]}).to_string());
        }
        if a.name == "Frontend" {
            return Ok("PRIVATE".into());
        }
        if p.contains("\"id\":\"b\"") {
            assert!(p.contains("invalid_output") && !p.contains("PRIVATE"));
        }
        Ok(json!({"summary":"done","files":[]}).to_string())
    });
    assert!(result.is_ok());
    assert!(!format!("{log:?}").contains("PRIVATE"));
    for field in ["revision", "retries_remaining", "worker", "output"] {
        let mut forged = log.clone();
        let event = forged
            .iter_mut()
            .find(|e| {
                e.2 == if field == "output" {
                    "task_completed"
                } else {
                    "graph_revised"
                }
            })
            .unwrap();
        let mut v: Value = serde_json::from_str(&event.3).unwrap();
        match field {
            "worker" => v["changes"][0]["worker"] = json!("Review"),
            "output" => v["checkpoint"]["output"]["summary"] = json!("tampered"),
            _ => v[field] = json!(10),
        }
        event.3 = v.to_string();
        assert!(replay(&team, &forged).is_err(), "{field}");
    }
}

#[test]
fn graph_exposes_serialized_waves_and_only_unfinished_prerequisites() {
    let team = crate::default_team();
    let mut tracker = Replay::default();
    tracker
        .record(&team, "plan", "Lead", "task_graph", &plan())
        .unwrap();
    let view = tracker.view(1, "running");
    assert_eq!(view["tasks"][2]["blocked_by"], json!(["a", "b"]));
    assert_eq!(
        view["waves"],
        json!([{"wave":1,"tasks":["a","b"]},{"wave":2,"tasks":["c"]}])
    );
    tracker
        .record(
            &team,
            "cook",
            "Core",
            "workspace_opened",
            &json!({"attempt":1,"base":"snapshot"}).to_string(),
        )
        .unwrap();
    tracker
        .record(
            &team,
            "cook",
            "Backend",
            "task_started",
            &json!({"id":"a","wave":1}).to_string(),
        )
        .unwrap();
    tracker
        .record(
            &team,
            "cook",
            "Backend",
            "task_completed",
            &json!({"id":"a","summary":"ok","files":{}}).to_string(),
        )
        .unwrap();
    assert_eq!(
        tracker.view(1, "running")["tasks"][2]["blocked_by"],
        json!(["b"])
    );
}

fn p13_fixture() -> (Vec<Agent>, Graph, Files, Value) {
    let mut team = crate::default_team();
    team[2].permission = "edit".into();
    team[2].scope = "one.js".into();
    team[2].edit_files = vec!["two.js".into()];
    let mut before: Value = serde_json::from_str(&plan()).unwrap();
    before["tasks"][1]["writes"] = json!(["one.js", "two.js"]);
    before["tasks"][1]["depends_on"] = json!(["a"]);
    let graph = Graph::parse(&before.to_string(), &team).unwrap();
    let done = Files::from([("a".into(), hash("checkpoint"))]);
    let split = json!({"reason":"Separate the modules","tasks":[before["tasks"][0],
        {"id":"b1","worker":"Frontend","task":"first module","depends_on":["a"],"writes":["one.js"]},
        {"id":"b2","worker":"Frontend","task":"second module","depends_on":["b1"],"writes":["two.js"]},
        {"id":"c","worker":"Backend","task":"compose","depends_on":["b2"],"writes":[]}
    ],"replaced":{"b":["b1","b2"]}});
    (team, graph, done, split)
}

#[test]
fn p13_replan_split() -> Result<()> {
    let (team, mut g, done, split) = p13_fixture();
    g.routing.revision = 1;
    let (next, preview) = g.replacement(&team, &done, &split)?;
    assert_eq!(preview["retained"], json!(["a"]));
    assert_eq!(preview["invalidated"], json!(["b", "c"]));
    assert_eq!(preview["changed"], json!(["c"]));
    let next = next.unwrap();
    assert_eq!(next.graph_version(), 2);
    assert_eq!(next.routing.revision, 1);
    assert_eq!(next.waves()?.len(), 4);
    assert_ne!(next.structural_base(&done), g.structural_base(&done));
    assert_ne!(g.structural_base(&done), g.structural_base(&Files::new()));
    let mut merge = json!({"tasks":g.tasks,"reason":"merge","replaced":{"b1":["b"],"b2":["b"]}});
    assert!(next.replacement(&team, &done, &merge).is_err());
    merge["tasks"][1]["id"] = json!("merged");
    merge["tasks"][2]["depends_on"] = json!(["merged"]);
    merge["replaced"] = json!({"b1":["merged"],"b2":["merged"]});
    let merged = next.replacement(&team, &done, &merge)?.0.unwrap();
    assert_eq!(merged.graph_version(), 3);
    assert!(merged.replacement(&team, &done, &split).is_err());
    Ok(())
}

#[test]
fn p13_replan_invalid() {
    let (team, g, done, split) = p13_fixture();
    for (pointer, value) in [
        ("/tasks/0/task", json!("edited completed output")),
        ("/tasks/1/depends_on", json!(["c"])),
        ("/tasks/2/writes", json!([])),
        ("/tasks/2/id", json!("b1")),
        ("/replaced", json!({})),
        ("/replaced/b", json!(["b1"])),
        ("/replaced/b", json!(["b2", "b2"])),
    ] {
        let mut bad = split.clone();
        *bad.pointer_mut(pointer).unwrap() = value;
        assert!(g.replacement(&team, &done, &bad).is_err(), "{bad}");
    }
    for field in ["roles", "tools", "test", "suite", "grants"] {
        let mut bad = split.clone();
        bad[field] = json!("new permission");
        let (next, preview) = g.replacement(&team, &done, &bad).unwrap();
        assert!(next.is_none());
        assert_eq!(preview["requires_new_run"], true);
    }
    let mut expanded = split;
    expanded["tasks"][1]["writes"] = json!(["one.js", "other.js"]);
    let (next, preview) = g.replacement(&team, &done, &expanded).unwrap();
    assert!(next.is_none());
    assert_eq!(preview["requires_new_run"], true);
    assert_eq!(g.graph_version(), 1);
}

#[test]
fn p13_replan_replay_revalidates_evidence() -> Result<()> {
    let (team, mut g, done, split) = p13_fixture();
    g.bind_base("base".into());
    let req = json!({"request_id":"r1","version":1,"text":"split","key_digest":hash("request")});
    let (_, gate) = g.proposal(&team, &done, &req, &split)?;
    let decision = json!({"request_id":"r1","version":1,"decision":"accept","graph_version":2,
        "proposal_digest":gate["proposal_digest"],"base_digest":gate["base_digest"],
        "replaced":gate["replaced"],"added":gate["added"],"key_digest":hash("decision")});
    let replay = |key: &str, enabled: bool| -> Result<Replay> {
        let mut log = Replay::for_job(1, enabled, None);
        log.record(&team, "plan", "Lead", "task_graph", &json!(g).to_string())?;
        log.record(
            &team,
            "cook",
            "Core",
            "workspace_opened",
            r#"{"attempt":1,"base":"base"}"#,
        )?;
        log.record(
            &team,
            "cook",
            "Backend",
            "task_started",
            r#"{"id":"a","wave":1}"#,
        )?;
        log.record(&team, "cook", "Human", "replan_requested", &req.to_string())?;
        assert!(
            log.record(&team, "cook", "Lead", "replan_proposed", &gate.to_string())
                .is_err()
        );
        let completed = json!({"id":"a","files":{},"summary":"done","checkpoint":{"key":key,"output":{"summary":"done","files":[]}}});
        log.record(
            &team,
            "cook",
            "Backend",
            "task_completed",
            &completed.to_string(),
        )?;
        Ok(log)
    };
    assert!(replay(&done["a"], false).is_err());
    assert!(
        replay(&hash("changed"), true)?
            .record(&team, "cook", "Lead", "replan_proposed", &gate.to_string())
            .is_err()
    );
    let mut log = replay(&done["a"], true)?;
    log.record(
        &team,
        "cook",
        "Core",
        "quota_wait_started",
        r#"{"wait_id":"w1"}"#,
    )?;
    assert!(
        log.record(&team, "cook", "Lead", "replan_proposed", &gate.to_string())
            .is_err()
    );
    log.record(
        &team,
        "cook",
        "Core",
        "quota_wait_ended",
        r#"{"wait_id":"w1","state":"resumed"}"#,
    )?;
    let mut altered = gate.clone();
    altered["tasks"][1]["task"] = json!("changed");
    assert!(
        log.record(
            &team,
            "cook",
            "Lead",
            "replan_proposed",
            &altered.to_string()
        )
        .is_err()
    );
    assert!(
        log.record(
            &team,
            "cook",
            "Backend",
            "replan_proposed",
            &gate.to_string()
        )
        .is_err()
    );
    log.record(&team, "cook", "Lead", "replan_proposed", &gate.to_string())?;
    assert!(
        log.record(
            &team,
            "cook",
            "Frontend",
            "task_started",
            r#"{"id":"b","wave":2}"#
        )
        .is_err()
    );
    assert!(
        log.record(
            &team,
            "cook",
            "Lead",
            "replan_applied",
            &decision.to_string()
        )
        .is_err()
    );
    for field in [
        "proposal_digest",
        "base_digest",
        "graph_version",
        "replaced",
    ] {
        let mut bad = decision.clone();
        bad[field] = json!("wrong");
        assert!(
            log.record(&team, "cook", "Human", "replan_applied", &bad.to_string())
                .is_err()
        );
    }
    log.record(
        &team,
        "cook",
        "Human",
        "replan_applied",
        &decision.to_string(),
    )?;
    assert!(
        log.record(
            &team,
            "cook",
            "Human",
            "replan_applied",
            &decision.to_string()
        )
        .is_err()
    );
    assert!(log.verify(&Files::new()).is_err());
    assert_eq!(log.view(1, "running")["graph_version"], 2);
    Ok(())
}

#[test]
fn signed_out_worker_stops_recovery_and_names_the_cli() {
    let team = crate::default_team();
    let (result, log) = exercise(&team, &AtomicBool::new(false), &|a, p| {
        assert_ne!(a.role, "lead", "a signed-out CLI must not trigger a replan");
        if p.contains("\"id\":\"b\"") {
            bail!("Check CLI sign-in")
        }
        Ok(json!({"summary":"first done PRIVATE","files":[]}).to_string())
    });
    let error = result.err().expect("signed-out run must fail").to_string();
    assert!(
        error.starts_with("Check CLI sign-in for agy, then retry the run"),
        "{error}"
    );
    assert!(error.contains("\"b\":\"auth_required\""), "{error}");
    let failure = log
        .iter()
        .find(|e| e.2 == "task_failed")
        .expect("task_failed");
    assert_eq!(failure.1, "Frontend");
    assert_eq!(
        failure.3,
        json!({"id":"b","reason":"auth_required"}).to_string()
    );
    assert!(
        !log.iter()
            .any(|e| e.2 == "replan_requested" || e.2 == "graph_revised")
    );
    assert!(!log.iter().any(|e| e.2 == "workspace_merged"));
    assert!(!error.contains("PRIVATE"));
    let tracker = replay(&team, &log).unwrap();
    assert_eq!(tracker.view(1, "failed")["retries_remaining"], 2);
}

#[test]
fn execution_recomputes_waves_with_policy_after_structural_change() -> Result<()> {
    let (team, mut graph, done, mut split) = p13_fixture();
    split["tasks"][3]["depends_on"] = json!(["a"]);
    let (_, parallel) = graph.replacement(&team, &done, &split)?;
    assert_eq!(parallel["remaining_waves"], json!([["b1", "c"], ["b2"]]));
    let policy = serde_json::from_value(json!({"max_parallel":1}))?;
    graph.bind_policy(&team, Some(&policy))?;
    let (next, serial) = graph.replacement(&team, &done, &split)?;
    assert_eq!(serial["remaining_waves"], json!([["b1"], ["b2"], ["c"]]));
    assert_eq!(next.unwrap().depths()["b1"], 2);
    Ok(())
}

#[test]
fn worktree_failure_keeps_read_only_sibling_and_stops_reassignment() -> Result<()> {
    let mut team = crate::default_team();
    team[2].permission = "edit".into();
    team[2].scope = "missing.js".into();
    let plan = json!({"tasks":[
        {"id":"a","worker":"Backend","task":"analyze","depends_on":[],"writes":[]},
        {"id":"b","worker":"Frontend","task":"edit","depends_on":[],"writes":["missing.js"]}
    ]})
    .to_string();
    let mut graph = Graph::parse(&plan, &team)?;
    let policy = serde_json::from_value(json!({"workspace":"git_worktree"}))?;
    graph.bind_policy(&team, Some(&policy))?;
    graph.bind_base(hash("base"));
    let events = Mutex::new(Log::new());
    // The frozen editor snapshot is missing its destination. Never fall
    // back to the user's filesystem to fill the gap.
    let inputs = HashMap::from([("Backend", "{}".into()), ("Frontend", "{}".into())]);
    let result = graph.execute(&Round {
        routes: &Default::default(),
        correction_target: vec![],
        answer: &|_| {},
        interactive: None,
        team: &team,
        inputs: &inputs,
        goal: "test",
        stage: "cook",
        guidance: "",
        attempt: 1,
        feedback: "",
        prior: &HashMap::new(),
        cancel: &AtomicBool::new(false),
        invoke: &|agent, _| {
            let files = match agent.name.as_str() {
                "Backend" => json!([]),
                "Frontend" => json!([{"path":"missing.js","content":"example"}]),
                _ => panic!("Local workspace errors must not spend a Lead turn"),
            };
            Ok(json!({"summary":"ok","files":files}).to_string())
        },
        emit: &|p, a, k, m| {
            events
                .lock()
                .unwrap()
                .push((p.into(), a.into(), k.into(), m.into()))
        },
    });
    let error = result
        .err()
        .context("Expected a workspace failure")?
        .to_string();
    assert_eq!(
        error,
        r#"Task workspace verification failed ({"b":"workspace_failed"})"#
    );
    let mut replay = Replay::for_job(1, false, Some(policy));
    replay.record(&team, "plan", "Lead", "task_graph", &plan)?;
    for (phase, agent, kind, msg) in events.into_inner().unwrap() {
        assert!(!matches!(
            kind.as_str(),
            "workspace_merged" | "replan_requested"
        ));
        replay.record(&team, &phase, &agent, &kind, &msg)?;
    }
    assert_eq!(replay.resume().unwrap().checkpoint_tasks(), ["a"]);
    Ok(())
}
