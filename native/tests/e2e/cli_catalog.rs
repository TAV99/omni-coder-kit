//! CLI sign-in checks and model catalog scans through the real owners and
//! sandbox, against the C doubles. No model turn runs.
use super::*;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    time::{Duration, Instant},
};

const CONFIG: [(&str, &str); 3] = [
    ("codex", ".codex"),
    ("claude", ".claude"),
    ("agy", ".gemini"),
];

fn set_state(f: &Fixture, provider: &str, state: &str) {
    let config = CONFIG.iter().find(|(p, _)| *p == provider).unwrap().1;
    fs::write(f.home.join(config).join("omni-check"), state).unwrap();
}

fn row<'a>(status: &'a Value, provider: &str) -> &'a Value {
    status["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["provider"] == provider)
        .unwrap()
}

fn ids(catalog: &Value) -> Vec<String> {
    catalog["models"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap().to_owned())
        .collect()
}

fn grep_state(f: &Fixture, needle: &str) -> bool {
    fn walk(dir: &std::path::Path, needle: &[u8]) -> bool {
        fs::read_dir(dir).unwrap().flatten().any(|e| {
            let p = e.path();
            if p.is_dir() {
                walk(&p, needle)
            } else {
                fs::read(&p).is_ok_and(|b| b.windows(needle.len()).any(|w| w == needle))
            }
        })
    }
    walk(&f.home.join("state"), needle.as_bytes())
}

#[test]
fn cli_catalog_status_reports_each_cli_without_a_model_turn() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let before = f.rpc("cli_status", json!({"refresh": false}));
    assert_eq!(before["has_checked"], false);
    assert_eq!(before["rows"], json!([]));
    set_state(&f, "claude", "signed-out");
    set_state(&f, "agy", "signed-out");
    let status = f.rpc("cli_status", json!({"refresh": true}));
    assert_eq!(status["has_checked"], true);
    let codex = row(&status, "codex");
    assert_eq!(codex["state"], "ready");
    assert_eq!(codex["version"], "offline 1.0");
    assert_eq!(
        codex["executable"],
        json!(f.home.join(".local/bin/codex").canonicalize().unwrap())
    );
    assert_eq!(codex["sign_in_command"], json!(["codex", "login"]));
    assert_eq!(row(&status, "claude")["state"], "signed_out");
    assert_eq!(row(&status, "agy")["state"], "signed_out");
    assert_eq!(
        row(&status, "agy")["sign_in_command"],
        json!(["agy", "login"])
    );
    let file = f.home.join("state/cli_status.json");
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let again = f.rpc("cli_status", json!({"refresh": false}));
    assert_eq!(again["checked_at"], status["checked_at"]);
    assert_eq!(row(&again, "claude")["state"], "signed_out");
}

#[test]
fn cli_catalog_status_is_bounded_and_reports_missing_clis() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    set_state(&f, "codex", "hang");
    fs::remove_file(f.home.join(".local/bin/agy")).unwrap();
    let start = Instant::now();
    // The fixture's preflight requires every double, so call Core directly.
    let status = omni_native::client::request(
        &f.home.join("state"),
        "cli_status",
        json!({"refresh": true}),
    )
    .unwrap();
    assert!(
        start.elapsed() < Duration::from_secs(16),
        "{:?}",
        start.elapsed()
    );
    assert_eq!(row(&status, "codex")["state"], "unknown");
    assert_eq!(row(&status, "codex")["reason"], "timeout");
    assert_eq!(row(&status, "agy")["state"], "not_installed");
    assert_eq!(row(&status, "agy")["version"], "");
    assert_eq!(row(&status, "claude")["state"], "ready");
}

