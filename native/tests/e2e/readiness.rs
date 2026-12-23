//! Lead desktop contracts exercised through disposable, CLI-only services.
use super::*;
use std::io::{BufRead, BufReader};
use std::time::Duration;

fn settled(f: &Fixture, thread: i64) -> Value {
    f.wait("discovery_read", json!({"thread":thread}), |v| {
        v["pending"] == false
    })
}

fn open(f: &Fixture, key: &str) -> i64 {
    f.rpc(
        "discovery_open",
        json!({"project":f.home.join("project"),"provider":"codex","key":key}),
    )["thread"]
        .as_i64()
        .unwrap()
}

fn send_raw(f: &Fixture, request: &Value) -> UnixStream {
    f.preflight().unwrap();
    let mut s = UnixStream::connect(f.home.join("state/core.sock")).unwrap();
    s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    writeln!(s, "{request}").unwrap();
    s
}

fn frame(f: &Fixture, request: &Value) -> Value {
    let mut line = String::new();
    BufReader::new(send_raw(f, request))
        .read_line(&mut line)
        .unwrap();
    let response: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(response["id"], request["id"]);
    assert_eq!(response["jsonrpc"], "2.0");
    response
}

#[path = "contracts.rs"]
mod contracts;

#[path = "design_review.rs"]
mod design_review;

fn race(f: &Fixture, method: &str, requests: Vec<Value>) -> Vec<anyhow::Result<Value>> {
    let ready = std::sync::Barrier::new(requests.len());
    std::thread::scope(|scope| {
        let threads: Vec<_> = requests
            .into_iter()
            .map(|p| {
                scope.spawn(|| {
                    ready.wait();
                    f.try_rpc(method, p)
                })
            })
            .collect();
        threads.into_iter().map(|h| h.join().unwrap()).collect()
    })
}

fn prompt(f: &Fixture, t: i64, text: &str) -> Value {
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":0,"text":text,"key":"message"}),
    );
    settled(f, t)
}

#[test]
fn lost_unicode_send_has_one_durable_receipt_and_no_second_turn() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "vi");
    let text = "ệ".repeat(2728) + "🙂🙂";
    assert_eq!(text.len(), 8192);
    let bad = json!({"thread":t,"key":"message","version":0,"text":format!("{text}x")});
    assert!(f.try_rpc("discovery_send", bad).is_err());
    assert_eq!(settled(&f, t)["version"], 0);
    assert_eq!(f.launches(".codex"), 0);
    let p = json!({"thread":t,"key":"message","version":0,"text":text});
    let socket = send_raw(
        &f,
        &json!({"id":1,"jsonrpc":"2.0","method":"v1.discovery_send","params":p}),
    );
    let state = f.wait("discovery_read", json!({"thread":t}), |r| {
        r["version"] == 1 && r["pending"] == false
    });
    drop(socket);
    assert_eq!(state["entries"][0]["input"]["text"], text);
    assert_eq!(state["entries"][0]["state"], "done");
    f.interrupt();
    f.launch().unwrap();
    for receipt in race(&f, "discovery_send", vec![p; 8]) {
        assert_eq!(
            receipt.unwrap(),
            json!({"thread":t,"version":1,"replayed":true})
        );
    }
    assert_eq!(settled(&f, t), state);
    assert_eq!(f.launches(".codex"), 1);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn two_windows_compete_for_one_question_then_replay_after_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "questions");
    let pending = prompt(&f, t, "ask-choices");
    assert!(pending["questions"].is_array());
    let inputs: Vec<_> = ["apple", "email"]
        .into_iter()
        .map(|choice| {
            json!({
                "thread":t,"version":pending["version"],"key":choice,
                "answers":[{"id":"methods","selected":[choice]}]
            })
        })
        .collect();
    let results = race(&f, "discovery_send", inputs.clone());
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    let i = results.iter().position(|r| r.is_ok()).unwrap();
    let state = settled(&f, t);
    assert_eq!(state["version"], 2);
    assert_eq!(
        state["entries"][1]["input"]["answers"],
        inputs[i]["answers"]
    );
    assert!(state["questions"].is_null());
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("discovery_send", inputs[i].clone())["replayed"], true);
    assert!(f.try_rpc("discovery_send", inputs[1 - i].clone()).is_err());
    assert_eq!(f.launches(".codex"), 2);
    assert_eq!(settled(&f, t), state);
}

