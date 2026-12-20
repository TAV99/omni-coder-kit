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
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let project = home.join("project");
    fs::create_dir(&project).unwrap();
    crate::store::Store::open(&home).unwrap();
    let binary = home.join("tool");
    fs::copy("/usr/bin/true", &binary).unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let value = json!({"mcpServers":{"local":{"command":binary}}}).to_string();
    let add = json!({"action":"add","project":project,"value":value});
    configure(&home, serde_json::from_value(add).unwrap()).unwrap();
    let mut s = load(&home, &project).unwrap().0.remove(0);
    s.tools = vec![
        Tool {
            name: "lookup".into(),
            read_only: true,
            ..Tool::default()
        },
        Tool {
            name: "write".into(),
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
