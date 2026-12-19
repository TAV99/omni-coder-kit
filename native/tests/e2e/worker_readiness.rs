//! Offline process failure, interrupted recovery and lost IPC acknowledgements.
use super::*;

fn checkpoint_after_exit(f: &Fixture, id: i64) -> Value {
    let gate = f.gate(id, "recovery");
    assert_eq!(gate["task_id"], "b");
    assert_eq!(gate["reason"], "worker_error");
    let events = f.events(id);
    assert_eq!(count(&events, "task_failed"), 1);
    assert_eq!(count(&events, "task_completed"), 1);
    let outcomes: Vec<_> = events
        .iter()
        .filter(|e| e["kind"] == "cli_observation" && e["agent"] == "Frontend")
        .map(|e| {
            let observation: Value = serde_json::from_str(e["message"].as_str().unwrap()).unwrap();
            assert_eq!(observation["provider"], "agy");
            // A failed call carries redacted process facts only.
            if observation["outcome"] == "provider_error" {
                let exit = observation["exit"].as_object().unwrap();
                let keys: Vec<_> = exit.keys().map(String::as_str).collect();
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
                assert!(exit["code"].is_i64() || exit["signal"].is_i64());
            } else {
                assert!(observation.get("exit").is_none());
            }
            observation["outcome"].clone()
        })
        .collect();
    assert_eq!(outcomes, [json!("response"), json!("provider_error")]);
    let completed = events
        .iter()
        .find(|e| e["kind"] == "task_completed")
        .unwrap();
    let receipt: Value = serde_json::from_str(completed["message"].as_str().unwrap()).unwrap();
    assert_eq!(receipt["id"], "a");
    assert_eq!(receipt["artifact"]["sha256"].as_str().unwrap().len(), 64);
    receipt["artifact"].clone()
}

#[test]
fn provider_exit_and_lost_recovery_reply_preserve_one_checkpoint() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut job = f.job("parent", "w5-w7-large");
    job["execution_policy"] = serde_json::from_str(include_str!(
        "../../examples/coordinate/worker-artifacts.json"
    ))
    .unwrap();
    job["manual_recovery"] = json!(true);
    // The W5 double exits 86 on call 2 if it sees BASE_ before the read.
    // Only the Frontend executor receives these instructions.
    job["team"][2]["instructions"] = json!("BASE_");
    let parent = f.start(job);
    let policy = f.gate(parent, "plan")["execution_policy"].clone();
    f.approve(parent);
    let checkpoint = checkpoint_after_exit(&f, parent);
    let original = f.get("task_workspaces", parent)["items"][0].clone();
    assert_eq!(original["task_id"], "a");
    assert!(original["result_tree"].is_string());
    // Each W5 operation launches a version probe followed by a provider call.
    let launches = |f: &Fixture| (f.launches(".claude"), f.launches(".gemini"));
    assert_eq!(launches(&f), (8, 4));
    assert_eq!(f.changed_projects(), 0);

    f.interrupt();
    f.launch().unwrap();
    let status = f.get("recovery_status", parent);
    assert_eq!(status["state"], "available");
    assert_eq!(status["checkpoint_tasks"], json!(["a"]));

    // Observe the committed child on another connection, then discard the
    // first socket without reading the reply. No race with request delivery.
    let request = json!({"id":parent,"key":"recover-once"});
    let mut socket = UnixStream::connect(f.home.join("state/core.sock")).unwrap();
    writeln!(
        socket,
        "{}",
        json!({"jsonrpc":"2.0","id":1,"method":"v1.recover","params":request})
    )
    .unwrap();
    let recovered = f.wait("recovery_status", json!({"id":parent}), |s| {
        s["state"] == "recovered"
    });
    drop(socket);
    let child = recovered["recovered_id"].as_i64().unwrap();
    assert_eq!(f.get("run", child)["parent"], parent);
    assert_eq!(f.gate(child, "plan")["execution_policy"], policy);
    assert_eq!(count(&f.events(child), "task_started"), 0);
    assert_eq!(launches(&f), (8, 4));

    f.approve(child);
    assert_eq!(checkpoint_after_exit(&f, child), checkpoint);
    assert_eq!(launches(&f), (8, 8));
    f.cli(&["reassign-task", &child.to_string(), "1", "b", "Backend"]);
    f.status(child, "awaiting_human");
    let events = f.events(child);
    let milestones = [
        "plan_approved",
        "task_reused",
        "recovery_selected",
        "tests_passed",
        "review_approved",
    ];
    ordered(&events, &milestones);
    for kind in milestones {
        assert_eq!(count(&events, kind), 1, "{kind}");
    }
    assert_eq!(count(&events, "task_completed"), 2);
    let proof = f.get("task_workspaces", child);
    let a = &proof["items"][0];
    assert_eq!(a["task_id"], "a");
    assert_eq!(a["reused"], true);
    assert_eq!(a["result_tree"], original["result_tree"]);
    assert_eq!(proof["items"][1]["executor"], "Backend");
    assert_eq!(launches(&f), (16, 8));

    f.interrupt();
    f.launch().unwrap();
    assert_eq!(
        f.rpc("recover", request),
        json!({"id":child,"replayed":true})
    );
    assert_eq!(f.rpc("history", json!({})).as_array().unwrap().len(), 2);
    assert_eq!(f.events(child), events);
    assert_eq!(f.get("task_workspaces", child), proof);
    assert_eq!(f.get("ship", child)["state"], "pending_decision");
    assert_eq!(launches(&f), (16, 8));
    assert_eq!(f.changed_projects(), 0);
}
