use omni_native::{client::request, default_team};
use serde_json::{Value, json};
use std::{
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

struct Daemon(Child);
impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn spawn(home: &Path) -> Daemon {
    let proc = Daemon(
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .arg("serve")
            .env("OMNI_NATIVE_HOME", home)
            .stdin(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let until = Instant::now() + Duration::from_secs(5);
    while request(home, "health", json!({})).is_err() {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(25));
    }
    proc
}
fn start(home: &Path, key: &str) -> Value {
    json!({"key":key,"goal":"Add a login button","project":home.parent().unwrap(),"team":default_team(),"rehearsal":true})
}
#[test]
fn survives_disconnect_rejects_duplicate_edits_and_waits_for_humans() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let h = home.as_path();
    let _daemon = spawn(h);
    let params = start(h, "sample");
    let id = request(h, "start", params.clone()).unwrap()["id"].clone();
    let duplicate = request(h, "start", params.clone()).unwrap();
    assert_eq!(id, duplicate["id"]);
    let mut changed = params;
    changed["goal"] = json!("Another goal");
    assert!(request(h, "start", changed).is_err());
    let until = Instant::now() + Duration::from_secs(8);
    loop {
        let run = request(h, "run", json!({"id":id})).unwrap();
        if run["status"] != "running" {
            assert_eq!(run["status"], "awaiting_human", "{run}");
            assert!(run["output"].as_str().unwrap().contains("Rehearsal"));
            break;
        }
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(50));
    }
    let refusal = request(h, "ship_draft", json!({"id":id,"digest":"stale"})).unwrap_err();
    assert!(
        refusal.to_string().contains("tested candidate"),
        "{refusal}"
    );
    let log = request(h, "events", json!({"id":id})).unwrap();
    assert!(log.as_array().unwrap().len() > 3);
    assert!(request(h, "approve", json!({"id":id})).is_err());
    assert_eq!(
        request(h, "history", json!({}))
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        1
    );
}
#[test]
fn restart_and_retry_are_explicit_and_cancellable() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let h = home.as_path();
    let daemon = spawn(h);
    let mut first = start(h, "first");
    let id = request(h, "start", first.clone()).unwrap()["id"].clone();
    drop(daemon);
    let _next = spawn(h);
    assert_eq!(
        request(h, "run", json!({"id":id})).unwrap()["status"],
        "interrupted"
    );
    first["parent"] = id.clone();
    first["key"] = json!("second");
    first["team"][0]["provider"] = json!("agy");
    let next = request(h, "start", first).unwrap()["id"].clone();
    assert_ne!(id, next);
    let projects = request(h, "projects", json!({})).unwrap();
    assert_eq!(projects[0]["active_id"], next);
    assert_eq!(projects[0]["run_count"], 2);
    assert_eq!(
        request(h, "projects", json!({"before":next})).unwrap(),
        json!([])
    );
    let page = request(h, "history", json!({"limit":1})).unwrap();
    assert_eq!(page[0]["parent"], id);
    assert_eq!(page[0]["mode"], "rehearse");
    assert_eq!(
        request(h, "timeline", json!({"id":next})).unwrap()["parent"],
        id
    );
    assert!(request(h, "history", json!({"project":"relative"})).is_err());
    assert!(request(h, "history", json!({"limit":51})).is_err());
    request(h, "cancel", json!({"id":next})).unwrap();
    let until = Instant::now() + Duration::from_secs(4);
    loop {
        let info = request(h, "run", json!({"id":next})).unwrap();
        if info["status"] == "cancelled" {
            assert_eq!(info["parent"], id);
            assert_eq!(info["team"][0]["provider"], "agy");
            break;
        }
        assert!(Instant::now() < until, "{info}");
        thread::sleep(Duration::from_millis(20));
    }
}
#[test]
fn validates_api_permissions_and_refuses_second_writer_or_stop_during_execution() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let mut daemon = spawn(&h);
    let mut params = start(&h, "api");
    params["rehearsal"] = json!(false);
    params["team"][0]["connection"] = json!("api");
    params["team"][0]["model"] = json!("model-1");
    assert!(
        request(&h, "start", params)
            .unwrap_err()
            .to_string()
            .contains("explicit consent")
    );
    let res = Command::new(env!("CARGO_BIN_EXE_omni-core"))
        .arg("serve")
        .env("OMNI_NATIVE_HOME", &h)
        .output()
        .unwrap();
    assert!(!res.status.success());
    assert!(String::from_utf8_lossy(&res.stderr).contains("Another Core"));
    let id = request(&h, "start", start(&h, "sample")).unwrap()["id"].clone();
    assert!(request(&h, "start", start(&h, "parallel")).is_err());
    assert!(request(&h, "stop", json!({})).is_err());
    request(&h, "cancel", json!({"id":id})).unwrap();
    let until = Instant::now() + Duration::from_secs(3);
    while request(&h, "health", json!({})).unwrap()["running"] != 0 {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(20));
    }
    request(&h, "stop", json!({})).unwrap();
    while daemon.0.try_wait().unwrap().is_none() {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn presets_and_invalid_jobs_do_not_persist_credentials() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&h);
    let mut team = default_team();
    team[1].instructions = "password=example".into();
    assert!(request(&h, "save_team", json!({"name":"sample","team":team})).is_err());
    assert_eq!(request(&h, "teams", json!({})).unwrap(), json!([]));
    let mut job = start(&h, "test");
    job["goal"] = json!("test api_key=example");
    assert!(request(&h, "start", job).is_err());
    assert_eq!(request(&h, "history", json!({})).unwrap(), json!([]));
}

#[test]
fn invalid_frames_fail_without_affecting_service() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixStream,
    };
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&h);
    for text in [
        "[invalid]\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"v2.start\",\"params\":{}}\n",
    ] {
        let mut sock = UnixStream::connect(h.join("core.sock")).unwrap();
        sock.write_all(text.as_bytes()).unwrap();
        let mut buf = String::new();
        sock.read_to_string(&mut buf).unwrap();
        assert!(
            serde_json::from_str::<Value>(&buf)
                .unwrap()
                .get("error")
                .is_some()
        );
    }
    assert_eq!(request(&h, "health", json!({})).unwrap()["running"], 0);
}

#[cfg(target_os = "macos")]
#[test]
fn offline_cli_processes_share_only_selected_inputs_and_reject_bad_reviews() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("svc");
    let bin = home.join(".local/bin");
    fs::create_dir_all(&bin).unwrap();
    let ok = Command::new("/usr/bin/cc")
        .args(["tests/fixtures/provider.c", "-o"])
        .arg(bin.join("codex"))
        .status()
        .unwrap();
    assert!(ok.success());
    for name in ["claude", "agy"] {
        fs::copy(bin.join("codex"), bin.join(name)).unwrap();
    }
    let project = home.join("project");
    let skill = project.join(".agents/skills/chosen");
    fs::create_dir_all(&skill).unwrap();
    fs::write(skill.join("SKILL.md"), "SELECTED_SKILL").unwrap();
    fs::write(project.join("source.rs"), "SELECTED_SOURCE").unwrap();
    let _daemon = Daemon(
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .arg("serve")
            .env_clear()
            .env("HOME", &home)
            .env("OMNI_NATIVE_HOME", &h)
            .env("OPENAI_API_KEY", "fake-must-not-inherit")
            .stdin(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let until = Instant::now() + Duration::from_secs(8);
    while request(&h, "health", json!({})).is_err() {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(25));
    }
    let mut team = default_team();
    team[1].scope = "source.rs".into();
    team[1].permission = "read".into();
    team[1].skills = vec!["chosen".into()];
    request(&h, "save_team", json!({"name":"Web","team":team})).unwrap();
    let roster = request(&h, "team", json!({"name":"Web"})).unwrap();
    assert_eq!(roster, json!(team));
    for (key, status) in [("VALID", "awaiting_human"), ("MALFORMED", "failed")] {
        let job = json!({"key":key,"goal":key,"team":roster,"rehearsal":false,"project":project});
        let id = request(&h, "start", job).unwrap()["id"].clone();
        loop {
            let run = request(&h, "run", json!({"id":id})).unwrap();
            if run["status"] != "running" {
                assert_eq!(run["status"], status, "{run}");
                if status == "failed" {
                    assert!(run["output"].is_null());
                    assert!(run["error"].as_str().unwrap().contains("reviewer"))
                } else {
                    assert!(
                        run["output"]
                            .as_str()
                            .unwrap()
                            .contains("Reviewed both proposals")
                    )
                }
                break;
            }
            assert!(Instant::now() < until);
            thread::sleep(Duration::from_millis(30));
        }
    }
    assert_eq!(
        fs::read_to_string(project.join("source.rs")).unwrap(),
        "SELECTED_SOURCE"
    );
}

#[test]
fn paused_run_blocks_at_next_stage_and_resumes_with_typed_events() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&h);
    let id = request(&h, "start", start(&h, "pause")).unwrap()["id"].clone();
    request(&h, "pause", json!({"id":id})).unwrap();
    thread::sleep(Duration::from_millis(990));
    let run = request(&h, "run", json!({"id":id})).unwrap();
    assert_eq!(run["status"], "paused");
    assert_eq!(run["phase"], "think");
    assert!(request(&h, "start", start(&h, "conflict")).is_err());
    request(&h, "resume", json!({"id":id})).unwrap();
    let until = Instant::now() + Duration::from_secs(6);
    let mut after = 0;
    let mut kinds = Vec::new();
    loop {
        let page = request(&h, "events", json!({"id":id,"after":after})).unwrap();
        for event in page.as_array().unwrap() {
            let seq = event["seq"].as_i64().unwrap();
            assert!(seq > after);
            after = seq;
            kinds.push(event["kind"].as_str().unwrap().to_owned());
        }
        if kinds.last().is_some_and(|s| s == "awaiting_human") {
            break;
        }
        assert!(Instant::now() < until, "{kinds:?}");
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(kinds.iter().filter(|s| s.as_str() == "proposal").count(), 2);
    assert!(kinds.iter().any(|s| s == "review_approved"));
    assert!(kinds.iter().any(|s| s == "resumed"));
}

#[test]
fn concurrent_duplicate_submissions_start_once_and_paused_jobs_can_cancel() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&h);
    let starts = thread::scope(|s| {
        let calls = (0..6)
            .map(|_| s.spawn(|| request(&h, "start", start(&h, "one-key")).unwrap()))
            .collect::<Vec<_>>();
        calls
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(starts.iter().filter(|v| v["replayed"] == false).count(), 1);
    assert!(starts.iter().all(|s| s["id"] == 1));
    request(&h, "pause", json!({"id":1})).unwrap();
    thread::sleep(Duration::from_millis(520));
    request(&h, "cancel", json!({"id":1})).unwrap();
    let until = Instant::now() + Duration::from_secs(2);
    while request(&h, "run", json!({"id":1})).unwrap()["status"] != "cancelled" {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(20));
    }
    let preview = request(&h, "handoff", json!({"id":1})).unwrap();
    assert!(preview.as_str().unwrap().contains("cancelled"));
    let mut retry = start(&h, "retry");
    retry["parent"] = json!(1);
    retry["share_handoff"] = json!(true);
    request(&h, "start", retry).unwrap();
    let events = request(&h, "events", json!({"id":2})).unwrap();
    assert_eq!(events[1]["kind"], "handoff");
}

#[test]
fn declines_insecure_storage_and_unexpected_payment_options() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let insecure = dir.path().join("insecure");
    std::fs::create_dir(&insecure).unwrap();
    std::fs::set_permissions(&insecure, std::fs::Permissions::from_mode(0o755)).unwrap();
    let res = Command::new(env!("CARGO_BIN_EXE_omni-core"))
        .arg("serve")
        .env("OMNI_NATIVE_HOME", &insecure)
        .output()
        .unwrap();
    assert!(!res.status.success());
    assert!(!insecure.join("core.sqlite3").exists());
    let h = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&h);
    let mut data = start(&h, "forged");
    data["allow_payment"] = json!(true);
    assert!(request(&h, "start", data).is_err());
    let mut data = start(&h, "secret");
    data["team"][2]["skills"] = json!(["sk-ant-fake"]);
    assert!(request(&h, "start", data).is_err());
}

#[test]
fn development_requires_an_immutable_suite_and_has_no_remote_approval() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&home);
    let mut roster = default_team();
    roster[1].permission = "edit".into();
    roster[1].scope = "value.py".into();
    let mut job = start(&home, "unsafe");
    job["team"] = json!(roster);
    job["rehearsal"] = json!(false);
    assert!(request(&home, "start", job.clone()).is_err());
    job["test"] = json!("value.py");
    assert!(request(&home, "start", job.clone()).is_err());
    job["test"] = json!("test_value.py");
    job["allow_paid"] = json!(true);
    assert!(request(&home, "start", job.clone()).is_err());
    job["team"][0]["connection"] = json!("api");
    job["team"][0]["model"] = json!("paid");
    assert!(request(&home, "start", job).is_err());
    assert_eq!(request(&home, "history", json!({})).unwrap(), json!([]));
    for method in ["approve", "apply", "integrate"] {
        assert!(
            request(&home, method, json!({"id":1}))
                .unwrap_err()
                .to_string()
                .contains("Unknown method")
        );
    }
    let result = Command::new(env!("CARGO_BIN_EXE_omni-core"))
        .env("OMNI_NATIVE_HOME", &home)
        .args(["integrate", "1"])
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(!result.status.success());
    assert!(String::from_utf8_lossy(&result.stderr).contains("terminal"));
}

