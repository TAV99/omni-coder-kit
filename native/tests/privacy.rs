//! P16 data-minimization checks. Only synthetic data and rehearsal jobs.
#![cfg(target_os = "macos")]
use omni_native::{client::request, default_team};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

struct Owned(Child);
impl Drop for Owned {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn p16_privacy_private_history_and_filtered_views() {
    let root = tempfile::Builder::new()
        .prefix("p16-privacy-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let path = root.path();
    let state = path.join("state");
    let project = path.join("one");
    let other = path.join("two");
    fs::create_dir(&project).unwrap();
    fs::create_dir(&other).unwrap();
    let log = path.join("diagnostics");
    let mut daemon = Owned(
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .env_clear()
            .env("HOME", path)
            .env("OMNI_NATIVE_HOME", &state)
            .env("TMPDIR", path)
            .current_dir(path)
            .arg("serve")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(fs::File::create(&log).unwrap())
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    let poll = || {
        assert!(Instant::now() < deadline, "service timeout");
        thread::sleep(Duration::from_millis(30));
    };
    while request(&state, "health", json!({})).is_err() {
        poll();
    }
    let call = |name: &str, params| request(&state, name, params).unwrap();
    let health = call("health", json!({}));
    assert_eq!(health["pid"], daemon.0.id());
    assert_eq!(
        fs::metadata(&state).unwrap().permissions().mode() & 0o777,
        0o700
    );
    let methods = health["methods"].as_array().unwrap();
    for name in [
        "v1.git_commit",
        "v1.github_draft",
        "v1.github_refresh",
        "v1.integrate",
        "v1.shell",
    ] {
        assert!(!methods.contains(&json!(name)));
    }
    let private = "PRIVATE_FIXTURE_MARKER";
    let rejected = "REJECTED_FIXTURE_MARKER";
    let run = call(
        "start",
        json!({"key":"test","goal":"Plan","project":project,
        "team":default_team(),"rehearsal":true,"interactive":true,"allow_paid":false}),
    );
    let id = run["id"].as_i64().unwrap();
    while call("snapshot", json!({"id":id}))["gate"]["kind"] != "plan" {
        poll();
    }
    for (method, params) in [
        (
            "chat",
            json!({"id":id,"key":"red","text":format!("password={rejected}")}),
        ),
        (
            "save_note",
            json!({"project":project,"key":"red","body":format!("api_key={rejected}")}),
        ),
    ] {
        let err = request(&state, method, params).unwrap_err();
        assert!(!err.to_string().contains(rejected));
    }
    call(
        "save_note",
        json!({"project":project,"key":"first","body":private}),
    );
    assert_eq!(call("memory", json!({"project":other}))["items"], json!([]));
    assert_eq!(
        call("memory", json!({"project":project}))["items"][0]["body"],
        private
    );
    call("chat", json!({"id":id,"key":"blue","text":private}));
    while call("conversation", json!({"id":id}))["items"][0]["state"] != "answered" {
        poll();
    }
    assert_eq!(
        call("conversation", json!({"id":id}))["items"][0]["question"],
        private
    );
    for view in ["handoff", "timeline", "agents", "context_budget"] {
        let result = call(view, json!({"id":id})).to_string();
        assert!(
            !result.contains(private) && !result.contains(rejected),
            "{view}"
        );
    }
    call("cancel", json!({"id":id}));
    while call("health", json!({}))["running"] != 0 {
        poll();
    }
    call("stop", json!({}));
    while daemon.0.try_wait().unwrap().is_none() {
        poll();
    }
    assert!(daemon.0.wait().unwrap().success());
    let log = fs::read_to_string(log).unwrap();
    assert!(!log.contains(private) && !log.contains(rejected));
    let raw = fs::read(state.join("core.sqlite3")).unwrap();
    assert!(raw.windows(private.len()).any(|s| s == private.as_bytes()));
    assert!(
        !raw.windows(rejected.len())
            .any(|s| s == rejected.as_bytes())
    );
}
