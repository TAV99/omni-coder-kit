//! I2 field negotiation and the desktop's worker policy examples over real IPC.
use super::*;

const CAPS: &str = include_str!("../../examples/coordinate/worker-capabilities.json");

#[test]
fn worker_contract_health_is_passive_and_matches_the_published_contract() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    let health = f.health();
    assert_eq!(
        health["worker_capabilities"],
        serde_json::from_str::<Value>(CAPS).unwrap()
    );
    assert_eq!(health, f.rpc("health", json!({})));
    for method in [
        "v1.execution_report",
        "v1.task_workspaces",
        "v1.task_diff",
        "v1.probe",
    ] {
        assert!(
            health["methods"]
                .as_array()
                .unwrap()
                .contains(&json!(method))
        );
    }
    for cfg in [".claude", ".codex", ".gemini"] {
        assert_eq!(f.launches(cfg), 0);
    }
    assert_eq!(f.rpc("history", json!({})), json!([]));
}

#[test]
fn worker_contract_probe_distinguishes_exact_pins_from_display_versions() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let providers = f.rpc("probe", json!({}));
    assert_eq!(providers.as_array().unwrap().len(), 3);
    let caps: Value = serde_json::from_str(CAPS).unwrap();
    for (provider, row) in caps["providers"]
        .as_array()
        .unwrap()
        .iter()
        .zip(providers.as_array().unwrap())
    {
        assert_eq!(&row["provider"], provider);
        assert_eq!(row["available"], true);
        assert_eq!(row["version"], "offline 1.0");
        assert_eq!(row["worker_pin_eligible"], true);
    }
}

const ARTIFACTS: &str = include_str!("../../examples/coordinate/worker-artifacts.json");

#[test]
fn worker_contract_policies_survive_review_replay_and_reopen() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut reviewed = vec![];
    for (key, example) in [
        (
            "execution-policy",
            include_str!("../../examples/coordinate/execution-policy.json"),
        ),
        (
            "isolated",
            include_str!("../../examples/coordinate/isolated.json"),
        ),
        (
            "worker-tools",
            include_str!("../../examples/coordinate/worker-tools.json"),
        ),
        ("worker-artifacts", ARTIFACTS),
    ] {
        let mut job = f.job(key, "sum");
        job["execution_policy"] = serde_json::from_str(example).unwrap();
        let id = f.replay("start", job.clone())["id"].as_i64().unwrap();
        let policy = f.gate(id, "plan")["execution_policy"].take();
        for (name, value) in job["execution_policy"].as_object().unwrap() {
            assert_eq!(&policy[name], value, "{key}.{name}");
        }
        let mut snapshot = f.get("snapshot", id);
        for field in ["run", "gate", "graph"] {
            assert_eq!(snapshot[field]["execution_policy"], policy, "{key}.{field}");
        }
        for method in ["run", "graph", "execution_report"] {
            assert_eq!(
                f.get(method, id)["execution_policy"],
                policy,
                "{key}.{method}"
            );
        }
        if key == "worker-artifacts" {
            let fixture: Value = serde_json::from_str(include_str!(
                "../../examples/coordinate/worker-snapshot.json"
            ))
            .unwrap();
            snapshot["run"]["project"] = json!("/fixture/project");
            snapshot["run"]["started"] = json!(1700000000);
            // Event counts depend on the timing of the offline provider.
            snapshot["through_seq"] = fixture["through_seq"].clone();
            assert_eq!(snapshot, fixture);
            job["execution_policy"]["worker_artifacts"] = json!(false);
            assert!(f.try_rpc("start", job).is_err());
        }
        f.cancel(id);
        reviewed.push((id, policy));
    }
    f.interrupt();
    f.launch().unwrap();
    for (id, policy) in reviewed {
        assert_eq!(f.get("snapshot", id)["run"]["execution_policy"], policy);
    }
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
}

#[test]
fn worker_contract_rejects_invalid_opt_ins_before_start() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let caps = f.health()["worker_capabilities"].take();
    for (field, limit) in [
        ("max_calls", "max_calls"),
        ("timeout_seconds", "max_timeout_seconds"),
    ] {
        let mut job = f.job(field, "sum");
        job["execution_policy"] = serde_json::from_str(ARTIFACTS).unwrap();
        job["execution_policy"]["worker_tools"][field] =
            json!(caps["limits"][limit].as_u64().unwrap() + 1);
        assert!(f.try_rpc("start", job).is_err());
    }
    for policy in [
        json!({"workspace":"isolated","worker_context":"full"}),
        json!({"workspace":"isolated","worker_context":"task","worker_artifacts":true}),
        json!({"worker_capabilities":caps}),
    ] {
        let mut job = f.job("invalid", "sum");
        job["execution_policy"] = policy;
        assert!(f.try_rpc("start", job).is_err());
    }
    assert_eq!(f.rpc("history", json!({})), json!([]));
    assert_eq!(f.launches(".codex"), 0);
}