#[cfg(target_os = "macos")]
#[test]
fn coordinate_cli_recovers_quota_and_replays_the_review_after_restart() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let state = home.join("state");
    let project = home.join("project");
    let team = install_recovery_fixture(&home);
    let command = || recovery_command(&home);
    let start = || start_recovery_daemon(&home);
    let cli = |args: &[&str]| recovery_cli(&home, args);
    let daemon = start();
    cli(&["save", "Recovery", "team.json"]);
    let job = [
        "coordinate",
        "project",
        "quota",
        "sum",
        "Recovery",
        "test.js",
    ];
    cli(&job);
    let log = cli(&["watch", "1"]);
    assert!(!log.contains("PRIVATE"));
    let events = log
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(
        events
            .iter()
            .filter(|e| e["kind"] == "task_started")
            .count(),
        3
    );
    for kind in [
        "graph_revised",
        "task_failed",
        "tests_passed",
        "review_approved",
    ] {
        assert_eq!(events.iter().filter(|e| e["kind"] == kind).count(), 1);
    }
    let graph = cli(&["graph", "1"]);
    let view: Value = serde_json::from_str(&graph).unwrap();
    assert_eq!(view["status"], "awaiting_human");
    assert_eq!(view["revision"], 1);
    assert_eq!(view["tasks"][1]["worker"], "Frontend");
    assert_eq!(view["tasks"][1]["executor"], "Backend");
    let snapshot = request(&state, "snapshot", json!({"id":1})).unwrap();
    assert_eq!(snapshot["graph"], view);
    assert_eq!(snapshot["run"]["status"], view["status"]);
    assert_eq!(snapshot["through_seq"], events.last().unwrap()["seq"]);
    assert_eq!(view["tasks"][1]["task_attempt"], 2);
    assert_eq!(view["edges"], json!([{"from":"a","to":"b"}]));
    assert_eq!(
        view["waves"],
        json!([{"wave":1,"tasks":["a"]},{"wave":2,"tasks":["b"]}])
    );
    assert_eq!(view["tasks"][1]["blocked_by"], json!([]));
    let timeline: Value = serde_json::from_str(&cli(&["timeline", "1"])).unwrap();
    let items = timeline["items"].as_array().unwrap();
    let moved = items.iter().find(|e| e["kind"] == "graph_revised").unwrap();
    let change = &moved["data"]["changes"][0];
    assert_eq!(change["from_worker"], "Frontend");
    assert_eq!(change["worker"], "Backend");
    assert_eq!(change["depends_on"], json!(["a"]));
    assert_eq!(
        items
            .iter()
            .filter(|e| e["kind"] == "task_completed" && e["data"]["id"] == "a")
            .count(),
        1
    );
    for secret in [
        "checkpoint",
        "PRIVATE",
        "module.exports",
        "BASE_A",
        "Sum checked",
    ] {
        assert!(!timeline.to_string().contains(secret), "{secret}");
    }
    let first = request(&state, "timeline", json!({"id":1,"limit":2})).unwrap();
    assert_eq!(first["items"].as_array().unwrap().len(), 2);
    assert_eq!(first["has_more"], true);
    let next = request(
        &state,
        "timeline",
        json!({"id":1,"after":first["next_after"],"through":first["through_seq"]}),
    )
    .unwrap();
    assert_eq!(next["items"].as_array().unwrap(), &items[2..]);
    assert!(request(&state, "timeline", json!({"id":1,"after":2,"through":1})).is_err());
    assert!(request(&state, "timeline", json!({"id":1,"limit":0})).is_err());
    let history: Value =
        serde_json::from_str(&cli(&["history", "--project", project.to_str().unwrap()])).unwrap();
    assert_eq!(history[0]["mode"], "coordinate");
    assert_eq!(history[0]["id"], 1);
    assert_eq!(
        request(&state, "history", json!({"project":home})).unwrap(),
        json!([])
    );
    assert_eq!(
        request(&state, "projects", json!({})).unwrap()[0]["last_id"],
        1
    );
    let diff = cli(&["changes", "1"]);
    assert!(diff.contains("module.exports=1") && diff.contains("module.exports=2"));
    let manifest = request(&state, "changes", json!({"id":1})).unwrap();
    assert_eq!(manifest["files"].as_array().unwrap().len(), 2);
    let digest = &manifest["digest"];
    let candidate = json!({"id":1,"digest":digest});
    assert!(request(&state, "patch", json!({"id":1,"digest":"stale"})).is_err());
    let pending = request(&state, "ship", json!({"id":1})).unwrap();
    assert_eq!(pending["state"], "pending_decision");
    assert!(request(&state, "ship_draft", candidate.clone()).is_err());
    assert_eq!(
        request(&state, "git_status", json!({"id":1})).unwrap()["state"],
        "pending_decision"
    );
    assert_eq!(pending["can_export"], false);
    assert_eq!(pending["digest"], *digest);
    assert!(request(&state, "export_patch", candidate.clone()).is_err());
    let patch = request(&state, "patch", candidate.clone()).unwrap();
    let key = digest.as_str().unwrap();
    cli(&["select-patch", "1", key]);
    let selected: Value = serde_json::from_str(&cli(&["ship", "1"])).unwrap();
    assert_eq!(selected["state"], "ready");
    let git: Value = serde_json::from_str(&cli(&["git-status", "1"])).unwrap();
    assert_eq!(git["state"], "not_repository");
    assert_eq!(git["can_commit"], false);
    let draft: Value = serde_json::from_str(&cli(&["ship-draft", "1", key])).unwrap();
    assert_eq!(draft["digest"], *digest);
    assert_eq!(draft["published"], false);
    assert!(
        draft["pull_request"]["body"]
            .as_str()
            .unwrap()
            .contains("test.js")
    );
    assert!(draft["release_notes"].as_str().unwrap().contains("a.js"));
    assert!(
        !draft.to_string().contains("PRIVATE") && !draft.to_string().contains("module.exports")
    );
    assert!(request(&state, "ship_draft", json!({"id":1,"digest":"wrong"})).is_err());
    assert!(request(&state, "git_status", json!({"id":1,"command":"git push"})).is_err());
    let git_cli = |args: &[&str]| {
        let out = Command::new("/usr/bin/git")
            .env_clear()
            .env("HOME", &home)
            .env("PATH", "/usr/bin:/bin")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .current_dir(&project)
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "{args:?}");
        String::from_utf8(out.stdout)
            .unwrap()
            .trim_end()
            .to_string()
    };
    git_cli(&["init", "-q", "-b", "main"]);
    git_cli(&["config", "user.name", "Local test"]);
    git_cli(&["config", "user.email", "test@example.invalid"]);
    git_cli(&["add", "a.js", "b.js", "test.js"]);
    git_cli(&["commit", "-qm", "fixture"]);
    let ready: Value = serde_json::from_str(&cli(&["git-status", "1"])).unwrap();
    assert_eq!(ready["state"], "ready", "{ready}");
    assert_eq!(ready["head"], git_cli(&["rev-parse", "HEAD"]));
    assert_eq!(draft["suggested_branch"], ready["branch"]);
    let refused = command().args(["git-commit", "1", key]).output().unwrap();
    assert!(!refused.status.success());
    assert!(String::from_utf8_lossy(&refused.stderr).contains("terminal"));
    assert_eq!(git_cli(&["branch", "--list", "codex/*"]), "");
    assert_eq!(selected["test"], "test.js");
    assert_eq!(selected["can_export"], true);
    assert_eq!(selected["file_count"], 2);
    assert!(!selected.to_string().contains("module.exports"));
    assert!(request(&state, "export_patch", json!({"id":1,"digest":"stale"})).is_err());
    let saved: Value =
        serde_json::from_str(&cli(&["export-patch", "1", key, "review.patch"])).unwrap();
    use sha2::{Digest, Sha256};
    assert_eq!(
        saved["patch_sha256"],
        format!(
            "{:x}",
            Sha256::digest(patch["patch"].as_str().unwrap().as_bytes())
        )
    );
    assert_eq!(
        fs::read_to_string(home.join("review.patch")).unwrap(),
        patch["patch"]
    );
    assert!(
        !command()
            .args(["export-patch", "1", key, "review.patch"])
            .output()
            .unwrap()
            .status
            .success()
    );
    fs::write(home.join("check.patch"), patch["patch"].as_str().unwrap()).unwrap();
    assert!(
        Command::new("git")
            .current_dir(&project)
            .args(["apply", "--check", "../check.patch"])
            .status()
            .unwrap()
            .success()
    );
    assert_eq!(
        request(&state, "evidence", candidate.clone()).unwrap()["evidence"]["test"],
        "test.js"
    );
    assert!(
        request(
            &state,
            "diff",
            json!({"id":1,"digest":digest,"path":"test.js"})
        )
        .is_err()
    );
    let submitted: Value = serde_json::from_str(&cli(&[
        "interactive",
        "--manual-recovery",
        "coordinate",
        "project",
        "manual",
        "manual-check",
        "Recovery",
        "test.js",
    ]))
    .unwrap();
    assert_eq!(submitted["id"], 2);
    let plan = wait_gate(&state, 2, "plan");
    assert_eq!(plan["waves"], json!([{"wave":1,"tasks":["a","b"]}]));
    cli(&["approve-plan", "2", "1"]);
    let gate = wait_gate(&state, 2, "recovery");
    assert_eq!(gate["options"], json!(["Backend"]));
    assert_eq!(
        gate,
        request(&state, "recovery_options", json!({"id":2,"task_id":"b"})).unwrap()
    );
    assert!(
        request(
            &state,
            "retry_task",
            json!({"id":2,"version":1,"task_id":"b","worker":"Frontend"})
        )
        .is_err()
    );
    assert_eq!(
        serde_json::from_str::<Value>(&cli(&["recovery-options", "2", "b"])).unwrap(),
        gate
    );
    cli(&["reassign-task", "2", "1", "b", "Backend"]);
    let gate = wait_gate(&state, 2, "correction");
    assert_eq!(gate["findings"][0]["id"], "F1");
    let decision =
        json!({"id":2,"version":1,"task_id":"a","finding_ids":["F1"],"note":"Please verify"});
    assert!(request(&state, "send_correction", decision).is_err());
    cli(&["send-correction", "2", "1", "b", "Please verify", "F1"]);
    let log = cli(&["watch", "2"]);
    assert!(log.contains("task_reused"));
    let view = request(&state, "snapshot", json!({"id":2})).unwrap();
    assert_eq!(view["run"]["status"], "awaiting_human", "{view}");
    let d = request(&state, "changes", json!({"id":2})).unwrap();
    request(
        &state,
        "decide_candidate",
        json!({"id":2,"digest":d["digest"],"accept":false}),
    )
    .unwrap();
    assert!(request(&state, "changes", json!({"id":2})).is_err());
    assert_eq!(
        request(&state, "ship", json!({"id":2})).unwrap()["state"],
        "rejected"
    );
    assert!(request(&state, "export_patch", json!({"id":2,"digest":d["digest"]})).is_err());
    let mut routed = team.clone();
    routed[0].provider = "agy".into();
    routed[3].provider = "agy".into();
    let mut routed = json!(routed);
    for ix in [0, 3] {
        routed[ix]["fallback_clis"] = json!([{"provider":"codex"}]);
    }
    request(&state, "save_team", json!({"name":"Routed","team":routed})).unwrap();
    cli(&[
        "coordinate",
        "project",
        "routed",
        "sum",
        "Routed",
        "test.js",
    ]);
    let log = cli(&["watch", "3"]);
    assert!(!log.contains("PRIVATE"));
    let recovered = request(&state, "snapshot", json!({"id":3})).unwrap();
    assert_eq!(recovered["run"]["status"], "awaiting_human");
    assert_eq!(recovered["run"]["team"][0]["provider"], "agy");
    assert_eq!(recovered["graph"]["revision"], 1);
    for role in ["lead", "reviewer"] {
        assert_eq!(recovered["roles"][role]["provider"], "codex");
        assert_eq!(recovered["roles"][role]["switches"], 1);
    }
    let routes = request(&state, "timeline", json!({"id":3})).unwrap();
    assert_eq!(
        routes["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|v| v["kind"] == "role_switched")
            .count(),
        2
    );
    let providers = request(&state, "providers", json!({"id":3})).unwrap();
    assert_eq!(providers["agy"]["quota"], "exhausted");
    assert_eq!(providers["agy"]["observations"], 1);
    assert_eq!(providers["agy"]["version"], "offline 1.0");
    assert_eq!(providers["codex"]["available"], true);
    assert_eq!(
        request(&state, "providers", json!({})).unwrap()["agy"]["quota"],
        "unknown"
    );
    assert_eq!(providers["codex"]["quota"], "unknown");
    assert!(providers["codex"]["observations"].as_u64().unwrap() >= 3);
    assert!(!providers.to_string().contains("PRIVATE"));
    let projects: Value = serde_json::from_str(&cli(&["projects"])).unwrap();
    assert_eq!(projects[0]["run_count"], 3);
    let prior = request(
        &state,
        "history",
        json!({"project":project,"before":3,"limit":1}),
    )
    .unwrap();
    assert_eq!(prior[0]["id"], 2);
    assert_eq!(prior.as_array().unwrap().len(), 1);
    // An actual failed reviewer process retries only the review with the same candidate.
    let mut reviewers = json!(team);
    reviewers[3]["provider"] = json!("claude");
    reviewers[3]["fallback_clis"] = json!([{"provider":"codex","model":"test-model"}]);
    request(
        &state,
        "save_team",
        json!({"name":"ReviewBackup","team":reviewers}),
    )
    .unwrap();
    cli(&[
        "coordinate",
        "project",
        "reviewer",
        "reviewer-login",
        "ReviewBackup",
        "test.js",
    ]);
    let review_log = cli(&["watch", "4"]);
    assert!(!review_log.contains("PRIVATE"));
    let history: Vec<Value> = review_log
        .lines()
        .map(|e| serde_json::from_str(e).unwrap())
        .collect();
    for event in [
        "role_switched",
        "tests_passed",
        "review_approved",
        "workspace_opened",
    ] {
        assert_eq!(history.iter().filter(|e| e["kind"] == event).count(), 1);
    }
    let info: Value = serde_json::from_str(&cli(&["providers", "4"])).unwrap();
    assert_eq!(info["claude"]["auth"], "sign_in_required");
    assert_eq!(info["codex"]["last_model"], "test-model");
    assert_eq!(info["codex"]["requested_models"], json!(["test-model"]));
    let reviewed: Value = serde_json::from_str(&cli(&["snapshot", "4"])).unwrap();
    assert_eq!(reviewed["roles"]["reviewer"]["model"], "test-model");
    assert_eq!(reviewed["roles"]["lead"]["switches"], 0);
    assert_eq!(reviewed["graph"]["attempt"], 1);
    drop(daemon);
    let _next = start();
    assert_eq!(request(&state, "ship", json!({"id":1})).unwrap(), selected);
    assert_eq!(
        request(&state, "git_status", json!({"id":1})).unwrap(),
        ready
    );
    assert_eq!(
        request(&state, "ship_draft", candidate.clone()).unwrap(),
        draft
    );
    assert_eq!(cli(&["graph", "1"]), graph);
    assert_eq!(
        request(&state, "changes", json!({"id":4})).unwrap()["files"],
        manifest["files"]
    );
    assert_eq!(
        request(&state, "timeline", json!({"id":3})).unwrap(),
        routes
    );
    assert_eq!(
        request(&state, "snapshot", json!({"id":3})).unwrap(),
        recovered
    );
    assert_eq!(
        request(&state, "changes", json!({"id":3})).unwrap()["files"],
        manifest["files"]
    );
    assert_eq!(cli(&["changes", "1"]), diff);
    assert_eq!(
        serde_json::from_str::<Value>(&cli(&job)).unwrap()["replayed"],
        true
    );
    assert_eq!(
        fs::read_to_string(project.join("a.js")).unwrap(),
        "// BASE_A"
    );
    assert_eq!(
        fs::read_to_string(project.join("b.js")).unwrap(),
        "// BASE_B"
    );
    fs::write(project.join("b.js"), "different").unwrap();
    let stale = request(&state, "ship", json!({"id":1})).unwrap();
    assert_eq!(stale["state"], "stale");
    assert!(request(&state, "ship_draft", candidate.clone()).is_err());
    assert_eq!(
        request(&state, "git_status", json!({"id":1})).unwrap()["state"],
        "stale"
    );
    assert_eq!(stale["can_export"], false);
    assert!(request(&state, "export_patch", candidate.clone()).is_err());
    assert!(request(&state, "patch", candidate).is_err());
    assert_eq!(
        request(&state, "integration_status", json!({"id":1})).unwrap()["can_preview"],
        false
    );
}

