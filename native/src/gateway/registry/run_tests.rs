//! C3 run sessions: shared call slots, live revocation and role scope. Only paths that never open
//! the native confirmation are exercised, so the suite stays headless.
use super::*;
use crate::gateway::Run;
use std::{fs, os::unix::fs::PermissionsExt, sync::atomic::AtomicBool};

struct Fixture {
    _dir: tempfile::TempDir,
    home: PathBuf,
    project: PathBuf,
    run: i64,
}

fn set(f: &Fixture, action: &str, role: &str, operation: &str, enabled: bool) {
    let s = load(&f.home, &f.project).unwrap().0.remove(0);
    let req = json!({"project":f.project,"action":action,"id":s.id,"pin":s.pin,
        "enabled":enabled,"operation":operation,"role":role});
    configure(&f.home, serde_json::from_value(req).unwrap()).unwrap();
}

/// One enabled local Mach-O server whose read-only `lookup` is granted to workers, plus `write`.
fn fixture() -> Fixture {
    fixture_with_binary(None)
}

fn fixture_with_binary(compiled: Option<&Path>) -> Fixture {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let project = home.join("project");
    fs::create_dir(&project).unwrap();
    crate::store::Store::open(&home).unwrap();
    let binary = home.join("tool");
    fs::copy(compiled.unwrap_or(Path::new("/usr/bin/true")), &binary).unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let value = json!({"mcpServers":{"local":{"command":binary}}}).to_string();
    let add = json!({"action":"add","project":project,"value":value});
    configure(&home, serde_json::from_value(add).unwrap()).unwrap();
    let mut s = load(&home, &project).unwrap().0.remove(0);
    s.tools = vec![
        Tool {
            name: "lookup".into(),
            read_only: true,
            input_schema: json!({"type":"object"}),
            ..Tool::default()
        },
        Tool {
            name: "write".into(),
            input_schema: json!({"type":"object"}),
            ..Tool::default()
        },
    ];
    rotate(&mut s).unwrap();
    let registry = Registry {
        servers: vec![s],
        limit: 3,
    };
    save(&home, &project, &registry).unwrap();
    let run = crate::integration::connect(&home, true)
        .unwrap()
        .query_row(
            "INSERT INTO runs(key,project,job,status,phase) VALUES('k',?1,'{}','running','cook') RETURNING id",
            [project.to_str().unwrap()],
            |row| row.get(0),
        )
        .unwrap();
    let f = Fixture {
        _dir: dir,
        home,
        project,
        run,
    };
    set(&f, "role", "worker", "", true);
    set(&f, "enable", "worker", "", true);
    set(&f, "grant", "worker", "lookup", true);
    f
}

fn frame(f: &Fixture, operation: &str) -> Value {
    let id = load(&f.home, &f.project).unwrap().0[0].id.clone();
    json!({"mcp_request":{"server":id,"operation":operation,"arguments":{}}})
}