#[test]
fn cli_catalog_models_scan_each_cli_and_cache_privately() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let codex = f.rpc("models", json!({"provider": "codex", "refresh": false}));
    assert_eq!(codex["source"], "app-server");
    assert_eq!(
        ids(&codex),
        ["gpt-6.1-sol", "gpt-6-mini"],
        "two pages, hidden row dropped"
    );
    assert_eq!(codex["models"][0]["efforts"], json!(["low", "high"]));
    assert_eq!(codex["models"][0]["default_effort"], "high");
    assert_eq!(codex["error"], "");
    let claude = f.rpc("models", json!({"provider": "claude", "refresh": false}));
    assert_eq!(claude["source"], "list_models");
    assert_eq!(ids(&claude), ["opus", "sonnet"]);
    assert_eq!(claude["models"][0]["resolved_model"], "claude-opus-5-5");
    assert_eq!(claude["models"][0]["is_default"], true);
    let agy = f.rpc("models", json!({"provider": "agy", "refresh": false}));
    assert_eq!(agy["source"], "cli");
    assert_eq!(
        ids(&agy),
        [
            "gemini-3.8-flash-high",
            "gemini-3.1-pro",
            "claude-sonnet-4-6"
        ]
    );
    assert_eq!(agy["models"][0]["efforts"], json!(["high"]));
    assert_eq!(agy["models"][2]["efforts"], json!([]));
    let dir = f.home.join("state/catalog");
    assert_eq!(
        fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    for provider in ["codex", "claude", "agy"] {
        let file = dir.join(format!("{provider}.json"));
        assert_eq!(
            fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    assert!(!grep_state(&f, "RAW-MARKER"), "raw CLI output was stored");
    // A cached catalog is served without a scan.
    set_state(&f, "claude", "scan-fail");
    let cached = f.rpc("models", json!({"provider": "claude", "refresh": false}));
    assert_eq!(cached["scanned_at"], claude["scanned_at"]);
    assert_eq!(cached["error"], "");
    // A failed rescan keeps the last good catalog.
    let failed = f.rpc("models", json!({"provider": "claude", "refresh": true}));
    assert_eq!(ids(&failed), ["opus", "sonnet"]);
    assert_eq!(failed["error"], "scan_failed");
}

#[test]
fn cli_catalog_rescans_when_the_cli_version_changes() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let first = f.rpc("models", json!({"provider": "agy", "refresh": false}));
    assert_eq!(first["cli_version"], "offline 1.0");
    set_state(&f, "agy", "v2");
    let second = f.rpc("models", json!({"provider": "agy", "refresh": false}));
    assert_eq!(second["cli_version"], "offline 2.0");
    assert!(
        f.try_rpc("models", json!({"provider": "other", "refresh": false}))
            .is_err()
    );
}

fn approved_thread(f: &Fixture) -> (i64, Value) {
    let project = f.home.join("project");
    let t = f.rpc(
        "discovery_open",
        json!({"project": project, "provider": "codex", "key": "catalog"}),
    )["thread"]
        .as_i64()
        .unwrap();
    let read = |f: &Fixture| {
        f.wait("discovery_read", json!({"thread": t}), |r| {
            r["pending"] == false
        })
    };
    f.rpc(
        "discovery_send",
        json!({"thread": t, "version": 0, "key": "goal", "text": "catalog goal"}),
    );
    read(f);
    f.rpc(
        "design_propose",
        json!({"thread": t, "version": 1, "key": "draft"}),
    );
    let d = read(f);
    f.rpc(
        "design_decide",
        json!({"thread": t, "version": 2, "key": "review", "digest": d["design"]["digest"],
            "decision": "approve"}),
    );
    (
        t,
        json!({"thread": t, "version": 3, "key": "team", "preset": "Pool", "test": "test.js"}),
    )
}

#[test]
fn cli_catalog_save_team_accepts_only_listed_models_and_efforts() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut team = f.team.clone();
    team[1].model = "opus".into();
    let err = f
        .try_rpc("save_team", json!({"name": "Pool", "team": team}))
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("Unknown model for Backend: claude opus"),
        "{err}"
    );
    f.rpc("models", json!({"provider": "claude", "refresh": false}));
    team[1].effort = "high".into();
    f.rpc("save_team", json!({"name": "Pool", "team": team}));
    assert_eq!(f.rpc("team", json!({"name": "Pool"}))[1]["effort"], "high");
    team[1].effort = "max".into();
    let err = f
        .try_rpc("save_team", json!({"name": "Pool", "team": team}))
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("Unsupported effort for Backend: opus max"),
        "{err}"
    );
}

#[test]
fn cli_catalog_discovery_open_checks_the_lead_model() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let project = f.home.join("project");
    let open = |model: &str| {
        f.try_rpc(
            "discovery_open",
            json!({"project": project, "provider": "claude", "model": model, "key": model}),
        )
    };
    assert!(open("sonnet").is_err());
    f.rpc("models", json!({"provider": "claude", "refresh": false}));
    assert!(open("sonnet").is_ok());
    assert!(open("haiku").is_err());
}