#[test]
fn desktop_contract_snapshots_are_consistent_across_reconnects() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap().join("svc");
    let daemon = spawn(&home);
    let health = request(&home, "health", json!({})).unwrap();
    assert_eq!(health["protocol"], 1);
    let methods = health["methods"]
        .as_array()
        .expect("Missing RPC capabilities");
    for name in [
        "v1.start",
        "v1.snapshot",
        "v1.events",
        "v1.retry_task",
        "v1.recover",
        "v1.recovery_status",
        "v1.chat",
        "v1.conversation",
        "v1.agents",
        "v1.questions",
        "v1.tools",
        "v1.tool_request",
        "v1.decide_tool",
        "v1.answer_questions",
        "v1.save_team",
        "v1.extensions",
        "v1.ship",
        "v1.export_patch",
        "v1.git_status",
        "v1.ship_draft",
        "v1.graph",
    ] {
        assert!(methods.contains(&json!(name)));
    }
    for name in [
        "v1.approve",
        "v1.integrate",
        "v1.apply",
        "v1.git_commit",
        "v1.push",
        "v1.publish",
    ] {
        assert!(!methods.contains(&json!(name)));
    }
    let job = start(&home, "snapshot");
    request(&home, "start", job.clone()).unwrap();
    assert_eq!(
        request(&home, "ship", json!({"id":1})).unwrap()["state"],
        "unavailable"
    );
    let first = request(&home, "snapshot", json!({"id":1})).unwrap();
    assert_eq!(first["run"]["key"], "snapshot");
    assert_eq!(first["graph"], Value::Null);
    let end = first["through_seq"].as_i64().unwrap();
    assert!(end > 0);
    drop(daemon);
    let _again = spawn(&home);
    let last = request(&home, "snapshot", json!({"id":1})).unwrap();
    assert_eq!(last["run"]["status"], "interrupted");
    assert!(last["through_seq"].as_i64().unwrap() > end);
    let page = request(&home, "events", json!({"id":1,"after":0,"through":end})).unwrap();
    assert_eq!(page.as_array().unwrap().last().unwrap()["seq"], end);
    let delta = request(&home, "events", json!({"id":1,"after":end})).unwrap();
    assert_eq!(
        delta.as_array().unwrap().last().unwrap()["kind"],
        "interrupted"
    );
    assert_eq!(request(&home, "start", job).unwrap()["replayed"], true);
    assert!(request(&home, "snapshot", json!({"id":"1"})).is_err());
    assert!(request(&home, "events", json!({"id":1,"after":2,"through":1})).is_err());
    assert!(request(&home, "events", json!({"id":1,"through":"5"})).is_err());
}

fn wait_gate(home: &Path, id: i64, kind: &str) -> Value {
    let until = Instant::now() + Duration::from_secs(12);
    loop {
        let view = request(home, "snapshot", json!({"id":id})).unwrap();
        if view["gate"]["kind"] == kind {
            return view["gate"].clone();
        }
        assert!(
            Instant::now() < until && view["run"]["status"] == "running",
            "{view}"
        );
        thread::sleep(Duration::from_millis(35));
    }
}

#[test]
fn desktop_gates_are_versioned_and_cancellable() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let h = home.as_path();
    let _daemon = spawn(h);
    let mut job = start(h, "interactive");
    job["interactive"] = json!(true);
    request(h, "start", job).unwrap();
    let first = wait_gate(h, 1, "plan");
    assert_eq!(first["version"], 1);
    assert_eq!(first["tasks"].as_array().unwrap().len(), 2);
    request(
        h,
        "send_lead_message",
        json!({"id":1,"text":"What is next?"}),
    )
    .unwrap();
    request(
        h,
        "request_plan_change",
        json!({"id":1,"version":1,"note":"Include logging"}),
    )
    .unwrap();
    assert_eq!(wait_gate(h, 1, "plan")["version"], 2);
    assert!(request(h, "approve_plan", json!({"id":1,"version":1})).is_err());
    assert!(request(h, "approve_plan", json!({"id":1,"version":2,"team":[]})).is_err());
    request(h, "cancel", json!({"id":1})).unwrap();
    let until = Instant::now() + Duration::from_secs(3);
    while request(h, "run", json!({"id":1})).unwrap()["status"] != "cancelled" {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(25));
    }
    let mut seq = 0;
    let mut kinds = Vec::new();
    loop {
        let page = request(h, "events", json!({"id":1,"after":seq})).unwrap();
        if page.as_array().unwrap().is_empty() {
            break;
        }
        for e in page.as_array().unwrap() {
            seq = e["seq"].as_i64().unwrap();
            kinds.push(e["kind"].clone());
        }
    }
    assert!(kinds.contains(&json!("lead_answer")));
    assert!(!kinds.contains(&json!("assignment")));
}

#[test]
fn project_pages_group_retries_before_applying_the_cursor() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let home = root.join("svc");
    let other = root.join("other");
    std::fs::create_dir(&other).unwrap();
    let _daemon = spawn(&home);
    let mut first = start(&home, "project-a");
    let mut second = start(&home, "project-b");
    second["project"] = json!(other);
    let id = request(&home, "start", first.clone()).unwrap()["id"]
        .as_i64()
        .unwrap();
    let second_id = request(&home, "start", second).unwrap()["id"]
        .as_i64()
        .unwrap();
    request(&home, "cancel", json!({"id":id})).unwrap();
    let deadline = Instant::now() + Duration::from_secs(3);
    while request(&home, "run", json!({"id":id})).unwrap()["status"] != "cancelled" {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(25));
    }
    first["key"] = json!("retry-a");
    first["parent"] = json!(id);
    let latest = request(&home, "start", first).unwrap()["id"]
        .as_i64()
        .unwrap();
    let projects = |params| request(&home, "projects", params).unwrap();
    let page = projects(json!({"limit":1}));
    assert_eq!(page[0]["last_id"], latest);
    assert_eq!(page[0]["run_count"], 2);
    let rest = projects(json!({"before":latest}));
    assert_eq!(rest.as_array().unwrap().len(), 1);
    assert_eq!(rest[0]["last_id"], second_id);
    assert_eq!(rest[0]["project"], json!(other));
    assert_eq!(projects(json!({"before":second_id})), json!([]));
    let previous = request(&home, "history", json!({"project":root,"before":latest})).unwrap();
    assert_eq!(previous.as_array().unwrap().len(), 1);
    assert_eq!(previous[0]["id"], id);
    for id in [latest, second_id] {
        request(&home, "cancel", json!({"id":id})).unwrap();
    }
}

#[test]
fn project_extensions_are_bounded_read_only_and_do_not_leak_configuration() {
    use std::{fs, os::unix::fs::symlink};
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let h = &project.join("svc");
    let _daemon = spawn(h);
    let base = project.join(".agents/skills");
    let put = |name: &str, text: &str| {
        fs::create_dir_all(base.join(name)).unwrap();
        fs::write(base.join(name).join("SKILL.md"), text).unwrap();
    };
    put("review", "PRIVATE skill content");
    put("unsafe", "password=PRIVATE");
    put("huge", &"a".repeat(49153));
    put("empty", "  ");
    symlink(base.join("review"), base.join("link")).unwrap();
    fs::write(
        project.join(".mcp.json"),
        r#"{"mcpServers":{"docs":{"command":"PRIVATE","args":["PRIVATE"]}}}"#,
    )
    .unwrap();
    fs::create_dir(project.join(".claude")).unwrap();
    fs::write(
        project.join(".claude/settings.json"),
        r#"{"enabledPlugins":{"check@local":true,"old@local":false},"env":{"OTHER":"PRIVATE"}}"#,
    )
    .unwrap();
    let mut team = json!(default_team());
    team[1]["skills"] = json!(["review", "gone"]);
    let q = json!({"project":project,"team":team});
    let report = request(h, "extensions", q.clone()).unwrap();
    assert!(!report.to_string().contains("PRIVATE"));
    assert_eq!(report["skills"]["review"]["bytes"], 21);
    for invalid in ["link", "unsafe", "huge", "empty"] {
        assert_eq!(report["skills"][invalid]["status"], "blocked", "{invalid}");
    }
    assert_eq!(report["skills"]["gone"]["status"], "missing");
    assert_eq!(report["agents"]["Backend"]["ready"], false);
    assert_eq!(report["agents"]["Lead"]["ready"], true);
    assert_eq!(report["mcp"]["docs"]["access"], "unsupported");
    assert_eq!(report["plugins"]["check@local"]["enabled"], false);
    assert_eq!(report["plugins"]["old@local"]["configured"], false);
    assert!(request(h, "extensions", json!({"project":"."})).is_err());
    assert!(request(h, "extensions", json!({"project":project,"execute":true})).is_err());
    fs::write(project.join(".mcp.json"), "invalid").unwrap();
    fs::remove_dir_all(&base).unwrap();
    symlink(project.join(".claude"), &base).unwrap();
    let report = request(h, "extensions", q).unwrap();
    assert_eq!(report["sources"]["mcp"], "blocked");
    assert_eq!(report["sources"]["skills"], "blocked");
    assert_eq!(report["agents"]["Backend"]["ready"], false);
}

#[test]
fn skill_pins_bind_actual_inputs_and_survive_preset_changes_and_restart() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let h = &project.join("svc");
    let daemon = spawn(h);
    let path = project.join(".agents/skills/guide");
    fs::create_dir_all(&path).unwrap();
    let file = path.join("SKILL.md");
    fs::write(&file, "PRIVATE guide").unwrap();
    let mut job = start(h, "pinned");
    job["interactive"] = json!(true);
    job["team"][0]["skills"] = json!(["guide"]);
    let inspect =
        |team: &Value| request(h, "extensions", json!({"project":project,"team":team})).unwrap();
    let before = inspect(&job["team"]);
    let pins = &before["agents"]["Lead"]["skill_pins"];
    assert_eq!(pins["guide"].as_str().unwrap().len(), 64);
    job["team"][0]["skill_pins"] = pins.clone();
    request(h, "save_team", json!({"name":"Pinned","team":job["team"]})).unwrap();
    assert_eq!(
        request(h, "team", json!({"name":"Pinned"})).unwrap(),
        job["team"]
    );
    request(h, "start", job.clone()).unwrap();
    wait_gate(h, 1, "plan");
    fs::write(&file, "changed").unwrap();
    request(
        h,
        "save_team",
        json!({"name":"Pinned","team":default_team()}),
    )
    .unwrap();
    let after = inspect(&job["team"]);
    assert_eq!(after["agents"]["Lead"]["ready"], false);
    assert_eq!(after["agents"]["Lead"]["issues"], json!(["pin_mismatch"]));
    drop(daemon);
    let _next = spawn(h);
    let view = request(h, "snapshot", json!({"id":1})).unwrap();
    assert_eq!(view["skill_manifest"]["Lead"], *pins);
    assert!(!view.to_string().contains("PRIVATE"));
    assert_eq!(request(h, "start", job.clone()).unwrap()["replayed"], true);
    job["key"] = json!("drift");
    request(h, "start", job).unwrap();
    let until = Instant::now() + Duration::from_secs(5);
    loop {
        let view = request(h, "snapshot", json!({"id":2})).unwrap();
        if view["run"]["status"] == "failed" {
            assert_eq!(view["run"]["phase"], "skill");
            assert!(view["run"]["error"].as_str().unwrap().contains("pin"));
            assert!(view["skill_manifest"].is_null());
            break;
        }
        assert!(Instant::now() < until, "{view}");
        thread::sleep(Duration::from_millis(40));
    }
}

#[test]
fn skill_preflight_covers_delegation_and_combined_limits() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let h = &project.join("svc");
    let _daemon = spawn(h);
    for name in ["first", "second"] {
        let dir = project.join(".agents/skills").join(name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("SKILL.md"), "x".repeat(25 * 1024)).unwrap();
    }
    let mut team = json!(default_team());
    team[1]["skills"] = json!(["first", "second"]);
    team[1]["fallback_workers"] = json!(["Frontend"]);
    team[0]["skills"] = json!(["second"]);
    team[0]["fallback_clis"] = json!([{"provider":"claude","model":"sonnet"}]);
    let report = request(h, "extensions", json!({"project":project,"team":team})).unwrap();
    assert_eq!(
        report["agents"]["Backend"]["issues"],
        json!(["over_budget"])
    );
    assert_eq!(report["agents"]["Frontend"]["skills"], json!([]));
    assert_eq!(
        report["agents"]["Backend"]["fallback_workers"],
        json!(["Frontend"])
    );
    assert_eq!(
        report["agents"]["Lead"]["fallback_clis"],
        team[0]["fallback_clis"]
    );
    let save = |team: &Value| request(h, "save_team", json!({"name":"Demo","team":team})).unwrap();
    let pin = || {
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .env("OMNI_NATIVE_HOME", h)
            .current_dir(&project)
            .args(["pin-skills", ".", "Demo"])
            .output()
            .unwrap()
    };
    save(&team);
    assert!(!pin().status.success());
    team[1]["skills"] = json!(["first"]);
    save(&team);
    let output = pin();
    assert!(output.status.success());
    let pinned: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        pinned[1]["skill_pins"]["first"],
        report["skills"]["first"]["sha256"]
    );
    assert_eq!(pinned[0]["fallback_clis"], team[0]["fallback_clis"]);
    assert_eq!(request(h, "team", json!({"name":"Demo"})).unwrap(), team);
    save(&pinned);
    fs::write(project.join(".agents/skills/first/SKILL.md"), "different").unwrap();
    assert!(!pin().status.success());
}

#[test]
fn github_receipts_are_local_only_and_never_authorize_network_actions() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&home);
    let methods = request(&home, "health", json!({})).unwrap()["methods"].clone();
    assert!(
        methods
            .as_array()
            .unwrap()
            .contains(&json!("v1.github_status"))
    );
    for method in [
        "github_check",
        "github_draft",
        "github_push",
        "github_publish",
    ] {
        assert!(request(&home, method, json!({"id":1})).is_err());
    }
    assert!(request(&home, "github_status", json!({"id":1})).is_err());
    request(&home, "start", start(&home, "offline")).unwrap();
    assert!(request(&home, "github_status", json!({"id":1,"repo":"org/repo"})).is_err());
    let expected = json!({"id":1,"pr":null,"release":null});
    assert_eq!(
        request(&home, "github_status", json!({"id":1})).unwrap(),
        expected
    );
    let cli = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .env_clear()
            .env("OMNI_NATIVE_HOME", &home)
            .args(args)
            .stdin(Stdio::null())
            .output()
            .unwrap()
    };
    let response = cli(&["github-status", "1"]);
    assert!(response.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&response.stdout).unwrap(),
        expected
    );
    let refused = cli(&["github-draft", "1", "digest", "org/repo", "pr", "main"]);
    assert!(!refused.status.success());
    assert!(String::from_utf8_lossy(&refused.stderr).contains("terminal"));
    let uncommitted = cli(&["github-check", "1", "digest", "org/repo", "pr", "main"]);
    assert!(!uncommitted.status.success());
    assert!(String::from_utf8_lossy(&uncommitted.stderr).contains("commit"));
}

#[test]
fn github_tracking_is_local_only_and_requires_a_verified_target_for_refresh() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let _daemon = spawn(&home);
    let job = start(&home, "no-target");
    request(&home, "start", job).unwrap();
    let methods = request(&home, "health", json!({})).unwrap()["methods"].clone();
    let methods = methods.as_array().unwrap();
    assert!(methods.contains(&json!("v1.github_tracking")));
    assert!(!methods.contains(&json!("v1.github_refresh")));
    for method in [
        "github_refresh",
        "github_merge",
        "github_release",
        "github_ready",
    ] {
        assert!(request(&home, method, json!({"id":1})).is_err());
    }
    for bad in [
        json!({"id":0}),
        json!({"id":1,"refresh":true}),
        json!({"id":1,"repo":"org/repo"}),
    ] {
        assert!(request(&home, "github_tracking", bad).is_err());
    }
    let expected = json!({"id":1,"pr":null,"release":null});
    assert_eq!(
        request(&home, "github_tracking", json!({"id":1})).unwrap(),
        expected
    );
    let cli = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .env_clear()
            .env("OMNI_NATIVE_HOME", &home)
            .args(args)
            .stdin(Stdio::null())
            .output()
            .unwrap()
    };
    let cached = cli(&["github-tracking", "1"]);
    assert!(cached.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&cached.stdout).unwrap(),
        expected
    );
    let refresh = cli(&["github-refresh", "1", "pr"]);
    assert!(!refresh.status.success());
    assert!(String::from_utf8_lossy(&refresh.stderr).contains("verified"));
    assert!(!cli(&["github-refresh", "1", "publish"]).status.success());
    assert_eq!(
        request(&home, "github_tracking", json!({"id":1})).unwrap(),
        expected
    );
}