fn calls(f: &Fixture) -> Vec<(String, String)> {
    let db = crate::integration::connect(&f.home, false).unwrap();
    let mut stmt = db
        .prepare("SELECT mode,state FROM mcp_calls WHERE run_id=?1 ORDER BY ordinal")
        .unwrap();
    stmt.query_map([f.run], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn freeze(f: &Fixture) -> Run {
    Run::freeze(&f.home, &f.project, f.run)
        .unwrap()
        .expect("an enabled server")
}

fn failed() -> Value {
    json!({"state":"failed"})
}

#[test]
fn every_attempt_spends_one_of_the_shared_slots() {
    let f = fixture();
    let run = freeze(&f);
    let stop = AtomicBool::new(false);
    // The fixture binary is not an MCP server, so each granted call fails without diagnostics.
    for _ in 0..3 {
        let out = run.request("worker", &frame(&f, "lookup"), &stop).unwrap();
        assert_eq!(out, failed());
    }
    let err = run
        .request("worker", &frame(&f, "lookup"), &stop)
        .unwrap_err();
    assert!(err.to_string().contains("MCP run limit reached"));
    assert_eq!(calls(&f), vec![("grant".into(), "failed".into()); 3]);
}

#[test]
fn role_scope_and_malformed_requests_spend_nothing() {
    let f = fixture();
    let run = freeze(&f);
    let stop = AtomicBool::new(false);
    assert!(
        run.request("reviewer", &frame(&f, "lookup"), &stop)
            .is_err()
    );
    assert!(run.request("worker", &frame(&f, "missing"), &stop).is_err());
    let mut bad = frame(&f, "lookup");
    bad["mcp_request"]["arguments"] = json!([]);
    assert!(run.request("worker", &bad, &stop).is_err());
    let mut extra = frame(&f, "lookup");
    extra["other"] = json!(1);
    assert!(run.request("worker", &extra, &stop).is_err());
    assert!(calls(&f).is_empty());
}

#[test]
fn a_lower_limit_applies_inside_a_running_run() {
    let f = fixture();
    let run = freeze(&f);
    let stop = AtomicBool::new(false);
    let lower = json!({"project":f.project,"action":"limit","limit":1});
    configure(&f.home, serde_json::from_value(lower).unwrap()).unwrap();
    let out = run.request("worker", &frame(&f, "lookup"), &stop).unwrap();
    assert_eq!(out, failed());
    let err = run
        .request("worker", &frame(&f, "lookup"), &stop)
        .unwrap_err();
    assert!(err.to_string().contains("MCP run limit reached"));
    assert_eq!(calls(&f).len(), 1);
}

#[test]
fn revoking_a_role_applies_inside_a_running_run() {
    let f = fixture();
    let run = freeze(&f);
    set(&f, "role", "worker", "", false);
    let err = run
        .request("worker", &frame(&f, "lookup"), &AtomicBool::new(false))
        .unwrap_err();
    assert!(err.to_string().contains("MCP permissions changed"));
    assert!(calls(&f).is_empty());
}

#[test]
fn a_settled_run_cannot_reserve_a_call() {
    let f = fixture();
    let run = freeze(&f);
    crate::integration::connect(&f.home, true)
        .unwrap()
        .execute("UPDATE runs SET status='cancelled' WHERE id=?1", [f.run])
        .unwrap();
    let err = run
        .request("worker", &frame(&f, "lookup"), &AtomicBool::new(false))
        .unwrap_err();
    assert!(err.to_string().contains("MCP run inactive"));
}

#[test]
fn only_allowed_roles_see_tools_and_the_shared_limit() {
    let f = fixture();
    let run = freeze(&f);
    let worker = run.instructions("worker");
    assert!(worker.contains("At most 3 calls"));
    assert!(worker.contains("lookup") && worker.contains("write"));
    assert!(worker.contains("untrusted data"));
    assert!(run.instructions("lead").is_empty());
    assert!(run.instructions("reviewer").is_empty());
}

#[test]
fn sec1_grant_dialog_attributes_the_read_only_claim() {
    let f = fixture();
    let s = load(&f.home, &f.project).unwrap().0.remove(0);
    let req = serde_json::from_value(json!({"project":f.project,"action":"grant",
        "id":s.id,"pin":s.pin,"role":"worker","operation":"lookup","enabled":true}))
    .unwrap();
    let text = review(&f.home, &req).unwrap();
    assert!(
        text.contains("máy chủ") && text.contains("không thể xác minh"),
        "The Vietnamese grant review must attribute read-only to the server: {text}"
    );
}

#[cfg(target_os = "macos")]
fn sec1_revoke_during_list(action: &str) {
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    use crate::gateway::sec1_fixture;
    use std::sync::{Arc, atomic::Ordering};
    let dir = crate::private_scratch().unwrap();
    let binary = sec1_fixture::compile(dir.path());
    let f = fixture_with_binary(Some(&binary));
    let gate = f.home.join("gate");
    fs::write(&gate, "0").unwrap();
    let mut s = load(&f.home, &f.project).unwrap().0.remove(0);
    s.args = vec![gate.to_str().unwrap().into()];
    let image = runtime(&s).unwrap();
    s.id = server_id(&f.project, &s, &image).unwrap();
    s.pin = fingerprint(&s, "sec1", &image).unwrap();
    save(
        &f.home,
        &f.project,
        &Registry {
            servers: vec![s],
            limit: 3,
        },
    )
    .unwrap();
    // Always release the barrier and join the request, including during assertion unwinding.
    struct RequestGuard {
        gate: PathBuf,
        cancel: Arc<AtomicBool>,
        worker: Option<std::thread::JoinHandle<Result<Value>>>,
    }
    impl Drop for RequestGuard {
        fn drop(&mut self) {
            self.cancel.store(true, Ordering::SeqCst);
            let _ = fs::write(&self.gate, "1");
            if let Some(worker) = self.worker.take() {
                let _ = worker.join();
            }
        }
    }
    let start_request = || {
        let run = freeze(&f);
        let req = frame(&f, "lookup");
        let cancel = Arc::new(AtomicBool::new(false));
        let stop = cancel.clone();
        let worker = std::thread::spawn(move || run.request("worker", &req, &stop));
        RequestGuard {
            gate: gate.clone(),
            cancel,
            worker: Some(worker),
        }
    };
    if action == "limit" {
        let mut first = start_request();
        sec1_fixture::await_list(&gate);
        fs::write(&gate, "1").unwrap();
        let out = first.worker.take().unwrap().join().unwrap().unwrap();
        assert_eq!(out["state"], "ok");
        drop(first);
        // Restore the hashed bytes before the second call's runtime verification.
        fs::write(&gate, "0").unwrap();
    }
    let mut guard = start_request();
    sec1_fixture::await_list(&gate);
    match action {
        "role" | "grant" | "remove" => {
            let s = load(&f.home, &f.project).unwrap().0.remove(0);
            crate::gateway::configure(
                &f.home,
                json!({"project":f.project,"action":action,
                "id":s.id,"pin":s.pin,"role":"worker","operation":"lookup","enabled":false}),
            )
            .unwrap();
        }
        "control" => (),
        "limit" => {
            let (servers, _) = load(&f.home, &f.project).unwrap();
            save(&f.home, &f.project, &Registry { servers, limit: 1 }).unwrap();
        }
        "cancel" => {
            crate::integration::connect(&f.home, true)
                .unwrap()
                .execute("UPDATE runs SET status='cancelled' WHERE id=?1", [f.run])
                .unwrap();
        }
        _ => unreachable!(),
    }
    fs::write(&gate, "1").unwrap();
    let out = guard.worker.take().unwrap().join().unwrap().unwrap();
    if action == "control" {
        assert_eq!(out["state"], "ok");
        assert_eq!(out["untrusted"], "{\"called\":true}");
        assert_eq!(calls(&f), vec![("grant".into(), "completed".into())]);
        return;
    }
    assert_eq!(
        out,
        failed(),
        "revocation during tools/list must prevent tools/call"
    );
    let mut expected = vec![];
    if action == "limit" {
        expected.push(("grant".into(), "completed".into()));
    }
    expected.push(("grant".into(), "failed".into()));
    assert_eq!(calls(&f), expected);
}

#[cfg(target_os = "macos")]
#[test]
fn sec1_role_revoked_during_list() {
    sec1_revoke_during_list("role");
}
#[cfg(target_os = "macos")]
#[test]
fn sec1_grant_revoked_during_list() {
    sec1_revoke_during_list("grant");
}
#[cfg(target_os = "macos")]
#[test]
fn sec1_server_removed_during_list() {
    sec1_revoke_during_list("remove");
}
#[cfg(target_os = "macos")]
#[test]
fn sec1_run_cancelled_during_list() {
    sec1_revoke_during_list("cancel");
}

#[test]
fn sec1_legitimate_settings_display_measurement() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let mut project = home.join("project");
    while project.as_os_str().len() < 512 {
        let left = 512 - project.as_os_str().len();
        if left == 1 {
            break;
        }
        project.push("p".repeat((left - 1).min(100)));
    }
    fs::create_dir_all(&project).unwrap();
    assert_eq!(project.as_os_str().len(), 512);
    let prefix = "https://example.invalid/";
    let mut url = prefix.to_owned();
    while url.len() < 512 {
        let left = 512 - url.len();
        url.push_str(&"a".repeat(left.min(40)));
        if url.len() < 512 {
            url.push('/');
        }
    }
    let name = "n".repeat(100);
    let raw = json!({"mcpServers":{name:{"url":url}}}).to_string();
    configure(
        &home,
        serde_json::from_value(json!({"project":project,"action":"add","value":raw})).unwrap(),
    )
    .unwrap();
    let mut s = load(&home, &project).unwrap().0.remove(0);
    let operation = "o".repeat(100);
    s.enabled = true;
    s.roles = vec!["worker".into()];
    s.tools = vec![Tool {
        name: operation.clone(),
        read_only: true,
        input_schema: json!({"type":"object"}),
        ..Default::default()
    }];
    rotate(&mut s).unwrap();
    save(
        &home,
        &project,
        &Registry {
            servers: vec![s.clone()],
            limit: 3,
        },
    )
    .unwrap();
    let req = serde_json::from_value(
        json!({"project":project,"action":"grant","id":s.id,"pin":s.pin,
        "role":"worker","operation":operation,"enabled":true}),
    )
    .unwrap();
    let review = review(&home, &req).unwrap();
    let measure = |s: &str| {
        s.lines()
            .map(|l| l.chars().count().max(1).div_ceil(40))
            .sum::<usize>()
    };
    let limit = format!("Giới hạn số lần gọi MCP mỗi run · 3\n{}", project.display());
    eprintln!(
        "SEC1 legitimate grant: {} bytes, {} display lines; limit dialog: {} bytes, {} display lines",
        review.len(),
        measure(&review),
        limit.len(),
        measure(&limit)
    );
    assert!(
        !crate::gateway::review_fits(&review),
        "a legitimate oversized settings review must be refused intact"
    );
}

#[test]
fn sec1_maximum_legitimate_local_settings_measurement() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let padded = |base: &Path, name: &str| {
        let mut path = base.join(name);
        while path.as_os_str().len() < 512 {
            let left = 512 - path.as_os_str().len();
            if left == 1 {
                let last = format!("{}p", path.file_name().unwrap().to_str().unwrap());
                path.set_file_name(last);
            } else {
                path.push("p".repeat((left - 1).min(100)));
            }
        }
        path
    };
    let project = padded(&home, "project");
    let binary = padded(&home, "runtime");
    fs::create_dir_all(&project).unwrap();
    fs::create_dir_all(binary.parent().unwrap()).unwrap();
    fs::copy("/usr/bin/true", &binary).unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let mut longest = String::new();
    for width in 2..=100 {
        let mut args = vec![format!("--{}", "a".repeat(98)); 4];
        args.push(format!("--{}", "b".repeat(width - 2)));
        let raw =
            json!({"mcpServers":{"n".repeat(100):{"command":binary,"args":args}}}).to_string();
        let s = discovery::manual(&project, &raw).unwrap();
        save(
            &home,
            &project,
            &Registry {
                servers: vec![s.clone()],
                limit: 3,
            },
        )
        .unwrap();
        let req = serde_json::from_value(json!({"project":project,"action":"enable",
            "id":s.id,"pin":s.pin,"enabled":true}))
        .unwrap();
        if let Ok(text) = review(&home, &req)
            && text.len() > longest.len()
        {
            longest = text;
        }
    }
    // review has a hard 1600-byte ceiling; this legitimate setting attains it.
    assert_eq!(longest.len(), 1600);
    let lines: usize = longest
        .lines()
        .map(|l| l.chars().count().max(1).div_ceil(40))
        .sum();
    eprintln!(
        "SEC1 maximum legitimate local review: {} bytes, {lines} display lines",
        longest.len()
    );
    assert!(!crate::gateway::review_fits(&longest));
}