#[test]
fn cli_catalog_an_older_preset_is_stopped_before_a_run() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    f.seed_catalog("claude", &["retired"]);
    let (_, selection) = approved_thread(&f);
    let mut team = f.team.clone();
    team[1].model = "retired".into();
    f.rpc("save_team", json!({"name": "Pool", "team": team}));
    // A CLI update drops the model from the catalog.
    f.seed_catalog("claude", &["sonnet"]);
    let err = f
        .try_rpc("team_propose", selection)
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("Unknown model for Backend: claude retired"),
        "{err}"
    );
}

#[test]
fn cli_catalog_discovery_lead_keeps_its_effort() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    f.rpc("models", json!({"provider": "codex", "refresh": false}));
    let project = f.home.join("project");
    let open = |effort: &str, key: &str| {
        f.try_rpc(
            "discovery_open",
            json!({"project": project, "provider": "codex", "model": "gpt-6.1-sol",
                "effort": effort, "key": key}),
        )
    };
    assert!(
        open("max", "bad").is_err(),
        "max is not one of this model's levels"
    );
    let t = open("high", "lead").unwrap()["thread"].as_i64().unwrap();
    let read = |f: &Fixture| {
        f.wait("discovery_read", json!({"thread": t}), |r| {
            r["pending"] == false
        })
    };
    assert_eq!(read(&f)["effort"], "high");
    f.rpc(
        "discovery_send",
        json!({"thread": t, "version": 0, "key": "goal", "text": "effort goal"}),
    );
    read(&f);
    let log = fs::read_to_string(f.home.join(".codex/omni-effort")).unwrap();
    assert!(log.contains("model_reasoning_effort=\"high\""), "{log}");
    let list = f.rpc("discovery_list", json!({"project": project}));
    assert_eq!(list[0]["effort"], "high");
    f.rpc(
        "design_propose",
        json!({"thread": t, "version": 1, "key": "draft"}),
    );
    let d = read(&f);
    f.rpc(
        "design_decide",
        json!({"thread": t, "version": 2, "key": "review", "digest": d["design"]["digest"],
            "decision": "approve"}),
    );
    let selection =
        json!({"thread": t, "version": 3, "key": "team", "preset": "Pool", "test": "test.js"});
    let mut team = f.team.clone();
    team[0].model = "gpt-6.1-sol".into();
    f.rpc("save_team", json!({"name": "Pool", "team": team}));
    let err = f
        .try_rpc("team_propose", selection.clone())
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("Preset must retain the discovery Lead provider, model and effort"),
        "{err}"
    );
    team[0].effort = "high".into();
    f.rpc("save_team", json!({"name": "Pool", "team": team}));
    f.rpc("team_propose", selection);
    assert_eq!(read(&f)["assembly"]["team"][0]["effort"], "high");
}

#[test]
fn isolated_default_checks_editor_sign_in_without_spending_a_turn() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    set_state(&f, "claude", "signed-out");
    let j = f.job("signed-out", "w5-claude");
    let error = f.try_rpc("start", j.clone()).unwrap_err();
    assert!(error.to_string().contains("claude auth login"), "{error}");
    assert_eq!(f.rpc("history", json!({})), json!([]));
    assert_eq!(f.launches(".codex"), 2, "Only --version and login status");
    set_state(&f, "claude", "unknown");
    let id = f.start(j);
    f.gate(id, "plan");
    f.cancel(id);
}

#[test]
fn preflight_refuses_known_editor_regressions_and_signed_out_lead_before_planning() {
    let mut f = Fixture::new();
    f.launch_workers(false).unwrap();
    for (cli, state, message) in [
        ("claude", "bad-editor", "2.1.347"),
        ("agy", "bad-editor", "1.5.1"),
        ("codex", "signed-out", "codex login"),
    ] {
        set_state(&f, cli, state);
        let j = f.job("preflight", "w5-claude");
        let error = f.try_rpc("start", j).unwrap_err();
        assert!(error.to_string().contains(message), "{error}");
        assert_eq!(f.rpc("history", json!({})), json!([]));
        set_state(&f, cli, "");
    }
}