#[test]
fn github_cli_refresh_survives_offline_restart_without_replaying_network_calls() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let home = root.join("svc");
    let daemon = spawn(&home);
    request(&home, "start", start(&home, "tracking-fixture")).unwrap();
    drop(daemon);
    // Simulate a migrated P4 journal. The test only exercises post-draft reads.
    let receipt = json!({"id":1,"digest":"a".repeat(64),"repo":"org/demo","kind":"pr","reference":"main",
        "repo_id":"R_test","visibility":"PRIVATE","branch":"codex/topic","base_head":"1".repeat(40),
        "commit":"2".repeat(40),"title_sha256":"3".repeat(64),"body_sha256":"4".repeat(64),
        "state":"verified","url":"https://github.com/org/demo/pull/7"});
    let db = rusqlite::Connection::open(home.join("core.sqlite3")).unwrap();
    db.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(1,'ship','Core','github_verified',?1)",[receipt.to_string()]).unwrap();
    drop(db);
    let gh = root.join(".local/bin/gh");
    fs::create_dir_all(gh.parent().unwrap()).unwrap();
    fs::write(&gh,r#"#!/bin/sh
set -eu
test "$GH_HOST" = github.com
test -z "${GH_TOKEN:-}"
echo "$1 $2" >> "$HOME/calls"
case "$1 $2" in
    "repo view") echo '{"id":"R_test","nameWithOwner":"org/demo","isArchived":false,"visibility":"PRIVATE"}' ;;
    "pr view")
        test "$3" = 7
        test "$4" = --repo
        test "$5" = org/demo
        test "$6" = --json
        test ! -e "$HOME/offline" || { echo "PRIVATE sign-in error" >&2; exit 1; }
        cat "$HOME/view.json" ;;
    *) exit 2 ;;
esac
"#).unwrap();
    fs::set_permissions(&gh, fs::Permissions::from_mode(0o700)).unwrap();
    let pr = json!({"number":7,"state":"OPEN","isDraft":false,"isCrossRepository":false,
        "url":receipt["url"],"headRefName":receipt["branch"],"headRefOid":receipt["commit"],
        "baseRefName":"main","baseRefOid":receipt["base_head"],"reviewDecision":"APPROVED",
        "statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS","name":"PRIVATE"}]});
    fs::write(root.join("view.json"), pr.to_string()).unwrap();
    let cli = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_omni-core"))
            .env_clear()
            .env("HOME", &root)
            .env("OMNI_NATIVE_HOME", &home)
            .env("GH_TOKEN", "not-forwarded")
            .args(args)
            .stdin(Stdio::null())
            .output()
            .unwrap()
    };
    let daemon = spawn(&home);
    let ok = cli(&["github-refresh", "1", "pr"]);
    assert!(ok.status.success(), "{ok:?}");
    let view: Value = serde_json::from_slice(&ok.stdout).unwrap();
    assert_eq!(view["last_success"]["review"], "approved");
    assert_eq!(view["last_success"]["ci"]["state"], "passed");
    fs::write(root.join("offline"), "").unwrap();
    let failure = cli(&["github-refresh", "1", "pr"]);
    assert!(!failure.status.success());
    assert!(!String::from_utf8_lossy(&failure.stderr).contains("PRIVATE"));
    drop(daemon);
    let _next = spawn(&home);
    let cached = cli(&["github-tracking", "1"]);
    assert!(cached.status.success());
    let data: Value = serde_json::from_slice(&cached.stdout).unwrap();
    assert_eq!(data["pr"]["outcome"], "failed");
    assert_eq!(data["pr"]["last_success"], view["last_success"]);
    assert_eq!(
        request(&home, "github_tracking", json!({"id":1})).unwrap(),
        data
    );
    let events = request(&home, "timeline", json!({"id":1})).unwrap();
    assert!(!events.to_string().contains("PRIVATE"));
    assert_eq!(
        events["items"].as_array().unwrap().last().unwrap()["kind"],
        "github_refresh_failed"
    );
    assert_eq!(
        fs::read_to_string(root.join("calls")).unwrap(),
        "repo view\npr view\nrepo view\npr view\n"
    );
}

#[test]
fn crash_recovery_preserves_revised_plan_and_requires_fresh_approval() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("svc");
    let h = home.as_path();
    let daemon = spawn(h);
    let mut job = start(h, "before crash");
    job["interactive"] = json!(true);
    request(h, "start", job).unwrap();
    wait_gate(h, 1, "plan");
    request(
        h,
        "request_plan_change",
        json!({"id":1,"version":1,"note":"Verify logging"}),
    )
    .unwrap();
    let revised = wait_gate(h, 1, "plan");
    assert_eq!(revised["version"], 2);
    let resume = json!({"id":1,"key":"after crash"});
    assert!(request(h, "recover", resume.clone()).is_err());
    drop(daemon);
    let daemon = spawn(h);
    let status = request(h, "recovery_status", json!({"id":1})).unwrap();
    assert_eq!(status["state"], "available");
    assert_eq!(status["pending_gate"], "plan");
    assert!(!status.to_string().contains("Verify logging"));
    assert!(
        request(
            h,
            "recover",
            json!({"id":1,"key":"other","interactive":false})
        )
        .is_err()
    );
    assert!(request(h, "recover", json!({"id":1,"key":"before crash"})).is_err());
    let mut replies = thread::scope(|s| {
        let attempts: Vec<_> = (0..3)
            .map(|_| s.spawn(|| request(h, "recover", resume.clone()).unwrap()))
            .collect();
        attempts
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>()
    });
    replies.sort_by_key(|v| v["replayed"].as_bool());
    assert_eq!(
        replies,
        vec![
            json!({"id":2,"replayed":false}),
            json!({"id":2,"replayed":true}),
            json!({"id":2,"replayed":true})
        ]
    );
    assert_eq!(
        request(h, "recover", resume.clone()).unwrap(),
        json!({"id":2,"replayed":true})
    );
    assert!(request(h, "recover", json!({"id":1,"key":"duplicate"})).is_err());
    let gate = wait_gate(h, 2, "plan");
    assert_eq!(gate["tasks"], revised["tasks"]);
    assert_eq!(gate["version"], 1);
    assert!(request(h, "approve_plan", json!({"id":1,"version":1})).is_err());
    let view = request(h, "snapshot", json!({"id":2})).unwrap();
    assert_eq!(view["run"]["parent"], 1);
    assert_eq!(view["run"]["interactive"], true);
    drop(daemon);
    let _daemon = spawn(h);
    assert_eq!(
        request(h, "recover", resume).unwrap(),
        json!({"id":2,"replayed":true})
    );
    assert_eq!(
        request(h, "recovery_status", json!({"id":1})).unwrap()["recovered_id"],
        2
    );
    request(h, "recover", json!({"id":2,"key":"third"})).unwrap();
    assert_eq!(wait_gate(h, 3, "plan"), gate);
    request(h, "cancel", json!({"id":3})).unwrap();
    assert!(request(h, "recover", json!({"id":3,"key":"fourth"})).is_err());
}

#[cfg(target_os = "macos")]
fn recovery_command(home: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_omni-core"));
    cmd.current_dir(home)
        .env_clear()
        .env("HOME", home)
        .env("OMNI_NATIVE_HOME", home.join("state"))
        .env("PATH", std::env::var_os("PATH").unwrap())
        .stdin(Stdio::null());
    cmd
}

#[cfg(target_os = "macos")]
fn start_recovery_daemon(home: &Path) -> Daemon {
    let daemon = Daemon(recovery_command(home).arg("serve").spawn().unwrap());
    let until = Instant::now() + Duration::from_secs(5);
    while request(&home.join("state"), "health", json!({})).is_err() {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(25));
    }
    daemon
}

#[cfg(target_os = "macos")]
fn recovery_cli(home: &Path, args: &[&str]) -> String {
    let output = recovery_command(home).args(args).output().unwrap();
    assert!(output.status.success(), "{args:?} {output:?}");
    String::from_utf8(output.stdout).unwrap()
}

#[cfg(target_os = "macos")]
fn install_recovery_fixture(home: &Path) -> Vec<omni_native::Agent> {
    use std::fs;
    let bin = home.join(".local/bin");
    let project = home.join("project");
    fs::create_dir_all(&bin).unwrap();
    fs::create_dir(&project).unwrap();
    assert!(
        Command::new("/usr/bin/cc")
            .args(["tests/fixtures/recovery.c", "-o"])
            .arg(bin.join("codex"))
            .status()
            .unwrap()
            .success()
    );
    for name in ["claude", "agy"] {
        fs::copy(bin.join("codex"), bin.join(name)).unwrap();
    }
    fs::write(project.join("a.js"), "// BASE_A").unwrap();
    fs::write(project.join("b.js"), "// BASE_B").unwrap();
    fs::write(project.join("test.js"),"require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));").unwrap();
    let mut team = default_team();
    team[1].permission = "edit".into();
    team[1].scope = "a.js".into();
    team[2].permission = "edit".into();
    team[2].scope = "b.js".into();
    team[2].fallback_workers.push("Backend".into());
    fs::write(home.join("team.json"), serde_json::to_vec(&team).unwrap()).unwrap();
    team
}

#[cfg(target_os = "macos")]
#[test]
fn crash_recovery_revalidates_graph_and_tests_after_multiple_interruptions() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let state = home.join("state");
    install_recovery_fixture(&home);
    let start = || start_recovery_daemon(&home);
    let cli = |args: &[&str]| recovery_cli(&home, args);
    let daemon = start();
    cli(&["save", "Recovery", "team.json"]);

    cli(&[
        "interactive",
        "--manual-recovery",
        "coordinate",
        "project",
        "manual",
        "manual-check",
        "Recovery",
        "test.js",
    ]);
    wait_gate(&state, 1, "plan");
    cli(&["approve-plan", "1", "1"]);
    wait_gate(&state, 1, "recovery");
    drop(daemon);
    let daemon = start();
    let status: Value = serde_json::from_str(&cli(&["recovery-status", "1"])).unwrap();
    assert_eq!(status["pending_gate"], "recovery");
    assert_eq!(status["checkpoint_tasks"], json!(["a"]));
    cli(&["recover", "1", "recover-a"]);
    wait_gate(&state, 2, "plan");
    cli(&["approve-plan", "2", "1"]);
    wait_gate(&state, 2, "recovery");
    assert_eq!(
        request(&state, "graph", json!({"id":2})).unwrap()["tasks"][0]["reused"],
        true
    );
    cli(&["reassign-task", "2", "1", "b", "Backend"]);
    wait_gate(&state, 2, "correction");
    drop(daemon);
    let daemon = start();
    let status = request(&state, "recovery_status", json!({"id":2})).unwrap();
    assert_eq!(status["pending_gate"], "correction");
    assert_eq!(status["checkpoint_tasks"], json!(["a", "b"]));
    cli(&["recover", "2", "recover-b"]);
    wait_gate(&state, 3, "plan");
    drop(daemon);
    let daemon = start();
    cli(&["recover", "3", "recover-c"]);
    wait_gate(&state, 4, "plan");
    cli(&["approve-plan", "4", "1"]);
    wait_gate(&state, 4, "correction");
    let graph = request(&state, "graph", json!({"id":4})).unwrap();
    assert!(
        graph["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .all(|t| t["reused"] == true)
    );
    cli(&["send-correction", "4", "1", "b", "Please verify", "F1"]);
    let log = cli(&["watch", "4"]);
    assert!(log.contains("tests_passed") && log.contains("review_approved"));
    assert_eq!(
        request(&state, "run", json!({"id":4})).unwrap()["status"],
        "awaiting_human"
    );
    cli(&[
        "interactive",
        "coordinate",
        "project",
        "drift",
        "sum",
        "Recovery",
        "test.js",
    ]);
    wait_gate(&state, 5, "plan");
    drop(daemon);
    let _daemon = start();
    std::fs::write(home.join("project/a.js"), "// changed").unwrap();
    let status = request(&state, "recovery_status", json!({"id":5})).unwrap();
    assert_eq!(status["state"], "inputs_changed");
    assert!(request(&state, "recover", json!({"id":5,"key":"drift2"})).is_err());
    assert!(request(&state, "run", json!({"id":6})).is_err());
}