#[cfg(target_os = "macos")]
#[test]
fn sec1_compiled_server_control() {
    sec1_revoke_during_list("control");
}

#[cfg(target_os = "macos")]
#[test]
fn sec1_limit_lowered_during_list() {
    sec1_revoke_during_list("limit");
}

#[test]
fn sec1_oversized_call_declines_without_dialog_and_spends_slot() {
    let f = fixture();
    let mut s = load(&f.home, &f.project).unwrap().0.remove(0);
    s.name = "n".repeat(100);
    s.command = None;
    s.url = Some(format!(
        "https://example.invalid/{}",
        vec!["a".repeat(40); 10].join("/")
    ));
    let image = runtime(&s).unwrap();
    s.id = server_id(&f.project, &s, &image).unwrap();
    s.pin = fingerprint(&s, "long-review", &image).unwrap();
    save(
        &f.home,
        &f.project,
        &Registry {
            servers: vec![s.clone()],
            limit: 3,
        },
    )
    .unwrap();
    let run = freeze(&f);
    let mut req = frame(&f, "write");
    req["mcp_request"]["arguments"] = json!({"value":"x".repeat(480)});
    let arguments = req["mcp_request"]["arguments"].to_string();
    assert!(arguments.chars().count() <= 500);
    let tool = s.tools.iter().find(|t| t.name == "write").unwrap();
    assert!(
        crate::gateway::session::call_review(&f.project, f.run, "worker", &s, tool, &arguments)
            .is_err()
    );
    for _ in 0..3 {
        assert_eq!(
            run.request("worker", &req, &AtomicBool::new(false))
                .unwrap(),
            json!({"state":"declined"})
        );
    }
    assert_eq!(calls(&f), vec![("confirm".into(), "declined".into()); 3]);
    assert!(
        run.request("worker", &req, &AtomicBool::new(false))
            .unwrap_err()
            .to_string()
            .contains("MCP run limit reached")
    );
    assert!(
        run.instructions("worker")
            .contains("at most 500 characters")
    );
}