#[test]
fn interrupted_turn_settles_in_place_and_late_cancel_cannot_cancel_next_send() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "pending");
    let slow = json!({"thread":t,"version":0,"key":"slow","text":"slow-discovery"});
    f.rpc("discovery_send", slow.clone());
    f.wait("discovery_read", json!({"thread":t}), |r| {
        r["pending"] == true && f.launches(".codex") == 1
    });
    f.interrupt();
    f.launch().unwrap();
    let old = settled(&f, t);
    assert_eq!(old["version"], 1);
    assert_eq!(old["entries"][0]["state"], "interrupted");
    assert_eq!(f.rpc("discovery_send", slow)["replayed"], true);
    let next = json!({"thread":t,"version":1,"key":"second","text":"slow-discovery"});
    f.rpc("discovery_send", next.clone());
    f.wait("discovery_read", json!({"thread":t}), |r| {
        r["pending"] == true && f.launches(".codex") == 2
    });
    assert!(
        f.try_rpc("discovery_cancel", json!({"thread":t,"version":1}))
            .is_err()
    );
    f.rpc("discovery_cancel", json!({"thread":t,"version":2}));
    let state = settled(&f, t);
    assert_eq!(state["entries"][1]["state"], "cancelled");
    assert_eq!(f.rpc("discovery_send", next)["replayed"], true);
    let feed = f.rpc("thread_timeline", json!({"thread":t}));
    let transitions: Vec<_> = feed["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| json!([x["version"], x["state"]]))
        .collect();
    assert_eq!(
        Value::Array(transitions),
        json!([
            [1, "pending"],
            [1, "interrupted"],
            [2, "pending"],
            [2, "cancelled"]
        ])
    );
    assert_eq!(f.launches(".codex"), 2);
}

fn draft(f: &Fixture, t: i64) -> Value {
    prompt(f, t, "private discovery phrase");
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":1,"key":"draft"}),
    );
    let v = settled(f, t);
    assert_eq!(v["design"]["goal"], "sum");
    v
}

fn assemble(f: &Fixture, t: i64, v: &Value) -> Value {
    f.rpc("design_decide",json!({"thread":t,"key":format!("approve-{}",v["version"]),"version":v["version"],"decision":"approve","digest":v["design"]["digest"]}));
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    let version = v["version"].as_i64().unwrap() + 1;
    f.rpc("team_propose",json!({"thread":t,"key":format!("pair-{version}"),"version":version,"preset":"Pool","test":"test.js",
        "workers":["Backend","Frontend"],"worker_questions":true,"execution_policy":{"max_parallel":2,"worker_context":"task"}}));
    let v = settled(f, t);
    assert_eq!(v["version"], version + 1);
    json!({"thread":t,"key":"plan","version":v["version"],"digest":v["assembly"]["digest"]})
}

#[test]
fn concurrent_edits_and_preset_drift_cannot_replace_the_reviewed_plan() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "review");
    let original = draft(&f, t);
    let edits: Vec<_> = ["First approach", "Second approach"].into_iter().map(|a| {
        json!({
        "thread":t,"version":2,"key":a.replace(' ', "-"),"design":{"goal":"sum","approach":a,"acceptance":"Sum is 3"}
        })
    }).collect();
    let results = race(&f, "design_edit", edits.clone());
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    let edited = settled(&f, t);
    let winner = results.iter().position(|r| r.is_ok()).unwrap();
    assert_eq!(
        edited["design"]["approach"],
        edits[winner]["design"]["approach"]
    );
    assert!(f.try_rpc("design_decide",json!({"thread":t,"key":"stale","version":3,"decision":"approve","digest":original["design"]["digest"]})).is_err());
    let start = assemble(&f, t, &edited);
    let reviewed = settled(&f, t);
    let before = f.launches(".codex");
    f.seed_catalog("claude", &["other-model"]);
    for field in ["provider", "model", "scope", "review", "fallback"] {
        let mut team = f.team.clone();
        match field {
            "provider" => team[1].provider = "codex".into(),
            "model" => team[1].model = "other-model".into(),
            "scope" => team[1].scope = "test.js".into(),
            "review" => {
                team[3].permission = "read".into();
                team[3].scope = "test.js".into();
            }
            _ => team[2].fallback_workers.clear(),
        }
        f.rpc("save_team", json!({"name":"Pool","team":team}));
        assert!(
            f.try_rpc("design_start_plan", start.clone()).is_err(),
            "{field}"
        );
        assert_eq!(settled(&f, t), reviewed);
        assert_eq!(f.rpc("history", json!({})), json!([]));
        assert_eq!(f.launches(".codex"), before);
    }
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    let id = f.rpc("design_start_plan", start)["id"].as_i64().unwrap();
    let gate = f.gate(id, "plan");
    let run = f.get("run", id);
    for key in ["goal", "team", "execution_policy", "worker_questions"] {
        assert_eq!(run[key], reviewed["assembly"][key], "{key}");
    }
    assert_eq!(gate["execution_policy"], run["execution_policy"]);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    let decisions = race(&f, "approve_plan", vec![json!({"id":id,"version":1}); 2]);
    assert_eq!(decisions.iter().filter(|r| r.is_ok()).count(), 1);
    f.status(id, "awaiting_human");
    for v in [
        run,
        gate,
        f.get("execution_report", id),
        f.rpc("thread_timeline", json!({"thread":t})),
    ] {
        assert!(!v.to_string().contains("private discovery phrase"));
    }
}