#[test]
fn conversation_history_is_paged_and_keyed_even_after_restart() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let daemon = spawn(&h);
    let mut job = start(&h, "chat test");
    job["interactive"] = json!(true);
    request(&h, "start", job).unwrap();
    let gate = wait_gate(&h, 1, "plan");
    let chat = json!({"id":1,"key":"ask-1","text":"Ghi nhớ mã xanh"});
    for bad in [
        json!({"id":1,"key":"x","text":" "}),
        json!({"id":1,"key":"x","text":"a".repeat(8193)}),
        json!({"id":1,"key":"x","text":"password=private"}),
        json!({"id":1,"key":"x","text":"bad\u{0}text"}),
        json!({"id":1,"key":"x","text":"ok","approve":true}),
        json!({"id":1,"key":"","text":"ok"}),
        json!({"id":1,"text":"missing key"}),
    ] {
        assert!(request(&h, "chat", bad).is_err());
    }
    let replies = thread::scope(|scope| {
        let calls: Vec<_> = (0..4)
            .map(|_| scope.spawn(|| request(&h, "chat", chat.clone()).unwrap()))
            .collect();
        calls
            .into_iter()
            .map(|c| c.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(replies.iter().filter(|r| r["replayed"] == false).count(), 1);
    assert!(
        replies
            .iter()
            .all(|r| r["message_id"] == 1 && r["accepted"] == true)
    );
    assert!(request(&h, "chat", json!({"id":1,"key":"ask-1","text":"changed"})).is_err());
    request(
        &h,
        "send_lead_message",
        json!({"id":1,"text":"Legacy question"}),
    )
    .unwrap();
    let first = wait_conversation(&h, 1, 2);
    assert_eq!(first["items"][0]["question"], chat["text"]);
    assert_eq!(first["items"][1]["question"], "Legacy question");
    assert_eq!(first["items"][1]["state"], "answered");
    assert_eq!(first["can_send"], true);
    assert_eq!(
        request(&h, "snapshot", json!({"id":1})).unwrap()["gate"],
        gate
    );
    request(
        &h,
        "chat",
        json!({"id":1,"key":"more","text":"ế".repeat(1200)}),
    )
    .unwrap();
    let second = wait_conversation(&h, 1, 3);
    assert_eq!(second["items"][2]["message_id"], 3);
    let page = request(
        &h,
        "conversation",
        json!({"id":1,"through":first["through_seq"],"limit":1}),
    )
    .unwrap();
    assert_eq!(page["items"], json!([first["items"][1]]));
    assert_eq!(page["has_more"], true);
    assert_eq!(page["next_before"], 2);
    let earlier = request(
        &h,
        "conversation",
        json!({"id":1,"through":page["through_seq"],"before":page["next_before"]}),
    )
    .unwrap();
    assert_eq!(earlier["items"], json!([first["items"][0]]));
    assert_eq!(earlier["has_more"], false);
    for bad in [
        json!({"id":1,"limit":0}),
        json!({"id":1,"through":99999}),
        json!({"id":1,"before":-1}),
        json!({"id":2}),
        json!({"id":1,"bogus":true}),
    ] {
        assert!(request(&h, "conversation", bad).is_err());
    }
    request(&h, "pause", json!({"id":1})).unwrap();
    assert!(request(&h, "chat", json!({"id":1,"key":"deny","text":"paused"})).is_err());
    assert_eq!(
        request(&h, "conversation", json!({"id":1})).unwrap()["can_send"],
        false
    );
    drop(daemon);
    let _daemon = spawn(&h);
    let stopped = request(&h, "conversation", json!({"id":1})).unwrap();
    assert_eq!(stopped["items"], second["items"]);
    assert_eq!(stopped["can_send"], false);
    assert_eq!(request(&h, "chat", chat.clone()).unwrap()["replayed"], true);
    assert!(request(&h, "chat", json!({"id":1,"key":"other","text":"stopped"})).is_err());
    request(&h, "recover", json!({"id":1,"key":"next"})).unwrap();
    wait_gate(&h, 2, "plan");
    let next = request(&h, "conversation", json!({"id":2})).unwrap();
    assert_eq!(next["parent"], 1);
    assert_eq!(next["items"], json!([]));
    let mut fresh = chat;
    fresh["id"] = json!(2);
    assert_eq!(request(&h, "chat", fresh).unwrap()["replayed"], false);
}

fn wait_conversation(home: &Path, id: i64, count: usize) -> Value {
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let response = request(home, "conversation", json!({"id":id})).unwrap();
        let items = response["items"].as_array().unwrap();
        if items.len() == count
            && items
                .iter()
                .all(|m| matches!(m["state"].as_str(), Some("answered" | "failed")))
        {
            return response;
        }
        assert!(Instant::now() < deadline, "{response}");
        thread::sleep(Duration::from_millis(25));
    }
}

#[cfg(target_os = "macos")]
#[test]
fn conversation_cli_retains_only_answered_turns_and_never_controls_the_plan() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    install_recovery_fixture(&home);
    let _daemon = start_recovery_daemon(&home);
    let cli = |args: &[&str]| recovery_cli(&home, args);
    cli(&["save", "Team", "team.json"]);
    cli(&[
        "interactive",
        "coordinate",
        "project",
        "thread",
        "sum",
        "Team",
        "test.js",
    ]);
    let gate = wait_gate(&h, 1, "plan");
    let sent: Value =
        serde_json::from_str(&cli(&["chat", "1", "key-never-forward", "remember-lotus"])).unwrap();
    assert_eq!(sent["message_id"], 1);
    cli(&["chat", "1", "fail", "bad-answer"]);
    cli(&["chat", "1", "followup", "recall-it"]);
    let history = wait_conversation(&h, 1, 3);
    assert_eq!(history["items"][0]["answer"], "blue-42");
    assert_eq!(history["items"][1]["state"], "failed");
    assert_eq!(history["items"][2]["answer"], "remembered-blue-42");
    assert_eq!(history["items"][2]["context_message_ids"], json!([1]));
    let printed: Value = serde_json::from_str(&cli(&["conversation", "1"])).unwrap();
    assert_eq!(printed, history);
    assert_eq!(
        request(&h, "snapshot", json!({"id":1})).unwrap()["gate"],
        gate
    );
    assert!(!cli(&["timeline", "1"]).contains("remember-lotus"));
    assert!(!cli(&["handoff", "1"]).contains("blue-42"));
    cli(&["approve-plan", "1", "1"]);
    cli(&["watch", "1"]);
    assert_eq!(
        request(&h, "run", json!({"id":1})).unwrap()["status"],
        "awaiting_human"
    );
}

