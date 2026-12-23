//! B1a RED contract. Only private homes and compiled CLI doubles are used.
use super::*;
use omni_native::{Agent, client::request};
use std::{
    os::unix::{fs::PermissionsExt, process::CommandExt},
    path::PathBuf,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

// Every spawned process is owned before an assertion can unwind. Core's owner
// pipe cleans provider groups when this daemon is killed, including on panic.
struct Owned(Child, bool);
impl Drop for Owned {
    fn drop(&mut self) {
        if self.1 && self.0.try_wait().ok().flatten().is_none() {
            // The unreaped compiler owns this group ID; stop its helpers too.
            unsafe {
                libc::kill(-(self.0.id() as i32), libc::SIGKILL);
            }
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
struct Autonomy {
    daemon: Option<Owned>,
    home: tempfile::TempDir,
    team: Vec<Agent>,
    deadline: Instant,
    legacy: bool,
}
impl Autonomy {
    fn new() -> Self {
        // Core requires canonical paths, and macOS spells TMPDIR through /var.
        let home = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        for dir in [
            "project",
            "state",
            "tmp",
            ".codex",
            ".claude",
            ".gemini",
            ".local/bin",
        ] {
            let path = home.path().join(dir);
            fs::create_dir_all(&path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let team = common::node_project(home.path());
        let mut f = Self {
            legacy: true,
            daemon: None,
            home,
            team,
            deadline: Instant::now() + Duration::from_secs(90),
        };
        let mut cc = Command::new("/usr/bin/cc");
        cc.args(["tests/fixtures/autonomy.c", "-o"])
            .arg(f.path(".local/bin/codex"));
        let mut child = Owned(
            cc.process_group(0).stdout(Stdio::null()).spawn().unwrap(),
            true,
        );
        loop {
            if let Some(status) = child.0.try_wait().unwrap() {
                assert!(status.success());
                break;
            }
            f.tick();
        }
        for name in ["claude", "agy"] {
            fs::copy(
                f.path(".local/bin/codex"),
                f.path(&format!(".local/bin/{name}")),
            )
            .unwrap();
        }
        let node = std::env::split_paths(&std::env::var_os("PATH").unwrap())
            .filter(|p| p.is_absolute())
            .map(|p| p.join("node"))
            .find(|p| p.is_file())
            .expect("Node required");
        symlink(node, f.path(".local/bin/node")).unwrap();
        f.launch();
        f
    }
    fn path(&self, p: &str) -> PathBuf {
        self.home.path().join(p)
    }
    fn tick(&self) {
        assert!(Instant::now() < self.deadline, "autonomy test deadline");
        thread::sleep(Duration::from_millis(20));
    }
    fn launch(&mut self) {
        let child = common::recovery_command(self.home.path())
            .env("OMNI_LEGACY_WORKERS", if self.legacy { "1" } else { "0" })
            .env("PATH", self.path(".local/bin"))
            .env("TMPDIR", self.path("tmp"))
            .arg("serve")
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        self.daemon = Some(Owned(child, false));
        let ready = Instant::now() + Duration::from_secs(6);
        while request(&self.path("state"), "health", json!({})).is_err() {
            assert!(Instant::now() < ready, "private daemon did not start");
            assert!(
                self.daemon
                    .as_mut()
                    .unwrap()
                    .0
                    .try_wait()
                    .unwrap()
                    .is_none(),
                "private daemon exited"
            );
            self.tick();
        }
    }
    fn rpc(&self, method: &str, params: Value) -> Value {
        assert!(Instant::now() < self.deadline);
        request(&self.path("state"), method, params).unwrap_or_else(|e| panic!("{method}: {e}"))
    }
    fn job(&self, key: &str, goal: &str, profile: &str) -> Value {
        json!({"project":self.path("project"),"team":self.team,"key":key,"goal":goal,
            "test":"test.js","interactive":true,"coordinated":true,"rehearsal":false,"allow_paid":false,
            "execution_policy":{"autonomy":profile}})
    }
    fn start(&self, job: Value) -> i64 {
        self.rpc("start", job)["id"].as_i64().unwrap()
    }
    fn wait(&self, method: &str, id: i64, ready: impl Fn(&Value) -> bool) -> Value {
        let until = Instant::now() + Duration::from_secs(20);
        loop {
            let value = self.rpc(method, json!({"id":id}));
            if ready(&value) {
                return value;
            }
            assert!(
                Instant::now() < until,
                "timed out waiting for {method}: {value}"
            );
            self.tick();
        }
    }
    fn gate(&self, id: i64, kind: &str) -> Value {
        self.wait("snapshot", id, |s| s["gate"]["kind"] == kind)["gate"].take()
    }
    fn approve(&self, id: i64) {
        let gate = self.gate(id, "plan");
        self.rpc("approve_plan", json!({"id":id,"version":gate["version"]}));
    }
    fn job_saved(&self, id: i64) -> Value {
        let db = rusqlite::Connection::open(self.path("state/core.sqlite3")).unwrap();
        let raw: String = db
            .query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))
            .unwrap();
        serde_json::from_str(&raw).unwrap()
    }
    fn events(&self, id: i64, kind: &str) -> Vec<Value> {
        let db = rusqlite::Connection::open(self.path("state/core.sqlite3")).unwrap();
        let mut stmt = db
            .prepare("SELECT agent,message FROM events WHERE run_id=?1 AND kind=?2 ORDER BY seq")
            .unwrap();
        stmt.query_map(rusqlite::params![id, kind], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })
        .unwrap()
        .map(|row| {
            let (actor, raw) = row.unwrap();
            json!({"agent":actor,"value":serde_json::from_str::<Value>(&raw).unwrap()})
        })
        .collect()
    }
    fn corrected(&self, id: i64, n: usize) -> Vec<Value> {
        self.wait("snapshot", id, |_| {
            self.events(id, "correction_requested").len() >= n
        });
        self.events(id, "correction_requested")
    }
}

impl Drop for Autonomy {
    fn drop(&mut self) {
        drop(self.daemon.take());
        let until = Instant::now() + Duration::from_secs(6);
        let mut alive;
        loop {
            alive = [".codex", ".claude", ".gemini"].iter().any(|config| {
                fs::read_to_string(self.path(&format!("{config}/pids")))
                    .unwrap_or_default()
                    .lines()
                    .filter_map(|s| s.parse::<i32>().ok())
                    // Existence checks only; a stored PID is never used to kill.
                    .any(|pid| unsafe { libc::kill(pid, 0) } == 0)
            });
            if !alive || Instant::now() >= until {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        if !thread::panicking() {
            assert!(!alive, "provider owner did not clean up");
        }
    }
}

#[test]
fn autonomy_01_health_capability() {
    let f = Autonomy::new();
    assert_eq!(
        f.rpc("health", json!({}))["autonomy_capabilities"],
        json!({"version":1,"profiles":["strict","balanced","trusted_local"],"auto_correction_rounds":2,"assign_findings":true})
    );
}
#[test]
fn autonomy_01_profiles_are_frozen_in_job_gate_and_report() {
    let f = Autonomy::new();
    for profile in ["strict", "balanced", "trusted_local"] {
        let mut job = f.job(profile, "autonomy-once", profile);
        job["execution_policy"]["workspace"] = json!("isolated");
        job["execution_policy"]["worker_context"] = json!("task");
        let id = f.start(job);
        assert!(
            f.job_saved(id)["execution_policy"]
                .get("run_budget")
                .is_none()
        );
        for value in [
            f.job_saved(id),
            f.gate(id, "plan"),
            f.rpc("execution_report", json!({"id":id})),
        ] {
            assert_eq!(value["execution_policy"]["autonomy"], profile);
        }
        f.rpc("cancel", json!({"id":id}));
        f.wait("run", id, |r| r["status"] == "cancelled");
    }
}
#[test]
fn autonomy_01_malformed_profiles_are_rejected_without_calls() {
    let f = Autonomy::new();
    for profile in [
        Value::Null,
        json!("unknown"),
        json!(true),
        json!({}),
        json!([]),
        json!(2),
    ] {
        let mut job = f.job("bad", "autonomy-once", "balanced");
        job["execution_policy"]["autonomy"] = profile;
        assert!(request(&f.path("state"), "start", job).is_err());
    }
    assert!(!f.path(".codex/pids").exists());
}
#[test]
fn autonomy_02_strict_expands_after_request_digest_and_replays() {
    let f = Autonomy::new();
    let mut job = f.job("strict", "autonomy-once", "strict");
    job["manual_recovery"] = json!(false);
    job["interactive_questions"] = json!(false);
    let id = f.start(job.clone());
    f.gate(id, "plan");
    let saved = f.job_saved(id);
    assert_eq!(saved["manual_recovery"], true);
    assert_eq!(saved["interactive_questions"], true);
    assert_eq!(f.rpc("start", job), json!({"id":id,"replayed":true}));
}
#[test]
fn autonomy_02_trusted_checks_resulting_policy() {
    let mut f = Autonomy::new();
    drop(f.daemon.take());
    f.legacy = false;
    f.launch();
    let id = f.start(f.job("fresh", "autonomy-once", "trusted_local"));
    assert_eq!(f.job_saved(id)["execution_policy"]["workspace"], "isolated");
    f.rpc("cancel", json!({"id":id}));
    f.wait("run", id, |r| r["status"] == "cancelled");
    drop(f.daemon.take());
    f.legacy = true;
    f.launch();
    let error = request(
        &f.path("state"),
        "start",
        f.job("legacy", "autonomy-once", "trusted_local"),
    )
    .unwrap_err();
    assert!(
        error
            .to_string()
            .contains("trusted_local requires isolated workspaces"),
        "{error}"
    );
}

#[test]
fn autonomy_03_every_must_fix_target_is_corrected_in_one_round() {
    let f = Autonomy::new();
    let id = f.start(f.job("multi", "autonomy-once", "balanced"));
    f.approve(id);
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    let rows = f.corrected(id, 1);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["agent"], "Core");
    let v = &rows[0]["value"];
    for (key, value) in [
        ("decided_by", json!("profile")),
        ("profile", json!("balanced")),
        ("round", json!(1)),
        ("version", json!(1)),
        ("task_ids", json!(["a", "b"])),
        ("finding_ids", json!(["F1", "F2"])),
    ] {
        assert_eq!(v[key], value, "{key}");
    }
    let db = rusqlite::Connection::open(f.path("state/core.sqlite3")).unwrap();
    let gates:i64=db.query_row("SELECT count(*) FROM events WHERE run_id=?1 AND kind='awaiting_input' AND json_extract(message,'$.kind')='correction'",[id],|r|r.get(0)).unwrap();
    assert_eq!(gates, 0);
    let tasks = f.rpc("graph", json!({"id":id}));
    for t in tasks["tasks"].as_array().unwrap() {
        assert_eq!(t["task_attempt"], 2);
    }
}
#[test]
fn autonomy_03_two_auto_rounds_then_one_human_round() {
    let f = Autonomy::new();
    let id = f.start(f.job("cap", "autonomy-always", "balanced"));
    f.approve(id);
    let gate = f.gate(id, "correction");
    let rows = f.corrected(id, 2);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["value"]["round"], 1);
    assert_eq!(rows[1]["value"]["round"], 2);
    assert_eq!(gate["version"], 3);
    f.rpc("send_correction",json!({"id":id,"version":gate["version"],"task_id":"a","finding_ids":["F1"],"note":"One last correction"}));
    f.wait("run", id, |r| r["status"] == "failed");
    assert_eq!(f.events(id, "correction_requested").len(), 3);
}
#[test]
fn autonomy_03_suggestions_alone_wait_for_human() {
    let f = Autonomy::new();
    let id = f.start(f.job("tips", "autonomy-suggestions", "balanced"));
    f.approve(id);
    f.gate(id, "correction");
    assert!(f.events(id, "correction_requested").is_empty());
}
#[test]
fn autonomy_03_zero_retry_budget_opens_human_gate() {
    let f = Autonomy::new();
    let mut job = f.job("budget", "autonomy-once", "balanced");
    job["execution_policy"]["run_budget"] = json!({"max_calls":30,"max_auto_retries":0});
    let id = f.start(job);
    f.approve(id);
    f.gate(id, "correction");
    assert!(f.events(id, "correction_requested").is_empty());
    assert_eq!(
        f.rpc("execution_report", json!({"id":id}))["run_budget"]["auto_retries_reserved"],
        0
    );
}
#[test]
fn autonomy_recovered_balanced_child_has_no_profile_and_needs_human_correction() {
    recovered("balanced");
}
#[test]
fn autonomy_recovered_strict_child_keeps_both_flags() {
    recovered("strict");
}
fn recovered(profile: &str) {
    let mut f = Autonomy::new();
    let id = f.start(f.job("parent", "autonomy-once", profile));
    f.gate(id, "plan");
    drop(f.daemon.take());
    f.launch();
    let child = f.rpc("recover", json!({"id":id,"key":"child"}))["id"]
        .as_i64()
        .unwrap();
    let saved = f.job_saved(child);
    assert!(saved["execution_policy"].get("autonomy").is_none());
    if profile == "strict" {
        assert_eq!(saved["manual_recovery"], true);
        assert_eq!(saved["interactive_questions"], true);
    }
    f.approve(child);
    f.gate(child, "correction");
    assert!(f.events(child, "correction_requested").is_empty());
}

fn structural_fixture() -> Autonomy {
    let mut f = Autonomy::new();
    common::structural_project(f.home.path(), &mut f.team);
    // Initial planning must partition every granted file. Keep e.js outside
    // that frozen grant: proposing it must escalate rather than auto-apply.
    f
}
#[test]
fn autonomy_05_trusted_replan_inside_grants_is_core_authored() {
    let f = structural_fixture();
    let mut job = f.job("replan", "p13-auto-accept", "trusted_local");
    job["structural_replans"] = json!(true);
    job["execution_policy"]["workspace"] = json!("isolated");
    job["execution_policy"]["worker_context"] = json!("task");
    let id = f.start(job);
    f.approve(id);
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    let rows = f.events(id, "replan_applied");
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["agent"], "Core");
    assert_eq!(rows[0]["value"]["decided_by"], "profile");
    assert_eq!(rows[0]["value"]["profile"], "trusted_local");
}
#[test]
fn autonomy_05_one_new_graph_write_path_asks_human() {
    let f = structural_fixture();
    let mut job = f.job("replan", "p13-auto-add-path", "trusted_local");
    job["structural_replans"] = json!(true);
    job["execution_policy"]["workspace"] = json!("isolated");
    job["execution_policy"]["worker_context"] = json!("task");
    let id = f.start(job);
    f.approve(id);
    assert_eq!(f.gate(id, "replan")["kind"], "replan");
    let preview = f.rpc("replan", json!({"id":id,"request_id":"r1"}));
    assert_eq!(preview["requires_new_run"], true);
    assert!(f.events(id, "replan_applied").is_empty());
    assert_eq!(f.rpc("graph", json!({"id":id}))["graph_version"], 1);
}
#[test]
fn autonomy_07_three_workers_one_fix_two_human_decisions() {
    let mut f = Autonomy::new();
    let mut third = f.team[1].clone();
    third.name = "Data".into();
    third.scope = "c.js".into();
    f.team.push(third);
    fs::write(f.path("project/c.js"), "// BASE_C").unwrap();
    fs::write(f.path("project/test.js"),"require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js')+require('./c.js'),6));").unwrap();
    let id = f.start(f.job("whole", "autonomy-once three", "balanced"));
    f.gate(id, "plan");
    assert!(f.events(id, "task_started").is_empty());
    f.approve(id);
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    assert_eq!(f.corrected(id, 1).len(), 1);
    let changes = f.rpc("changes", json!({"id":id}));
    assert!(f.events(id, "candidate_accepted").is_empty());
    f.rpc(
        "decide_candidate",
        json!({"id":id,"digest":changes["digest"],"accept":true}),
    );
    let db = rusqlite::Connection::open(f.path("state/core.sqlite3")).unwrap();
    let humans: i64 = db
        .query_row(
            "SELECT count(*) FROM events WHERE run_id=?1 AND agent='Human'",
            [id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(humans, 2);
}

#[test]
fn autonomy_03_failed_test_and_review_correction_share_cap() {
    let f = Autonomy::new();
    let id = f.start(f.job("mixed", "autonomy-mixed", "balanced"));
    f.approve(id);
    let gate = f.gate(id, "correction");
    let db = rusqlite::Connection::open(f.path("state/core.sqlite3")).unwrap();
    let failed: i64 = db
        .query_row(
            "SELECT count(*) FROM events WHERE run_id=?1 AND kind='tests_failed'",
            [id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(failed, 1);
    assert_eq!(f.events(id, "correction_requested").len(), 1);
    assert_eq!(gate["version"], 3);
}

#[test]
fn autonomy_04_replay_rejects_forged_profile_and_rounds() {
    let f = Autonomy::new();
    let id = f.start(f.job("replay", "autonomy-once", "balanced"));
    f.approve(id);
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    let original = f.corrected(id, 1)[0]["value"].clone();
    let db = rusqlite::Connection::open(f.path("state/core.sqlite3")).unwrap();
    for (field, bad) in [
        ("profile", json!("strict")),
        ("round", json!(0)),
        ("round", json!(2)),
        ("round", json!(3)),
    ] {
        let mut decision = original.clone();
        decision[field] = bad;
        db.execute(
            "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='correction_requested'",
            rusqlite::params![decision.to_string(), id],
        )
        .unwrap();
        assert!(
            request(&f.path("state"), "graph", json!({"id":id})).is_err(),
            "replay accepted forged {field}"
        );
    }
    db.execute(
        "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='correction_requested'",
        rusqlite::params![original.to_string(), id],
    )
    .unwrap();
    // The same valid event is unauthorized if its job loses the frozen profile.
    let mut job = f.job_saved(id);
    job["execution_policy"]
        .as_object_mut()
        .unwrap()
        .remove("autonomy");
    db.execute(
        "UPDATE runs SET job=?1 WHERE id=?2",
        rusqlite::params![job.to_string(), id],
    )
    .unwrap();
    assert!(request(&f.path("state"), "graph", json!({"id":id})).is_err());
}

#[test]
fn autonomy_03_each_auto_round_debits_retry_budget() {
    let f = Autonomy::new();
    let mut job = f.job("one-budget", "autonomy-always", "balanced");
    job["execution_policy"]["run_budget"] = json!({"max_calls":30,"max_auto_retries":1});
    let id = f.start(job);
    f.approve(id);
    f.gate(id, "correction");
    assert_eq!(f.corrected(id, 1).len(), 1);
    let budget = f.rpc("execution_report", json!({"id":id}))["run_budget"].clone();
    assert_eq!(budget["auto_retries_reserved"], 1);
    assert_eq!(budget["remaining_auto_retries"], 0);
}

#[test]
fn autonomy_01_assembly_digest_binds_profile_and_conversation_keeps_questions() {
    let f = Autonomy::new();
    let t = f.rpc(
        "discovery_open",
        json!({"project":f.path("project"),"provider":"codex","key":"open"}),
    )["thread"]
        .as_i64()
        .unwrap();
    let settled = || loop {
        let v = f.rpc("discovery_read", json!({"thread":t}));
        if v["pending"] == false {
            break v;
        }
        f.tick();
    };
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":0,"key":"goal","text":"Sum"}),
    );
    settled();
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":1,"key":"draft"}),
    );
    let design = settled();
    f.rpc("design_decide", json!({"thread":t,"version":design["version"],"key":"approve","digest":design["design"]["digest"],"decision":"approve"}));
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    let mut selection =
        json!({"thread":t,"version":3,"key":"legacy","preset":"Pool","test":"test.js"});
    f.rpc("team_propose", selection.clone());
    let prior = settled();
    selection["key"] = json!("profile");
    selection["version"] = prior["version"].clone();
    selection["execution_policy"] = json!({"autonomy":"balanced"});
    f.rpc("team_propose", selection);
    let next = settled();
    assert_ne!(prior["assembly"]["digest"], next["assembly"]["digest"]);
    assert_eq!(next["assembly"]["execution_policy"]["autonomy"], "balanced");
    let id = f.rpc("design_start_plan", json!({"thread":t,"version":next["version"],"key":"plan","digest":next["assembly"]["digest"]}))["id"].as_i64().unwrap();
    assert_eq!(
        f.gate(id, "plan")["execution_policy"]["autonomy"],
        "balanced"
    );
    assert_eq!(f.job_saved(id)["interactive_questions"], true);
}

#[test]
fn autonomy_03_trusted_also_corrects() {
    let f = Autonomy::new();
    let mut job = f.job("trusted-fix", "autonomy-once", "trusted_local");
    job["execution_policy"]["workspace"] = json!("isolated");
    job["execution_policy"]["worker_context"] = json!("task");
    let id = f.start(job);
    f.approve(id);
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    assert_eq!(f.corrected(id, 1)[0]["value"]["profile"], "trusted_local");
}
#[test]
fn autonomy_03_strict_and_legacy_ask_on_first_review() {
    let f = Autonomy::new();
    for profile in [Some("strict"), None] {
        let mut job = f.job(
            if profile.is_some() {
                "strict"
            } else {
                "legacy"
            },
            "autonomy-once",
            "strict",
        );
        if profile.is_none() {
            job.as_object_mut().unwrap().remove("execution_policy");
        }
        let id = f.start(job);
        f.approve(id);
        f.gate(id, "correction");
        assert!(f.events(id, "correction_requested").is_empty());
        f.rpc("cancel", json!({"id":id}));
        f.wait("run", id, |r| r["status"] == "cancelled");
        let _ = fs::remove_file(f.path(".codex/autonomy-reviews"));
    }
}
#[test]
fn autonomy_02_start_retry_uses_only_requested_profile() {
    let f = Autonomy::new();
    let parent = f.start(f.job("parent", "autonomy-once", "balanced"));
    f.gate(parent, "plan");
    f.rpc("cancel", json!({"id":parent}));
    f.wait("run", parent, |r| r["status"] == "cancelled");
    for profile in [None, Some("strict")] {
        let mut job = f.job(
            if profile.is_some() {
                "named"
            } else {
                "omitted"
            },
            "autonomy-once",
            profile.unwrap_or("balanced"),
        );
        if profile.is_none() {
            job.as_object_mut().unwrap().remove("execution_policy");
        }
        job["parent"] = json!(parent);
        let id = f.start(job);
        f.gate(id, "plan");
        assert_eq!(
            f.job_saved(id)["execution_policy"]["autonomy"],
            json!(profile)
        );
        f.rpc("cancel", json!({"id":id}));
        f.wait("run", id, |r| r["status"] == "cancelled");
    }
}

#[test]
fn autonomy_03_unroutable_must_fix_opens_human_gate_without_dropping_it() {
    let f = Autonomy::new();
    let id = f.start(f.job("unroutable", "autonomy-unroutable", "balanced"));
    f.approve(id);
    let gate = f.gate(id, "correction");
    assert_eq!(gate["findings"].as_array().unwrap().len(), 1);
    assert_eq!(gate["findings"][0]["id"], "F1");
    assert_eq!(gate["findings"][0]["task_id"], "");
    assert!(f.events(id, "correction_requested").is_empty());
    f.rpc("send_correction", json!({"id":id,"version":gate["version"],"task_id":"a","finding_ids":["F1"],"note":"Assign to a"}));
    f.wait("run", id, |r| r["status"] == "awaiting_human");
    let decisions = f.events(id, "correction_requested");
    assert_eq!(decisions.len(), 1);
    assert_eq!(decisions[0]["agent"], "Human");
    assert_eq!(decisions[0]["value"]["task_id"], "a");
    assert_eq!(f.events(id, "structured_review").len(), 2);
}

#[test]
fn autonomy_03_failed_test_after_human_last_round_stops_once() {
    let f = Autonomy::new();
    let id = f.start(f.job("last-test", "autonomy-always human-test-fail", "balanced"));
    f.approve(id);
    let gate = f.gate(id, "correction");
    assert_eq!(gate["version"], 3);
    assert_eq!(f.corrected(id, 2).len(), 2);
    f.rpc(
        "send_correction",
        json!({"id":id,"version":3,"task_id":"a","finding_ids":["F1"],"note":"Final round"}),
    );
    f.wait("run", id, |r| r["status"] == "failed");
    assert_eq!(f.events(id, "correction_requested").len(), 3);
    assert_eq!(f.events(id, "workspace_opened").len(), 4);
    let db = rusqlite::Connection::open(f.path("state/core.sqlite3")).unwrap();
    let failures: i64 = db
        .query_row(
            "SELECT count(*) FROM events WHERE run_id=?1 AND kind='tests_failed'",
            [id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(failures, 1);
}