#[test]
fn sec1_ordinary_settings_display_measurement() {
    let dir = tempfile::Builder::new()
        .prefix("omni-settings-")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in("/private/tmp")
        .unwrap();
    let home = dir.path().canonicalize().unwrap();
    let project = home.join("p".repeat(80 - home.as_os_str().len() - 1));
    let binary = home.join("c".repeat(60 - home.as_os_str().len() - 1));
    fs::create_dir(&project).unwrap();
    fs::copy("/usr/bin/true", &binary).unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let raw =
        json!({"mcpServers":{"docs":{"command":binary,"args":["serve","--stdio","--read-only"]}}})
            .to_string();
    configure(
        &home,
        serde_json::from_value(json!({"project":project,"action":"add","value":raw})).unwrap(),
    )
    .unwrap();
    let mut s = load(&home, &project).unwrap().0.remove(0);
    s.enabled = true;
    s.roles = vec!["worker".into()];
    s.tools = vec![Tool {
        name: "lookup".into(),
        read_only: true,
        input_schema: json!({"type":"object"}),
        ..Default::default()
    }];
    rotate(&mut s).unwrap();
    save(
        &home,
        &project,
        &Registry {
            servers: vec![s.clone()],
            limit: 3,
        },
    )
    .unwrap();
    let req = serde_json::from_value(
        json!({"project":project,"action":"grant","id":s.id,"pin":s.pin,
        "role":"worker","operation":"lookup","enabled":true}),
    )
    .unwrap();
    let after = review(&home, &req).unwrap();
    let before = after.split("\nChỉ đọc do máy chủ").next().unwrap();
    eprintln!(
        "ordinary settings, 80-char project, 60-char command, 3 arguments: before={} lines, after={} lines",
        crate::gateway::display_lines(before),
        crate::gateway::display_lines(&after)
    );
    assert!(crate::gateway::review_fits(&after));
}

#[test]
fn sec1_final_check_does_not_require_a_grant_for_dialog_mode() {
    let f = fixture();
    let s = load(&f.home, &f.project).unwrap().0.remove(0);
    assert!(!s.grants.iter().any(|g| g.operation == "write"));
    let run = freeze(&f);
    // Check authority only; this test neither approves nor invokes the write tool.
    run.check_call("worker", &s, 1, &AtomicBool::new(false))
        .unwrap();
    assert!(
        run.check_call("worker", &s, 1, &AtomicBool::new(true))
            .is_err()
    );
    assert!(
        run.check_call("reviewer", &s, 1, &AtomicBool::new(false))
            .is_err()
    );
    assert!(calls(&f).is_empty());
}