#[test]
fn p08_question_gate() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("state");
    let daemon = spawn(&h);
    let mut job = start(&h, "questions");
    job["interactive"] = json!(true);
    job["interactive_questions"] = json!(true);
    request(&h, "start", job).unwrap();
    let gate = wait_gate(&h, 1, "clarification");
    assert_eq!(gate["question_id"], "q1");
    assert!(request(&h, "approve_plan", json!({"id":1,"version":1})).is_err());
    request(
        &h,
        "chat",
        json!({"id":1,"key":"advice","text":"Choose email"}),
    )
    .unwrap();
    assert_eq!(wait_gate(&h, 1, "clarification"), gate);
    let p = json!({"id":1,"question_id":"q1","version":1,"key":"answer","answers":[{"id":"methods","selected":["email"]}]});
    assert!(
        request(
            &h,
            "answer_questions",
            json!({"id":1,"question_id":"q1","version":2,"key":"bad","answers":p["answers"]})
        )
        .is_err()
    );
    request(&h, "pause", json!({"id":1})).unwrap();
    assert!(request(&h, "answer_questions", p.clone()).is_err());
    request(&h, "resume", json!({"id":1})).unwrap();
    let receipts = thread::scope(|scope| {
        let tasks: Vec<_> = (0..3)
            .map(|_| scope.spawn(|| request(&h, "answer_questions", p.clone()).unwrap()))
            .collect();
        tasks
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(
        receipts.iter().filter(|r| r["replayed"] == false).count(),
        1
    );
    assert_eq!(wait_gate(&h, 1, "plan")["version"], 1);
    let history = request(&h, "questions", json!({"id":1})).unwrap();
    assert_eq!(history["groups"][0]["state"], "answered");
    drop(daemon);
    let _daemon = spawn(&h);
    assert_eq!(
        request(&h, "answer_questions", p).unwrap()["replayed"],
        true
    );
    assert_eq!(
        request(
            &h,
            "questions",
            json!({"id":1,"through":history["through_seq"]})
        )
        .unwrap(),
        history
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p08_live_planners_use_answers_before_approval() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    install_recovery_fixture(&home);
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    let team: Value =
        serde_json::from_slice(&std::fs::read(home.join("team.json")).unwrap()).unwrap();
    for coordinated in [false, true] {
        let id = if coordinated { 2 } else { 1 };
        let job = json!({"key":format!("question-{id}"),"project":home.join("project"),"goal":"p08-live","team":team,"rehearsal":false,"interactive":true,"interactive_questions":true,"coordinated":coordinated,"test":"test.js"});
        request(&h, "start", job).unwrap();
        let gate = wait_gate(&h, id, "clarification");
        let answers = home.join("answers.json");
        std::fs::write(
            &answers,
            r#"{"answers":[{"id":"methods","selected":["email"]}]}"#,
        )
        .unwrap();
        let result: Value = serde_json::from_str(&recovery_cli(
            &home,
            &[
                "answer-questions",
                &id.to_string(),
                "q1",
                "1",
                "choice",
                answers.to_str().unwrap(),
            ],
        ))
        .unwrap();
        assert_eq!(result["accepted"], true);
        let plan = wait_gate(&h, id, "plan");
        assert_eq!(plan["version"], 1);
        let activity = request(&h, "timeline", json!({"id":id})).unwrap();
        assert!(
            !activity["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["kind"] == "task_started")
        );
        assert!(!recovery_cli(&home, &["timeline", &id.to_string()]).contains("Method?"));
        assert!(!recovery_cli(&home, &["handoff", &id.to_string()]).contains("selected"));
        assert!(request(&h,"answer_questions",json!({"id":id,"question_id":gate["question_id"],"version":1,"key":"loser","answers":[{"id":"methods","selected":["apple"]}]})).is_err());
        request(&h, "cancel", json!({"id":id})).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while request(&h, "run", json!({"id":id})).unwrap()["status"] != "cancelled" {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(25));
        }
    }
}

#[test]
fn p08_interrupted_question_requires_retry() {
    let dir = tempfile::tempdir().unwrap();
    let h = dir.path().canonicalize().unwrap().join("svc");
    let daemon = spawn(&h);
    let mut job = start(&h, "unanswered");
    job["interactive"] = json!(true);
    job["interactive_questions"] = json!(true);
    request(&h, "start", job).unwrap();
    wait_gate(&h, 1, "clarification");
    drop(daemon);
    let _daemon = spawn(&h);
    assert_eq!(
        request(&h, "questions", json!({"id":1})).unwrap()["groups"][0]["state"],
        "interrupted"
    );
    assert_eq!(
        request(&h, "recovery_status", json!({"id":1})).unwrap()["state"],
        "no_checkpoint"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p08_question_budget_blocks_fourth_group() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    install_recovery_fixture(&home);
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    let team: Value =
        serde_json::from_slice(&std::fs::read(home.join("team.json")).unwrap()).unwrap();
    request(&h,"start",json!({"key":"repeat","project":home.join("project"),"goal":"p08-repeat","team":team,"rehearsal":false,"interactive":true,"interactive_questions":true,"coordinated":true,"test":"test.js"})).unwrap();
    for n in 1..=3 {
        let until = Instant::now() + Duration::from_secs(6);
        loop {
            let gate = wait_gate(&h, 1, "clarification");
            if gate["version"] == n {
                break;
            }
            assert!(Instant::now() < until);
            thread::sleep(Duration::from_millis(25));
        }
        request(&h,"answer_questions",json!({"id":1,"question_id":format!("q{n}"),"version":n,"key":format!("k{n}"),"answers":[{"id":"methods","selected":["email"]}]})).unwrap();
    }
    let until = Instant::now() + Duration::from_secs(6);
    loop {
        let run = request(&h, "run", json!({"id":1})).unwrap();
        if run["status"] == "failed" {
            assert!(
                run["error"]
                    .as_str()
                    .unwrap()
                    .contains("Clarification limit")
            );
            break;
        }
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(25));
    }
    assert_eq!(
        request(&h, "questions", json!({"id":1})).unwrap()["groups"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    assert_eq!(
        request(&h, "graph", json!({"id":1})).unwrap()["tasks"],
        json!([])
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p09_agents_reconnect() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    install_recovery_fixture(&home);
    let daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    recovery_cli(&home, &["save", "Team", "team.json"]);
    recovery_cli(
        &home,
        &[
            "interactive",
            "--manual-recovery",
            "coordinate",
            "project",
            "agents",
            "manual-check",
            "Team",
            "test.js",
        ],
    );
    wait_gate(&h, 1, "plan");
    assert_eq!(
        request(&h, "agents", json!({"id":1})).unwrap()["cards"],
        json!([])
    );
    recovery_cli(&home, &["approve-plan", "1", "1"]);
    wait_gate(&h, 1, "recovery");
    recovery_cli(&home, &["reassign-task", "1", "1", "b", "Backend"]);
    wait_gate(&h, 1, "correction");
    let view = request(&h, "agents", json!({"id":1})).unwrap();
    let b = view["cards"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["card_id"] == "worker:b")
        .unwrap();
    assert_eq!(b["owner"], "Frontend");
    assert_eq!(b["executor"], "Backend");
    assert_eq!(b["attempts"].as_array().unwrap().len(), 2);
    assert_eq!(b["attempts"][0]["reason"], "quota");
    assert!(b["attempts"][0]["turn_id"].is_u64());
    assert!(b["attempts"][1]["elapsed_ms"].is_u64());
    assert_eq!(view["cards"].as_array().unwrap().len(), 3);
    assert!(!view.to_string().contains("BASE_B") && !view.to_string().contains("Check b"));
    let page = request(
        &h,
        "agents",
        json!({"id":1,"through":view["through_seq"],"limit":1}),
    )
    .unwrap();
    let mut cards = page["cards"].as_array().unwrap().clone();
    let mut page = page;
    while page["has_more"] == true {
        page = request(
            &h,
            "agents",
            json!({"id":1,"through":view["through_seq"],"after":page["next_after"],"limit":1}),
        )
        .unwrap();
        cards.extend(page["cards"].as_array().unwrap().iter().cloned());
    }
    assert_eq!(cards, view["cards"].as_array().unwrap().clone());
    for bad in [
        json!({"id":1,"limit":0}),
        json!({"id":1,"through":999999}),
        json!({"id":1,"after":-1}),
        json!({"id":1,"extra":true}),
        json!({"id":999}),
    ] {
        assert!(request(&h, "agents", bad).is_err());
    }
    recovery_cli(
        &home,
        &["send-correction", "1", "1", "b", "Please verify", "F1"],
    );
    recovery_cli(&home, &["watch", "1"]);
    let final_view = request(&h, "agents", json!({"id":1})).unwrap();
    let a = final_view["cards"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["card_id"] == "worker:a")
        .unwrap();
    assert!(a["reused"] == true);
    assert!(a["attempts"].as_array().unwrap().last().unwrap()["turn_id"].is_null());
    assert!(a["attempts"].as_array().unwrap().last().unwrap()["elapsed_ms"].is_null());
    assert_eq!(
        final_view["cards"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["role"] == "reviewer")
            .unwrap()["attempts"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    let printed: Value = serde_json::from_str(&recovery_cli(&home, &["agents", "1"])).unwrap();
    assert_eq!(printed, final_view);
    drop(daemon);
    let _daemon = start_recovery_daemon(&home);
    assert_eq!(
        request(&h, "agents", json!({"id":1,"through":view["through_seq"]})).unwrap(),
        view
    );
    let latest = request(&h, "agents", json!({"id":1})).unwrap();
    assert_eq!(latest["cards"], final_view["cards"]);
    assert!(
        request(
            &h,
            "stop_turn",
            json!({"id":1,"task_id":"b","turn_id":b["attempts"][0]["turn_id"]})
        )
        .is_err()
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p09_reviewer_routes_remain_distinct_from_verdicts() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    for index in [0, 3] {
        team[index].provider = "agy".into();
        team[index].fallback_clis.push(omni_native::FallbackCli {
            provider: "codex".into(),
            model: String::new(),
        });
    }
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    request(&h,"start",json!({"key":"routes","goal":"sum","project":home.join("project"),"team":team,"rehearsal":false,"coordinated":true,"test":"test.js"})).unwrap();
    recovery_cli(&home, &["watch", "1"]);
    let view = request(&h, "agents", json!({"id":1})).unwrap();
    let reviewer = view["cards"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["role"] == "reviewer")
        .unwrap();
    assert_eq!(reviewer["status"], "approved");
    assert_eq!(reviewer["attempts"].as_array().unwrap().len(), 1);
    let attempt = &reviewer["attempts"][0];
    assert_eq!(attempt["configured_provider"], "agy");
    assert_eq!(attempt["provider"], "codex");
    assert_eq!(attempt["observations"][0]["outcome"], "quota");
    assert_eq!(attempt["observations"][1]["outcome"], "response");
    assert!(attempt["turn_id"].is_null());
    assert!(attempt["elapsed_ms"].is_null());
    assert!(!view.to_string().contains("PRIVATE"));
}

#[cfg(target_os = "macos")]
#[test]
fn p10_steering_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    team[2].provider = "claude".into();
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    request(&h,"start",json!({"key":"steer","goal":"p10-steer","project":home.join("project"),"team":team,"rehearsal":false,"interactive":true,"coordinated":true,"test":"test.js"})).unwrap();
    wait_gate(&h, 1, "plan");
    recovery_cli(&home, &["approve-plan", "1", "1"]);
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let s = request(&h, "snapshot", json!({"id":1})).unwrap();
        if s["turns"].as_array().is_some_and(|t| !t.is_empty()) {
            break;
        }
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }
    let p = json!({"id":1,"key":"change","task_id":"b","text":"Include keyboard navigation"});
    let r = request(&h, "steer", p.clone()).unwrap();
    assert_eq!(r["request_id"], "s1");
    assert_eq!(request(&h, "steer", p).unwrap()["replayed"], true);
    let gate = wait_gate(&h, 1, "steering");
    assert_eq!(gate["task_id"], "b");
    let decision = json!({"id":1,"key":"accept","request_id":"s1","version":1,"decision":"accept"});
    assert_eq!(
        request(&h, "decide_steering", decision.clone()).unwrap()["replayed"],
        false
    );
    assert_eq!(
        request(&h, "decide_steering", decision).unwrap()["replayed"],
        true
    );
    recovery_cli(&home, &["watch", "1"]);
    let graph = request(&h, "graph", json!({"id":1})).unwrap();
    assert!(
        graph["tasks"][1]["task"]
            .as_str()
            .unwrap()
            .contains("keyboard")
    );
    assert_eq!(
        request(&h, "run", json!({"id":1})).unwrap()["status"],
        "awaiting_human"
    );
    assert!(!recovery_cli(&home, &["timeline", "1"]).contains("Include keyboard"));
    assert!(!recovery_cli(&home, &["handoff", "1"]).contains("keyboard"));
}

#[cfg(target_os = "macos")]
#[test]
fn p10_streaming_is_transient_and_final_answer_wins() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    team[0].provider = "claude".into();
    team[0].fallback_clis.push(omni_native::FallbackCli {
        provider: "codex".into(),
        model: String::new(),
    });
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    request(&h,"start",json!({"key":"stream","goal":"p10-stream","project":home.join("project"),"team":team,"rehearsal":false,"interactive":true,"coordinated":true,"test":"test.js"})).unwrap();
    wait_gate(&h, 1, "plan");
    request(
        &h,
        "chat",
        json!({"id":1,"key":"stream","text":"Explain the plan"}),
    )
    .unwrap();
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let p = request(&h, "reply_preview", json!({"id":1,"message_id":1})).unwrap();
        assert!(!p.to_string().contains("PRIVATE_REASONING"));
        if p["state"] == "live" {
            assert!(!p["text"].as_str().unwrap().is_empty());
            break;
        }
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(20));
    }
    assert!(request(&h, "conversation", json!({"id":1})).unwrap()["items"][0]["answer"].is_null());
    let history = wait_conversation(&h, 1, 1);
    let preview = request(&h, "reply_preview", json!({"id":1,"message_id":1})).unwrap();
    assert_eq!(preview["state"], "final");
    assert_eq!(preview["text"], history["items"][0]["answer"]);
    request(
        &h,
        "chat",
        json!({"id":1,"key":"fallback","text":"fallback-now"}),
    )
    .unwrap();
    let history = wait_conversation(&h, 1, 2);
    let preview = request(&h, "reply_preview", json!({"id":1,"message_id":2})).unwrap();
    assert_eq!(preview["generation"], 2);
    assert_eq!(preview["text"], "Fallback answer");
    assert_eq!(history["items"][1]["answer"], "Fallback answer");
    assert!(request(&h, "reply_preview", json!({"id":1,"message_id":99})).is_err());
    request(&h, "cancel", json!({"id":1})).unwrap();
}

#[cfg(target_os = "macos")]
#[test]
fn p10_steering_rejection_and_restart_never_reuse_changed_work() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    team[2].provider = "claude".into();
    let daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    for id in 1..=2 {
        request(&h,"start",json!({"key":format!("steer-{id}"),"goal":"p10-steer","project":home.join("project"),"team":team,"rehearsal":false,"interactive":true,"coordinated":true,"test":"test.js"})).unwrap();
        wait_gate(&h, id, "plan");
        request(&h, "approve_plan", json!({"id":id,"version":1})).unwrap();
        let deadline = Instant::now() + Duration::from_secs(8);
        loop {
            let s = request(&h, "snapshot", json!({"id":id})).unwrap();
            if s["turns"].as_array().is_some_and(|t| !t.is_empty()) {
                break;
            }
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(15));
        }
        assert!(
            request(
                &h,
                "steer",
                json!({"id":id,"key":"active","task_id":"a","text":"Change"})
            )
            .is_err()
        );
        request(
            &h,
            "steer",
            json!({"id":id,"key":"pending","task_id":"b","text":"Include keyboard navigation"}),
        )
        .unwrap();
        assert!(
            request(
                &h,
                "steer",
                json!({"id":id,"key":"other","task_id":"b","text":"Another"})
            )
            .is_err()
        );
        wait_gate(&h, id, "steering");
        if id == 2 {
            break;
        }
        let p = json!({"id":id,"request_id":"s1","version":1,"decision":"reject","key":"decision"});
        assert!(
            request(
                &h,
                "decide_steering",
                json!({"id":id,"request_id":"s1","version":2,"decision":"accept","key":"stale"})
            )
            .is_err()
        );
        assert_eq!(
            request(&h, "decide_steering", p.clone()).unwrap()["replayed"],
            false
        );
        assert_eq!(request(&h, "decide_steering", p).unwrap()["replayed"], true);
        assert!(
            request(
                &h,
                "decide_steering",
                json!({"id":id,"request_id":"s1","version":1,"decision":"accept","key":"decision"})
            )
            .is_err()
        );
        recovery_cli(&home, &["watch", &id.to_string()]);
        assert_eq!(
            request(&h, "graph", json!({"id":id})).unwrap()["tasks"][1]["task"],
            "second"
        );
    }
    drop(daemon);
    let _daemon = start_recovery_daemon(&home);
    assert_eq!(
        request(&h, "recovery_status", json!({"id":2})).unwrap()["state"],
        "retry_required"
    );
    assert!(request(&h, "recover", json!({"id":2,"key":"no"})).is_err());
    assert_eq!(
        request(&h, "graph", json!({"id":2})).unwrap()["tasks"][1]["task"],
        "second"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p11_quota_resume_workers_and_roles() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    team[2].fallback_workers.clear();
    let _daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    for (id, role) in [(1, "worker"), (2, "reviewer")] {
        let reset = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
            + 4;
        request(&h,"start",json!({"key":format!("quota-{id}"),"goal":format!("p11-{role} {reset}"),"project":home.join("project"),"team":team,"rehearsal":false,"interactive":true,"coordinated":true,"test":"test.js"})).unwrap();
        wait_gate(&h, id, "plan");
        let receipt: Value = serde_json::from_str(&recovery_cli(
            &home,
            &["quota-policy", &id.to_string(), "wait", "15"],
        ))
        .unwrap();
        assert_eq!(receipt["replayed"], false);
        request(&h, "approve_plan", json!({"id":id,"version":1})).unwrap();
        recovery_cli(&home, &["watch", &id.to_string()]);
        let run = request(&h, "run", json!({"id":id})).unwrap();
        assert_eq!(run["status"], "awaiting_human", "{run}");
        let view = request(&h, "quota", json!({"id":id})).unwrap();
        assert_eq!(view["waits"].as_array().unwrap().len(), 1, "{view}");
        assert_eq!(view["waits"][0]["state"], "resumed");
        assert_eq!(view["waits"][0]["role"], role);
        assert!(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs()
                >= reset
        );
        let graph = request(&h, "graph", json!({"id":id})).unwrap();
        assert_eq!(graph["tasks"][0]["task_attempt"], 1);
        assert_eq!(
            graph["tasks"][1]["task_attempt"],
            if role == "worker" { 2 } else { 1 }
        );
        assert!(
            !recovery_cli(&home, &["timeline", &id.to_string()]).contains("RESOURCE_EXHAUSTED")
        );
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p11_quota_pause_disable_restart() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut team = install_recovery_fixture(&home);
    team[2].fallback_workers.clear();
    let daemon = start_recovery_daemon(&home);
    let h = home.join("state");
    let until = || Instant::now() + Duration::from_secs(8);
    for id in 1..=2 {
        let reset = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
            + 4;
        request(&h,"start",json!({"key":format!("pause-{id}"),"goal":format!("p11-worker {reset}"),"project":home.join("project"),"team":team,"rehearsal":false,"interactive":true,"coordinated":true,"test":"test.js"})).unwrap();
        wait_gate(&h, id, "plan");
        let enable = json!({"id":id,"key":"enable","max_wait_seconds":15});
        request(&h, "set_quota_policy", enable.clone()).unwrap();
        assert!(
            request(
                &h,
                "set_quota_policy",
                json!({"id":id,"key":"enable","max_wait_seconds":14})
            )
            .is_err()
        );
        request(&h, "approve_plan", json!({"id":id,"version":1})).unwrap();
        let deadline = until();
        loop {
            let q = request(&h, "quota", json!({"id":id})).unwrap();
            if !q["waits"].as_array().unwrap().is_empty() {
                break;
            }
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(20));
        }
        request(&h, "pause", json!({"id":id})).unwrap();
        if id == 2 {
            break;
        }
        while std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
            <= reset
        {
            thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(
            request(&h, "graph", json!({"id":id})).unwrap()["tasks"][1]["task_attempt"],
            1
        );
        request(
            &h,
            "set_quota_policy",
            json!({"id":id,"key":"off","max_wait_seconds":0}),
        )
        .unwrap();
        assert_eq!(
            request(&h, "set_quota_policy", enable).unwrap()["replayed"],
            true
        );
        assert_eq!(
            request(&h, "quota", json!({"id":id})).unwrap()["max_wait_seconds"],
            0
        );
        request(&h, "cancel", json!({"id":id})).unwrap();
        let deadline = until();
        while request(&h, "run", json!({"id":id})).unwrap()["status"] != "cancelled" {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(20));
        }
    }
    drop(daemon);
    let _daemon = start_recovery_daemon(&home);
    let q = request(&h, "quota", json!({"id":2})).unwrap();
    assert_eq!(q["active"], false);
    assert_eq!(q["waits"][0]["state"], "interrupted");
    assert_eq!(request(&h, "health", json!({})).unwrap()["running"], 0);
    let child = request(&h, "recover", json!({"id":2,"key":"restart"})).unwrap()["id"].clone();
    wait_gate(&h, child.as_i64().unwrap(), "plan");
    assert_eq!(
        request(&h, "quota", json!({"id":child})).unwrap()["max_wait_seconds"],
        0
    );
    request(&h, "cancel", json!({"id":child})).unwrap();
}

#[cfg(target_os = "macos")]
fn p12_fixture(home: &Path, transport: &str) -> Daemon {
    use sha2::{Digest, Sha256};
    use std::{fs, os::unix::fs::PermissionsExt};
    let mut team = install_recovery_fixture(home);
    team[0].permission = "read".into();
    team[0].scope = "docs".into();
    fs::write(home.join("team.json"), serde_json::to_vec(&team).unwrap()).unwrap();
    fs::create_dir(home.join("project/docs")).unwrap();
    fs::write(home.join("project/docs/checkout.md"), "Checkout guide").unwrap();
    fs::write(
        home.join("project/.mcp.json"),
        r#"{"mcpServers":{"project-only":{"command":"NEVER_RUN"}}}"#,
    )
    .unwrap();
    let daemon = start_recovery_daemon(home);
    let exe = home.join("adapter");
    assert!(
        Command::new("/usr/bin/cc")
            .args(["tests/fixtures/tool.c", "-o"])
            .arg(&exe)
            .status()
            .unwrap()
            .success()
    );
    let pin = format!("{:x}", Sha256::digest(fs::read(&exe).unwrap()));
    let config = home.join("state/tools.json");
    fs::write(&config,json!({"adapters":[{"adapter":"docs-local","operation":"search","transport":transport,"executable":exe,"sha256":pin,"access":"read_only","arguments":["query"],"inputs":["docs/checkout.md"],"result":"text"}]}).to_string()).unwrap();
    fs::set_permissions(config, fs::Permissions::from_mode(0o600)).unwrap();
    recovery_cli(home, &["save", "Docs", "team.json"]);
    daemon
}

#[cfg(target_os = "macos")]
#[test]
fn p12_tool_approval() {
    for (transport, mode, decision) in [
        ("mcp_stdio", "coordinate", "allow_once"),
        ("plugin_json", "develop", "allow_once"),
        ("plugin_json", "coordinate", "deny"),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let h = home.join("state");
        let daemon = p12_fixture(&home, transport);
        let cli =
            |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(&home, args)).unwrap() };
        cli(&[
            "interactive",
            "--local-tools",
            mode,
            "project",
            "run",
            "p12-lookup",
            "Docs",
            "test.js",
        ]);
        let gate = wait_gate(&h, 1, "tool");
        assert!(gate.get("arguments").is_none());
        let tools = cli(&["tools", "1"]);
        assert_eq!(tools["requests"][0]["state"], "pending");
        assert_eq!(tools["adapters"][0]["state"], "trusted");
        assert_eq!(tools["adapters"][0]["eligible"], true);
        assert_eq!(
            tools["discovered"]["mcp"]["project-only"]["access"],
            "unsupported"
        );
        let view = cli(&["tool-request", "1", "t1"]);
        assert_eq!(view["arguments"], json!({"query":"checkout"}));
        assert_eq!(view["inputs"], json!(["docs/checkout.md"]));
        for k in [
            "sha256",
            "input_digest",
            "argument_digest",
            "request_digest",
        ] {
            assert_eq!(view[k].as_str().unwrap().len(), 64);
        }
        let p = json!({"id":1,"request_id":"t1","version":1,"decision":decision,"key":"tool-1"});
        for (k, v) in [
            ("version", json!(2)),
            ("decision", json!("allow")),
            ("arguments", json!({})),
            ("request_id", json!("t2")),
        ] {
            let mut bad = p.clone();
            bad[k] = v;
            assert!(request(&h, "decide_tool", bad).is_err());
        }
        assert_eq!(
            cli(&["decide-tool", "1", "t1", "1", decision, "tool-1"])["replayed"],
            false
        );
        assert_eq!(
            request(&h, "decide_tool", p.clone()).unwrap()["replayed"],
            true
        );
        let mut bad = p.clone();
        bad["decision"] = json!(if decision == "deny" {
            "allow_once"
        } else {
            "deny"
        });
        assert!(request(&h, "decide_tool", bad).is_err());
        let plan = wait_gate(&h, 1, "plan");
        let state = cli(&["tools", "1"]);
        assert_eq!(
            state["requests"][0]["state"],
            if decision == "deny" {
                "denied"
            } else {
                "succeeded"
            }
        );
        let timeline = cli(&["timeline", "1"]);
        assert_eq!(
            timeline["items"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|v| v["kind"] == "tool_started")
                .count(),
            usize::from(decision == "allow_once")
        );
        if decision == "allow_once" {
            assert_eq!(
                plan["tool_results"][0]["result_digest"],
                state["requests"][0]["result_digest"]
            );
        }
        for data in [
            timeline,
            cli(&["handoff", "1"]),
            cli(&["events", "1"]),
            state,
        ] {
            for private in ["fixture excerpt", "Checkout guide", "NEVER_RUN", "checkout"] {
                assert!(!data.to_string().contains(private), "{data}");
            }
        }
        drop(daemon);
        let _restart = start_recovery_daemon(&home);
        assert_eq!(request(&h, "decide_tool", p).unwrap()["replayed"], true);
        assert_eq!(cli(&["recovery-status", "1"])["state"], "retry_required");
    }
}