#[path = "coordination.rs"]
mod coordination;

#[path = "continuity.rs"]
mod continuity;

#[test]
#[ignore = "run with native/dev-sandbox.sh"]
fn developer_sandbox() {
    let scenario = std::env::var("OMNI_SANDBOX_SCENARIO").expect("use native/dev-sandbox.sh");
    let live = std::path::PathBuf::from(std::env::var_os("OMNI_SANDBOX_LIVE").unwrap());
    let seconds: u64 = std::env::var("OMNI_SANDBOX_SECONDS")
        .unwrap()
        .parse()
        .unwrap();
    assert!(seconds <= 3600 && live.is_file());
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut info = json!({"scenario":scenario,"seconds":seconds,"project":f.home.join("project"),
        "OMNI_NATIVE_HOME":f.home.join("state"),"cli":env!("CARGO_BIN_EXE_omni-core"),"pid":f.health()["pid"]});
    match scenario.as_str() {
        "discovery" | "design-review" | "team-assembly" => {
            let t = open(&f, "demo");
            if scenario == "discovery" {
                let state = prompt(&f, t, "ask-choices");
                assert_eq!(state["questions"][0]["id"], "methods");
            } else {
                let v = draft(&f, t);
                assert_eq!(v["approved"], false);
                if scenario == "team-assembly" {
                    let start = assemble(&f, t, &v);
                    assert!(start["digest"].is_string());
                }
            }
            let v = settled(&f, t);
            info["thread"] = json!(t);
            info["version"] = v["version"].clone();
            assert_eq!(f.rpc("history", json!({})), json!([]));
            assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
        }
        "worker-questions" | "quota-recovery" => {
            let questions = scenario == "worker-questions";
            let mut job = f.job("demo", if questions { "dialogue-both" } else { "sum" });
            job["worker_questions"] = json!(questions);
            job["manual_recovery"] = json!(!questions);
            let id = f.start(job);
            f.approve(id);
            if questions {
                f.wait("snapshot", json!({"id":id}), |s| {
                    s["worker_questions"]
                        .as_array()
                        .is_some_and(|a| a.len() == 2)
                });
            } else {
                let gate = f.gate(id, "recovery");
                assert_eq!(gate["task_id"], "b");
                assert_eq!(gate["reason"], "quota");
                assert_eq!(count(&f.events(id), "task_completed"), 1);
            }
            info["run"] = json!(id);
        }
        _ => panic!("unknown scenario"),
    }
    println!("\nOMNI_READY {info}");
    std::io::stdout().flush().unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(seconds);
    while live.is_file() && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[test]
fn discovery_failed_answers_remain_open_until_an_explicit_retry_settles() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "brief");
    let v = prompt(&f, t, "p2-brief");
    let questions = &v["questions"];
    assert_eq!(questions[0]["type"], "text");
    assert_eq!(questions[1]["type"], "single");
    assert_eq!(questions[2]["type"], "multiple");
    assert_eq!(questions[2]["required"], false);
    let answer = |version: i64, text: &str| {
        json!({
            "thread":t, "version":version, "key":format!("reply-{version}"),
            "answers":[{"id":"target","selected":["mac"]},{"id":"goal","text":text}]
        })
    };
    let mut invalid = answer(1, "sum");
    invalid["answers"][0]["selected"] = json!(["mac", "web"]);
    assert!(f.try_rpc("discovery_send", invalid).is_err());
    assert_eq!(settled(&f, t), v);
    assert_eq!(f.launches(".codex"), 1);

    for (version, text, reason) in [(1, "p2-quota", "quota"), (2, "p2-auth", "auth_required")] {
        let request = answer(version, text);
        f.rpc("discovery_send", request.clone());
        let failed = settled(&f, t);
        let entry = failed["entries"].as_array().unwrap().last().unwrap();
        assert_eq!(entry["state"], "failed");
        let output = entry["output"].as_object().unwrap();
        assert_eq!(output["reason"], reason);
        assert!(
            output
                .keys()
                .all(|k| matches!(k.as_str(), "reason" | "exit"))
        );
        if let Some(exit) = output.get("exit") {
            let exit = exit.as_object().unwrap();
            let mut keys = exit.keys().map(String::as_str).collect::<Vec<_>>();
            keys.sort();
            assert_eq!(
                keys,
                [
                    "api_status",
                    "code",
                    "signal",
                    "stderr",
                    "stderr_bytes",
                    "stdout_bytes"
                ]
            );
            assert!(exit["code"].is_null() || exit["code"].is_i64());
            assert!(exit["signal"].is_null() || exit["signal"].is_i64());
            assert!(exit["api_status"].is_null() || exit["api_status"].is_u64());
            assert!(exit["stderr_bytes"].is_u64() && exit["stdout_bytes"].is_u64());
            assert!(matches!(
                exit["stderr"].as_str(),
                Some(
                    "empty"
                        | "unread"
                        | "sign_in"
                        | "quota"
                        | "permission"
                        | "model"
                        | "timeout"
                        | "other"
                )
            ));
        } else {
            assert_eq!(text, "p2-quota", "process failure must retain exit facts");
        }
        assert!(
            !entry["output"]
                .to_string()
                .contains("PRIVATE_FIXTURE_MARKER")
        );
        assert!(
            !entry["output"]
                .to_string()
                .contains("Authentication required")
        );
        assert_eq!(failed["version"], version + 1);
        assert_eq!(failed["questions"], *questions);
        f.interrupt();
        f.launch().unwrap();
        assert_eq!(f.rpc("discovery_send", request)["replayed"], true);
        assert!(f.try_rpc("discovery_send", answer(version, "sum")).is_err());
        assert!(
            f.try_rpc(
                "design_propose",
                json!({
                    "thread":t, "version":version+1, "key":"draft"
                })
            )
            .is_err()
        );
        assert_eq!(settled(&f, t), failed);
        assert_eq!(f.launches(".codex"), (version + 1) as usize);
    }

    let mut accepted = answer(3, "sum");
    accepted["answers"].as_array_mut().unwrap().push(json!({
        "id":"extras", "selected":["tests","docs"], "other":"Accessibility"
    }));
    f.rpc("discovery_send", accepted.clone());
    let done = settled(&f, t);
    assert_eq!(done["entries"][3]["state"], "done");
    assert!(done["questions"].is_null());
    assert_eq!(
        done["entries"][3]["input"]["answers"],
        json!([
            {"id":"goal","text":"sum"}, {"id":"target","selected":["mac"]},
            {"id":"extras","selected":["docs","tests"], "other":"Accessibility"}
        ])
    );
    // Replay the original payload. The journal has normalized both answer and choice order.
    assert_eq!(f.rpc("discovery_send", accepted)["replayed"], true);
    assert_eq!(f.launches(".codex"), 4);
    assert!(
        f.try_rpc(
            "design_propose",
            json!({"thread":t,"version":3,"key":"draft"})
        )
        .is_err()
    );
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":4,"key":"draft"}),
    );
    let review = settled(&f, t);
    assert_eq!(review["design"]["goal"], "sum");
    assert_eq!(review["approved"], false);
    assert!(review["assembly"].is_null() && review["run_id"].is_null());
    assert_eq!(f.launches(".codex"), 5);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn discovery_reopening_discussion_revokes_review_even_after_cancel_and_restart() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let t = open(&f, "reopen");
    let design = draft(&f, t);
    let mut start = assemble(&f, t, &design);
    let request = json!({"thread":t, "version":4, "key":"discuss", "text":"slow-discovery"});
    f.rpc("discovery_send", request.clone());
    let pending = f.wait("discovery_read", json!({"thread":t}), |v| {
        v["pending"] == true && f.launches(".codex") == 3
    });
    assert_eq!(pending["version"], 5);
    assert_eq!(pending["approved"], false);
    assert!(pending["design"].is_null() && pending["assembly"].is_null());
    assert!(f.try_rpc("design_start_plan", start.clone()).is_err());
    f.rpc("discovery_cancel", json!({"thread":t,"version":5}));
    let cancelled = settled(&f, t);
    assert_eq!(cancelled["entries"][4]["state"], "cancelled");
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(f.rpc("discovery_send", request)["replayed"], true);
    // Refreshing the thread version cannot make an obsolete digest valid.
    start["version"] = json!(5);
    assert!(f.try_rpc("design_start_plan", start).is_err());
    assert!(f.try_rpc("design_decide", json!({
        "thread":t, "version":5, "key":"old", "decision":"approve", "digest":design["design"]["digest"]
    })).is_err());
    assert_eq!(settled(&f, t), cancelled);
    assert_eq!(f.launches(".codex"), 3);
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[path = "journey.rs"]
mod journey;

#[path = "hardening.rs"]
mod hardening;

#[path = "run_budget.rs"]
mod run_budget;