#[cfg(target_os = "macos")]
fn p12_wait(h: &Path, id: i64, status: &str) {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let run = request(h, "run", json!({"id":id})).unwrap();
        if run["status"] == status {
            return;
        }
        assert!(
            Instant::now() < deadline
                && matches!(run["status"].as_str(), Some("running" | "cancelling")),
            "{run}"
        );
        thread::sleep(Duration::from_millis(35));
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p12_tool_stale_pin_and_snapshot_expire_without_launch() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let _daemon = p12_fixture(&home, "plugin_json");
    for (id, path) in [(1, "project/docs/checkout.md"), (2, "adapter")] {
        let key = format!("stale-{id}");
        recovery_cli(
            &home,
            &[
                "interactive",
                "--local-tools",
                "coordinate",
                "project",
                &key,
                "p12-lookup",
                "Docs",
                "test.js",
            ],
        );
        wait_gate(&h, id, "tool");
        let p =
            json!({"id":id,"request_id":"t1","version":1,"key":"grant","decision":"allow_once"});
        request(&h, "pause", json!({"id":id})).unwrap();
        assert!(request(&h, "decide_tool", p.clone()).is_err());
        request(&h, "resume", json!({"id":id})).unwrap();
        let file = home.join(path);
        let prior = std::fs::read(&file).unwrap();
        std::fs::write(&file, "changed").unwrap();
        assert!(
            request(&h, "decide_tool", p.clone())
                .unwrap_err()
                .to_string()
                .contains("expired")
        );
        std::fs::write(&file, prior).unwrap();
        assert!(request(&h, "decide_tool", p).is_err());
        wait_gate(&h, id, "plan");
        assert_eq!(
            request(&h, "tools", json!({"id":id})).unwrap()["requests"][0]["state"],
            "expired"
        );
        assert!(
            !request(&h, "timeline", json!({"id":id}))
                .unwrap()
                .to_string()
                .contains("tool_started")
        );
        request(&h, "cancel", json!({"id":id})).unwrap();
        p12_wait(&h, id, "cancelled");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p12_tool_cancel_and_unknown_after_crash() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let daemon = p12_fixture(&home, "plugin_json");
    for id in [1, 2] {
        let key = format!("run-{id}");
        recovery_cli(
            &home,
            &[
                "interactive",
                "--local-tools",
                "coordinate",
                "project",
                &key,
                "p12-hang",
                "Docs",
                "test.js",
            ],
        );
        wait_gate(&h, id, "tool");
        let p =
            json!({"id":id,"request_id":"t1","version":1,"key":"grant","decision":"allow_once"});
        request(&h, "decide_tool", p).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while request(&h, "tools", json!({"id":id})).unwrap()["requests"][0]["state"] != "running" {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(25));
        }
        thread::sleep(Duration::from_millis(100));
        if id == 1 {
            request(&h, "cancel", json!({"id":id})).unwrap();
            p12_wait(&h, id, "cancelled");
            assert_eq!(
                request(&h, "tools", json!({"id":id})).unwrap()["requests"][0]["state"],
                "cancelled"
            );
        }
    }
    drop(daemon);
    let _restart = start_recovery_daemon(&home);
    assert_eq!(
        request(&h, "tools", json!({"id":2})).unwrap()["requests"][0]["state"],
        "unknown"
    );
    assert!(request(&h, "recover", json!({"id":2,"key":"child"})).is_err());
    assert_eq!(
        request(
            &h,
            "decide_tool",
            json!({"id":2,"request_id":"t1","version":1,"key":"grant","decision":"allow_once"})
        )
        .unwrap()["replayed"],
        true
    );
    recovery_cli(
        &home,
        &["interactive", "--local-tools", "retry", "2", "fresh"],
    );
    wait_gate(&h, 3, "tool");
    assert!(
        !request(&h, "timeline", json!({"id":3}))
            .unwrap()
            .to_string()
            .contains("tool_started")
    );
    request(&h, "cancel", json!({"id":3})).unwrap();
}

#[cfg(target_os = "macos")]
#[test]
fn p12_tool_limits_and_screening() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let _daemon = p12_fixture(&home, "mcp_stdio");
    for (id, goal) in [(1, "p12-repeat"), (2, "p12-credential"), (3, "p12-lookup")] {
        recovery_cli(
            &home,
            &[
                "interactive",
                "--local-tools",
                "coordinate",
                "project",
                goal,
                goal,
                "Docs",
                "test.js",
            ],
        );
        for n in 1..=if id == 1 { 3 } else { 1 } {
            let gate = wait_gate(&h, id, "tool");
            assert_eq!(gate["version"], n);
            let p = json!({"id":id,"request_id":format!("t{n}"),"version":n,"decision":if id==1{"deny"}else{"allow_once"},"key":format!("choice-{n}")});
            request(&h, "decide_tool", p).unwrap();
        }
        if id == 1 {
            p12_wait(&h, id, "failed");
            assert_eq!(
                request(&h, "tools", json!({"id":id})).unwrap()["requests"]
                    .as_array()
                    .unwrap()
                    .len(),
                3
            );
        } else {
            let plan = wait_gate(&h, id, "plan");
            if id == 2 {
                assert!(plan["tool_results"].is_null());
                assert_eq!(
                    request(&h, "tools", json!({"id":id})).unwrap()["requests"][0]["state"],
                    "failed"
                );
                request(&h, "cancel", json!({"id":id})).unwrap();
                p12_wait(&h, id, "cancelled");
            } else {
                assert_eq!(plan["tool_results"][0]["request_id"], "t1");
                request(&h, "approve_plan", json!({"id":id,"version":1})).unwrap();
                p12_wait(&h, id, "awaiting_human");
                assert_eq!(
                    std::fs::read_to_string(home.join("project/a.js")).unwrap(),
                    "// BASE_A"
                );
            }
        }
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p12_tool_questions_and_untrusted_output_cannot_grant_access() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let _daemon = p12_fixture(&home, "plugin_json");
    recovery_cli(
        &home,
        &[
            "interactive",
            "--questions",
            "--local-tools",
            "coordinate",
            "project",
            "one",
            "p12-clarify",
            "Docs",
            "test.js",
        ],
    );
    let grant =
        json!({"id":1,"request_id":"t1","version":1,"key":"consent","decision":"allow_once"});
    wait_gate(&h, 1, "clarification");
    assert!(request(&h, "decide_tool", grant.clone()).is_err());
    request(&h,"answer_questions",json!({"id":1,"question_id":"q1","version":1,"key":"answer","answers":[{"id":"topic","text":"Docs"}]})).unwrap();
    wait_gate(&h, 1, "tool");
    {
        use std::{
            io::{Read, Write},
            os::unix::net::UnixStream,
        };
        let mut socket = UnixStream::connect(h.join("core.sock")).unwrap();
        let ambiguous = r#"{"jsonrpc":"2.0","id":7,"method":"v1.decide_tool","params":{"id":1,"request_id":"t1","version":1,"decision":"deny","decision":"allow_once","key":"unsafe"}}"#;
        writeln!(socket, "{ambiguous}").unwrap();
        let mut reply = String::new();
        socket.read_to_string(&mut reply).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&reply).unwrap()["error"]["code"],
            -32700
        );
        assert_eq!(wait_gate(&h, 1, "tool")["request_id"], "t1");
    }
    assert!(request(&h, "approve_plan", json!({"id":1,"version":1})).is_err());
    thread::scope(|s| {
        let send = || request(&h, "decide_tool", grant.clone()).unwrap();
        let first = s.spawn(send);
        let second = send();
        assert_ne!(first.join().unwrap()["replayed"], second["replayed"]);
    });
    let plan = wait_gate(&h, 1, "plan");
    assert_eq!(plan["tasks"][0]["writes"], json!(["a.js"]));
    let timeline = request(&h, "timeline", json!({"id":1})).unwrap();
    assert_eq!(
        timeline["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["kind"] == "tool_started")
            .count(),
        1
    );
    assert!(!timeline.to_string().contains("grant write access"));
    assert!(!timeline.to_string().contains("task_started"));
    request(&h, "cancel", json!({"id":1})).unwrap();
}

#[cfg(target_os = "macos")]
fn p13_setup(home: &Path) -> Daemon {
    let mut team = install_recovery_fixture(home);
    team[1].edit_files = vec!["c.js".into()];
    team[2].edit_files = vec!["d.js".into()];
    for path in ["c.js", "d.js"] {
        std::fs::write(home.join("project").join(path), "// original").unwrap();
    }
    std::fs::write(home.join("project/test.js"),"require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js')+require('./c.js')+require('./d.js'),10));").unwrap();
    std::fs::write(home.join("team.json"), serde_json::to_vec(&team).unwrap()).unwrap();
    let daemon = start_recovery_daemon(home);
    recovery_cli(home, &["save", "Replan", "team.json"]);
    daemon
}

#[cfg(target_os = "macos")]
fn p13_job(home: &Path, goal: &str, text: &str) -> Value {
    let h = home.join("state");
    let cli = |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(home, args)).unwrap() };
    let methods = cli(&["health"]);
    for name in ["v1.propose_replan", "v1.replan", "v1.decide_replan"] {
        assert!(
            methods["methods"]
                .as_array()
                .unwrap()
                .contains(&json!(name)),
            "{name}"
        );
    }
    cli(&[
        "interactive",
        "--structural-replans",
        "coordinate",
        "project",
        "test",
        goal,
        "Replan",
        "test.js",
    ]);
    wait_gate(&h, 1, "plan");
    cli(&["approve-plan", "1", "1"]);
    if goal != "p13-auto" {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let v = cli(&["snapshot", "1"]);
            if v["can_propose_replan"] == true {
                break;
            }
            assert!(Instant::now() < deadline, "{v}");
            thread::sleep(Duration::from_millis(25));
        }
        let args = ["propose-replan", "1", "request", text];
        assert_eq!(cli(&args)["replayed"], false);
        assert_eq!(cli(&args)["replayed"], true);
        for key in ["request", "another"] {
            assert!(
                request(
                    &h,
                    "propose_replan",
                    json!({"id":1,"key":key,"text":"other"})
                )
                .is_err()
            );
        }
        assert!(
            request(
                &h,
                "steer",
                json!({"id":1,"key":"other","task_id":"c","text":"changed"})
            )
            .is_err()
        );
    }
    if text != "invalid-plan" {
        let gate = wait_gate(&h, 1, "replan");
        assert_eq!(gate["request_id"], "r1");
        assert!(gate.get("tasks").is_none());
    } else {
        p12_wait(&h, 1, "awaiting_human");
    }
    cli(&["replan", "1", "r1"])
}

#[cfg(target_os = "macos")]
#[test]
fn p13_replan_restart() {
    for accept in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let h = home.join("state");
        let daemon = p13_setup(&home);
        p13_job(&home, "p13-restart", "split");
        let p = json!({"id":1,"request_id":"r1","version":1,"key":"choice","decision":"accept"});
        if accept {
            assert_eq!(
                request(&h, "decide_replan", p.clone()).unwrap()["graph_version"],
                2
            );
        }
        drop(daemon);
        let _restart = start_recovery_daemon(&home);
        let graph = request(&h, "graph", json!({"id":1})).unwrap();
        assert_eq!(graph["graph_version"], if accept { 2 } else { 1 });
        let decision = request(&h, "decide_replan", p);
        if accept {
            assert_eq!(decision.unwrap()["replayed"], true);
        } else {
            assert!(decision.is_err());
            assert_eq!(
                request(&h, "replan", json!({"id":1,"request_id":"r1"})).unwrap()["state"],
                "expired"
            );
        }
        let status = request(&h, "recovery_status", json!({"id":1})).unwrap();
        assert_eq!(status["checkpoint_tasks"], json!(["a"]));
        assert_eq!(
            status["pending_gate"],
            if accept { Value::Null } else { json!("replan") }
        );
        request(&h, "recover", json!({"id":1,"key":"child"})).unwrap();
        let gate = wait_gate(&h, 2, "plan");
        assert_eq!(gate["tasks"][1]["id"], if accept { "b1" } else { "b" });
        request(&h, "approve_plan", json!({"id":2,"version":1})).unwrap();
        p12_wait(&h, 2, "awaiting_human");
        let graph = request(&h, "graph", json!({"id":2})).unwrap();
        assert_eq!(graph["tasks"][0]["reused"], true);
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p13_replan_split_merge_and_lead_recovery() {
    for goal in ["p13-split", "p13-merge", "p13-auto"] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let h = home.join("state");
        let _daemon = p13_setup(&home);
        let preview = p13_job(&home, goal, "private direction");
        assert_eq!(preview["retained"], json!(["a"]));
        assert_eq!(preview["requires_new_run"], false);
        if goal != "p13-merge" {
            assert_eq!(preview["replaced"]["b"], json!(["b1", "b2"]));
            assert_eq!(preview["invalidated"], json!(["b", "c"]));
        }
        let p = json!({"id":1,"request_id":"r1","version":1,"key":"choice","decision":"accept"});
        for (k, v) in [
            ("version", json!(2)),
            ("request_id", json!("r2")),
            ("decision", json!("apply")),
            ("extra", json!(false)),
        ] {
            let mut wrong = p.clone();
            wrong[k] = v;
            assert!(request(&h, "decide_replan", wrong).is_err());
        }
        let cli =
            |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(&home, args)).unwrap() };
        let before = cli(&["agents", "1"]);
        let receipt = cli(&["decide-replan", "1", "r1", "1", "accept", "choice"]);
        assert_eq!(receipt["graph_version"], 2);
        assert_eq!(
            request(&h, "decide_replan", p.clone()).unwrap()["replayed"],
            true
        );
        let mut conflict = p;
        conflict["decision"] = json!("reject");
        assert!(request(&h, "decide_replan", conflict).is_err());
        p12_wait(&h, 1, "awaiting_human");
        let graph = cli(&["graph", "1"]);
        assert_eq!(graph["graph_version"], 2);
        assert_eq!(graph["tasks"][0]["task_attempt"], 1);
        assert_eq!(graph["revision"], usize::from(goal == "p13-auto"));
        let changes = request(&h, "changes", json!({"id":1})).unwrap();
        assert_eq!(changes["files"].as_array().unwrap().len(), 4);
        let output = cli(&["run", "1"])["output"].as_str().unwrap().to_owned();
        assert!(output.contains(if goal == "p13-merge" {
            "[both]"
        } else {
            "[b2]"
        }));
        let cards = cli(&["agents", "1"]);
        let card = |id: &str| {
            cards["cards"]
                .as_array()
                .unwrap()
                .iter()
                .find(|c| c["task_id"] == id)
                .unwrap()
        };
        assert_eq!(card("a")["card_id"], "worker:a");
        if goal == "p13-merge" {
            assert_eq!(card("both")["replaces"], json!(["b1", "b2"]));
        } else {
            assert_eq!(card("b")["status"], "replaced");
            assert_eq!(card("b")["replaced_by"], json!(["b1", "b2"]));
            assert_eq!(card("b1")["card_id"], "worker:b1:v2");
            assert_eq!(card("c")["depends_on"], json!(["b2"]));
            if goal == "p13-auto" {
                assert_eq!(card("b2")["executor"], "Backend");
            }
        }
        assert_eq!(
            request(
                &h,
                "agents",
                json!({"id":1,"through":before["through_seq"]})
            )
            .unwrap(),
            before
        );
        let mut after = 0;
        loop {
            let events = request(&h, "events", json!({"id":1,"after":after})).unwrap();
            let Some(last) = events.as_array().unwrap().last() else {
                break;
            };
            after = last["seq"].as_i64().unwrap();
            assert!(!events.to_string().contains("private direction"));
            assert!(!events.to_string().contains("Separate modules"));
        }
        let timeline = cli(&["timeline", "1"]).to_string();
        assert!(!timeline.contains("private direction") && !timeline.contains("Separate modules"));
        assert!(
            !cli(&["handoff", "1"])
                .to_string()
                .contains("private direction")
        );
        assert_eq!(
            std::fs::read_to_string(home.join("project/d.js")).unwrap(),
            "// original"
        );
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p13_replan_reject_expire_and_require_new_run() {
    for text in ["split", "new-file", "invalid-plan"] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let h = home.join("state");
        let _daemon = p13_setup(&home);
        let preview = p13_job(&home, "p13-deny", text);
        let mut choice =
            json!({"id":1,"request_id":"r1","version":1,"key":"choice","decision":"reject"});
        if text == "invalid-plan" {
            assert_eq!(preview["state"], "expired");
            assert!(request(&h, "decide_replan", choice).is_err());
        } else {
            assert_eq!(preview["state"], "pending");
            if text == "new-file" {
                assert_eq!(preview["requires_new_run"], true);
                choice["decision"] = json!("accept");
                assert!(request(&h, "decide_replan", choice.clone()).is_err());
                choice["decision"] = json!("reject");
            }
            request(&h, "pause", json!({"id":1})).unwrap();
            assert!(request(&h, "decide_replan", choice.clone()).is_err());
            request(&h, "resume", json!({"id":1})).unwrap();
            assert_eq!(
                request(&h, "decide_replan", choice.clone()).unwrap()["graph_version"],
                1
            );
            assert_eq!(
                request(&h, "decide_replan", choice).unwrap()["replayed"],
                true
            );
            assert_eq!(
                request(&h, "replan", json!({"id":1,"request_id":"r1"})).unwrap()["state"],
                "rejected"
            );
            p12_wait(&h, 1, "awaiting_human");
        }
        let graph = request(&h, "graph", json!({"id":1})).unwrap();
        assert_eq!(graph["graph_version"], 1);
        assert_eq!(graph["tasks"][1]["id"], "b");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p13_replan_requires_explicit_interactive_coordination() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let _daemon = p13_setup(&home);
    let team: Value =
        serde_json::from_slice(&std::fs::read(home.join("team.json")).unwrap()).unwrap();
    let h = home.join("state");
    let mut job = json!({"key":"disabled","goal":"p13-deny","project":home.join("project"),"team":team,
        "rehearsal":false,"structural_replans":true,"interactive":true,"coordinated":true,"test":"test.js"});
    for flag in ["interactive", "coordinated"] {
        job[flag] = json!(false);
        assert!(request(&h, "start", job.clone()).is_err());
        job[flag] = json!(true);
    }
    job.as_object_mut().unwrap().remove("structural_replans");
    request(&h, "start", job).unwrap();
    wait_gate(&h, 1, "plan");
    request(&h, "approve_plan", json!({"id":1,"version":1})).unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let view = request(&h, "snapshot", json!({"id":1})).unwrap();
        if view["turns"].as_array().is_some_and(|v| !v.is_empty()) {
            assert!(view.get("can_propose_replan").is_none());
            break;
        }
        assert!(Instant::now() < deadline, "{view}");
        thread::sleep(Duration::from_millis(25));
    }
    assert!(
        request(
            &h,
            "propose_replan",
            json!({"id":1,"key":"disabled","text":"split"})
        )
        .is_err()
    );
    request(&h, "cancel", json!({"id":1})).unwrap();
}

#[cfg(target_os = "macos")]
#[test]
fn p13_replan_second_approval_rejects_older_evidence() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let daemon = p13_setup(&home);
    let first = p13_job(&home, "p13-restart", "split");
    let decision = |version, key| json!({"id":1,"request_id":format!("r{version}"),"version":version,"key":key,"decision":"accept"});
    request(&h, "decide_replan", decision(1, "approve1")).unwrap();
    let until = Instant::now() + Duration::from_secs(5);
    while request(&h, "snapshot", json!({"id":1})).unwrap()["can_propose_replan"] != true {
        assert!(Instant::now() < until);
        thread::sleep(Duration::from_millis(20));
    }
    request(
        &h,
        "propose_replan",
        json!({"id":1,"key":"second","text":"replace-last"}),
    )
    .unwrap();
    let gate = wait_gate(&h, 1, "replan");
    assert_eq!(gate["version"], 2);
    let next = request(&h, "replan", json!({"id":1,"request_id":"r2"})).unwrap();
    assert_eq!(next["retained"], json!(["a", "b1"]));
    assert_ne!(next["base_digest"], first["base_digest"]);
    assert!(request(&h, "decide_replan", decision(1, "stale")).is_err());
    assert_eq!(
        request(&h, "decide_replan", decision(2, "approve2")).unwrap()["graph_version"],
        3
    );
    p12_wait(&h, 1, "awaiting_human");
    assert_eq!(
        request(&h, "graph", json!({"id":1})).unwrap()["tasks"][3]["id"],
        "c2"
    );
    let cards = request(&h, "agents", json!({"id":1})).unwrap();
    assert!(
        cards["cards"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["card_id"] == "worker:c2:v3" && c["replaces"] == json!(["c"]))
    );
    request(&h, "changes", json!({"id":1})).unwrap();
    drop(daemon);
    // Replace the second authorization with the earlier preview's digest in the disposable journal.
    let db = rusqlite::Connection::open(h.join("core.sqlite3")).unwrap();
    assert_eq!(
        db.execute(
            "UPDATE events SET message=json_set(message,'$.proposal_digest',?1)
        WHERE run_id=1 AND kind='replan_applied' AND json_extract(message,'$.version')=2",
            [first["proposal_digest"].as_str().unwrap()]
        )
        .unwrap(),
        1
    );
    drop(db);
    let _restart = start_recovery_daemon(&home);
    for method in ["graph", "agents", "changes"] {
        assert!(request(&h, method, json!({"id":1})).is_err(), "{method}");
    }
}

#[test]
fn p14_memory_isolation() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let a = root.join("a/demo");
    let b = root.join("b/demo");
    for dir in [&a, &b] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let h = root.join("svc");
    let daemon = spawn(&h);
    let mut job = start(&h, "origin");
    job["project"] = json!(a);
    request(&h, "start", job).unwrap();
    let save = json!({"project":a,"key":"first","body":"Ghi chú riêng 🧭","origin_run":1});
    for body in [
        " ".into(),
        "x".repeat(2049),
        "🌱".repeat(513),
        "password=test".into(),
    ] {
        let mut bad = save.clone();
        bad["body"] = json!(body);
        assert!(request(&h, "save_note", bad).is_err());
    }
    let mut foreign = save.clone();
    foreign["project"] = json!(b);
    assert!(request(&h, "save_note", foreign).is_err());
    let first = request(&h, "save_note", save.clone()).unwrap();
    assert_eq!(first["version"], 1);
    assert_eq!(
        request(&h, "save_note", save.clone()).unwrap()["replayed"],
        true
    );
    assert!(
        request(
            &h,
            "save_note",
            json!({"project":a,"key":"first","body":"other"})
        )
        .is_err()
    );
    assert_eq!(
        request(&h, "memory", json!({"project":b})).unwrap()["items"],
        json!([])
    );
    for method in ["save_note", "forget_note"] {
        let mut p = json!({"project":b,"key":"change","id":first["id"],"version":1});
        if method == "save_note" {
            p["body"] = json!("other");
        }
        assert!(request(&h, method, p).is_err());
    }
    let update = |key: &str| {
        request(
            &h,
            "save_note",
            json!({"project":a,"id":first["id"],"version":1,"key":key,"body":key}),
        )
    };
    thread::scope(|s| {
        let left = s.spawn(|| update("left"));
        assert_ne!(update("right").is_ok(), left.join().unwrap().is_ok());
    });
    let second = request(
        &h,
        "save_note",
        json!({"project":a,"key":"second","body":"another"}),
    )
    .unwrap();
    let page = request(&h, "memory", json!({"project":a,"limit":1})).unwrap();
    assert_eq!(page["next_before"], second["id"]);
    assert_eq!(
        request(
            &h,
            "memory",
            json!({"project":a,"before":page["next_before"]})
        )
        .unwrap()["items"][0]["version"],
        2
    );
    for limit in [0, 33] {
        assert!(request(&h, "memory", json!({"project":a,"limit":limit})).is_err());
    }
    let mut forget = json!({"project":a,"key":"delete","id":first["id"],"version":1});
    assert!(request(&h, "forget_note", forget.clone()).is_err());
    forget["version"] = json!(2);
    assert_eq!(
        request(&h, "forget_note", forget.clone()).unwrap()["digest"],
        Value::Null
    );
    drop(daemon);
    let _restart = spawn(&h);
    assert_eq!(
        request(&h, "forget_note", forget).unwrap()["replayed"],
        true
    );
    assert_eq!(request(&h, "save_note", save).unwrap()["replayed"], true);
    assert_eq!(
        request(&h, "memory", json!({"project":a})).unwrap()["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    std::fs::rename(&a, root.join("moved")).unwrap();
    std::fs::create_dir(&a).unwrap();
    assert!(request(&h, "memory", json!({"project":a})).is_err());
}

#[cfg(target_os = "macos")]
fn p14_job(home: &Path) -> Daemon {
    let team = install_recovery_fixture(home);
    let daemon = start_recovery_daemon(home);
    let h = home.join("state");
    let cli = |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(home, args)).unwrap() };
    for name in [
        "v1.memory",
        "v1.save_note",
        "v1.forget_note",
        "v1.context_budget",
    ] {
        assert!(
            cli(&["health"])["methods"]
                .as_array()
                .unwrap()
                .contains(&json!(name))
        );
    }
    cli(&["save", "Notes", "team.json"]);
    std::fs::write(
        home.join("note.json"),
        r#"{"body":"ReviewSecret-14 🌱 \"giỏ hàng\""}"#,
    )
    .unwrap();
    let note = cli(&["save-note", "project", "save", "note.json"]);
    let selection = json!({"id":note["id"],"version":note["version"],"digest":note["digest"]});
    let project = home.join("project");
    request(
        &h,
        "save_note",
        json!({"project":project,"key":"other","body":"unselected-14"}),
    )
    .unwrap();
    let mut job = json!({"project":project,"key":"memory","team":team,"goal":"p14-memory","rehearsal":false,"coordinated":true,"interactive":true,"test":"test.js"});
    for refs in [
        json!([selection, selection]),
        json!([{"id":1,"version":2,"digest":note["digest"]}]),
        json!([{"id":1,"version":1,"digest":"incorrect"}]),
        json!(vec![selection.clone(); 9]),
    ] {
        job["lead_notes"] = refs;
        assert!(request(&h, "start", job.clone()).is_err());
    }
    let other = home.join("other");
    std::fs::create_dir(&other).unwrap();
    job["project"] = json!(other);
    job["lead_notes"] = json!([selection]);
    assert!(request(&h, "start", job).is_err());
    std::fs::write(home.join("selection.json"), json!([selection]).to_string()).unwrap();
    let command = [
        "interactive",
        "--lead-notes",
        "selection.json",
        "coordinate",
        "project",
        "memory",
        "p14-memory",
        "Notes",
        "test.js",
    ];
    assert_eq!(cli(&command)["id"], 1);
    assert_eq!(cli(&command)["replayed"], true);
    wait_gate(&h, 1, "plan");
    let budget = cli(&["context-budget", "1"]);
    assert_eq!(budget["status"], "ready");
    assert_eq!(budget["included_note_ids"], json!([1]));
    assert_eq!(budget["lead_notes"], json!([selection]));
    daemon
}

#[cfg(target_os = "macos")]
#[test]
fn p14_memory_lead_only_and_reviewed_draft() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let _daemon = p14_job(&home);
    let cli =
        |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(&home, args)).unwrap() };
    cli(&["chat", "1", "first", "Tiếp tục 🧭"]);
    let history = wait_conversation(&h, 1, 1);
    let budget = cli(&["context-budget", "1"]);
    assert_eq!(
        history["items"][0]["answer"],
        format!("remembered-14 {}", budget["serialized_bytes"])
    );
    assert_eq!(
        budget["sections"]
            .as_object()
            .unwrap()
            .values()
            .map(|v| v.as_u64().unwrap())
            .sum::<u64>(),
        budget["serialized_bytes"]
    );
    cli(&["draft-summary", "1", "draft"]);
    let history = wait_conversation(&h, 1, 2);
    assert_eq!(history["items"][1]["answer"], "Reviewed draft");
    let budget = cli(&["context-budget", "1"]);
    assert_eq!(budget["included_message_ids"], json!([1]));
    assert_eq!(budget["message_id"], 2);
    assert_eq!(
        cli(&["memory", "project"])["items"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    cli(&["approve-plan", "1", "1"]);
    p12_wait(&h, 1, "awaiting_human");
    assert_eq!(cli(&["graph", "1"])["revision"], 1);
    for method in [
        "run",
        "graph",
        "agents",
        "handoff",
        "timeline",
        "changes",
        "context_budget",
    ] {
        let value = request(&h, method, json!({"id":1})).unwrap();
        assert!(!value.to_string().contains("ReviewSecret-14"), "{method}");
    }
    let db = rusqlite::Connection::open(h.join("core.sqlite3")).unwrap();
    for sql in [
        "SELECT count(*) FROM events WHERE message LIKE '%ReviewSecret-14%'",
        "SELECT count(*) FROM runs WHERE job LIKE '%ReviewSecret-14%'",
        "SELECT count(*) FROM note_receipts WHERE request_digest LIKE '%ReviewSecret-14%'",
    ] {
        assert_eq!(db.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap(), 0);
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p14_memory_revocation_blocks_chat_and_recovery() {
    for delete in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let h = home.join("state");
        let daemon = p14_job(&home);
        let cli =
            |args: &[&str]| -> Value { serde_json::from_str(&recovery_cli(&home, args)).unwrap() };
        if delete {
            cli(&["forget-note", "project", "1", "1", "forget"]);
        } else {
            request(&h,"save_note",json!({"project":home.join("project"),"id":1,"version":1,"body":"revised","key":"edit"})).unwrap();
        }
        cli(&["chat", "1", "question", "revoked"]);
        assert_eq!(wait_conversation(&h, 1, 1)["items"][0]["state"], "failed");
        assert_eq!(cli(&["context-budget", "1"])["status"], "selection_changed");
        drop(daemon);
        let _restart = start_recovery_daemon(&home);
        assert_eq!(cli(&["recovery-status", "1"])["state"], "inputs_changed");
        assert!(request(&h, "recover", json!({"id":1,"key":"child"})).is_err());
    }
}

#[cfg(target_os = "macos")]
#[test]
fn p14_memory_restart_unchanged_selection() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    drop(p14_job(&home));
    let _restart = start_recovery_daemon(&home);
    assert_eq!(
        request(&h, "recovery_status", json!({"id":1})).unwrap()["state"],
        "available"
    );
    request(&h, "recover", json!({"id":1,"key":"child"})).unwrap();
    wait_gate(&h, 2, "plan");
    request(&h, "approve_plan", json!({"id":2,"version":1})).unwrap();
    p12_wait(&h, 2, "awaiting_human");
    assert_eq!(
        request(&h, "context_budget", json!({"id":2})).unwrap()["included_note_ids"],
        json!([1])
    );
}

#[cfg(target_os = "macos")]
#[test]
fn p14_memory_blocks_note_echo_into_tool_arguments() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let h = home.join("state");
    let _daemon = p12_fixture(&home, "plugin_json");
    let note = request(
        &h,
        "save_note",
        json!({"project":home.join("project"),"key":"private","body":"private-tool-value"}),
    )
    .unwrap();
    let team: Value =
        serde_json::from_slice(&std::fs::read(home.join("team.json")).unwrap()).unwrap();
    let job = json!({"project":home.join("project"),"team":team,"key":"test","goal":"p14-tool",
        "interactive":true,"coordinated":true,"local_tools":true,"rehearsal":false,"test":"test.js",
        "lead_notes":[{"id":note["id"],"version":1,"digest":note["digest"]}]});
    request(&h, "start", job).unwrap();
    p12_wait(&h, 1, "failed");
    assert!(
        request(&h, "run", json!({"id":1})).unwrap()["error"]
            .as_str()
            .unwrap()
            .contains("copied a private note")
    );
    assert!(
        request(&h, "tools", json!({"id":1})).unwrap()["requests"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(
        !request(&h, "handoff", json!({"id":1}))
            .unwrap()
            .to_string()
            .contains("private-tool-value")
    );
}
