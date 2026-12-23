//! W8 offline acceptance against the real service and pinned CLI doubles.
use super::*;
use sha2::{Digest, Sha256};
use std::{
    process::{Command, Stdio},
    time::{Duration, Instant},
};

fn hash(text: impl AsRef<[u8]>) -> String {
    format!("{:x}", Sha256::digest(text))
}

// The test computes its oracle from the original grants before starting the
// daemon. Node receives only the expected hashes of the two changed files.
fn expect(f: &Fixture, changes: [(&str, &str, &str); 2]) -> Vec<(String, String)> {
    let root = f.home.join("project");
    let mut assertions = String::from("require('node:test')('exact file bytes',()=>{");
    let mut expected = vec![];
    for (path, old, new) in changes {
        let text = fs::read_to_string(root.join(path)).unwrap();
        assert_eq!(text.matches(old).count(), 1);
        let digest = hash(text.replace(old, new));
        assertions.push_str(&format!("require('node:assert/strict').equal(require('node:crypto').createHash('sha256').update(require('node:fs').readFileSync('{path}')).digest('hex'),'{digest}');"));
        expected.push((path.to_string(), digest));
    }
    fs::write(root.join("test.js"), assertions + "});").unwrap();
    expected
}

const SIZES: [usize; 3] = [32769, 200 * 1024, 2 * 1024 * 1024];

fn synthetic(bytes: usize, legacy: bool) -> (Fixture, Vec<(String, String)>) {
    let mut f = Fixture::new();
    for name in ["a", "b"] {
        let mut text = format!(
            "// BASE_{}\n{}//PRIVATE_PADDING",
            name.to_uppercase(),
            "void 0;\n".repeat(128)
        );
        text.push_str(&"đ".repeat((bytes - text.len() - 1) / 2));
        text.push_str(&"x".repeat(bytes - text.len() - 1));
        text.push('\n');
        assert_eq!(text.len(), bytes);
        fs::write(f.home.join(format!("project/{name}.js")), text).unwrap();
    }
    let expected = expect(
        &f,
        [
            ("a.js", "// BASE_A", "module.exports=1;"),
            ("b.js", "// BASE_B", "module.exports=2;"),
        ],
    );
    f.launch_workers(legacy).unwrap();
    (f, expected)
}

fn policy() -> Value {
    serde_json::from_str(include_str!(
        "../../examples/coordinate/worker-artifacts.json"
    ))
    .unwrap()
}

#[test]
fn worker_large_legacy_refuses_before_dispatch() {
    for n in SIZES {
        let (f, _) = synthetic(n, true);
        let mut job = f.job("baseline", "w5-w7-large");
        let mut legacy = policy();
        legacy.as_object_mut().unwrap().remove("worker_artifacts");
        job["execution_policy"] = legacy;
        let id = f.start(job);
        let run = f.status(id, "failed");
        assert!(
            run["error"].as_str().unwrap().contains("context budget"),
            "{}",
            run["error"]
        );
        assert_eq!(count(&f.events(id), "turn_started"), 0);
        assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    }
}

#[test]
fn worker_large_approved_grants() {
    for n in SIZES {
        let (f, expected) = synthetic(n, true);
        let trial = Trial::begin(&f);
        let mut job = f.job("accept", "w5-w7-large");
        job["execution_policy"] = policy();
        let id = f.start(job);
        f.approve(id);
        // Core lists configured hooks before each project Git command. On a debug build, this
        // much Git work can outlast the shared 18-second wait.
        let deadline = Instant::now() + Duration::from_secs(60);
        while f.get("run", id)["status"] == "running" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(25));
        }
        f.status(id, "awaiting_human");
        trial.finish(f, "synthetic", &[id], &expected);
    }
}

#[test]
fn worker_large_archive_discovery() {
    let mut f = Fixture::new();
    // Resolve the revision once. Pin OMNI_W8_REVISION to the reviewed full
    // commit for acceptance. Ordinary development uses its own committed tree.
    let revision = std::env::var("OMNI_W8_REVISION").unwrap_or_else(|_| {
        let out = Command::new("/usr/bin/git")
            .args(["rev-parse", "HEAD"])
            .output()
            .unwrap();
        assert!(out.status.success());
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    });
    assert!(revision.len() == 40 && revision.bytes().all(|c| c.is_ascii_hexdigit()));
    let root = f.home.join("project");
    for name in ["a.js", "b.js", "test.js"] {
        fs::remove_file(root.join(name)).unwrap();
    }
    let archive = f.home.join("source.tar");
    assert!(
        Command::new("/usr/bin/git")
            .args(["-C", "..", "archive", "--format=tar", "-o"])
            .arg(&archive)
            .arg(&revision)
            .status()
            .unwrap()
            .success()
    );
    assert!(
        Command::new("/usr/bin/tar")
            .arg("-xf")
            .arg(&archive)
            .arg("-C")
            .arg(&root)
            .status()
            .unwrap()
            .success()
    );
    assert!(root.join("apps/macos/OmniKit/Package.swift").is_file());
    assert!(!root.join("test.js").exists());
    let a = "lib/dual/daemon-server.js";
    let b = "lib/dual/authority-store.js";
    let expected = expect(
        &f,
        [
            (a, "events.ndjson is empty", "events.ndjson has no events"),
            (
                b,
                "Phase does not target current candidate",
                "Phase targets a stale candidate",
            ),
        ],
    );
    f.team[1].scope = a.into();
    f.team[2].scope = b.into();
    f.launch().unwrap();
    let trial = Trial::begin(&f);
    let t = f.rpc(
        "discovery_open",
        json!({"project":f.home.join("project"),"provider":"codex","key":"open"}),
    )["thread"]
        .clone();
    let read = || {
        f.wait("discovery_read", json!({"thread":t}), |r| {
            r["pending"] == false
        })
    };
    f.rpc(
        "discovery_send",
        json!({"thread":t,"version":0,"key":"goal","text":"w8-archive"}),
    );
    assert_eq!(read()["version"], 1);
    f.rpc(
        "design_propose",
        json!({"thread":t,"version":1,"key":"draft"}),
    );
    let d = read();
    assert_eq!(d["design"]["goal"], "w8-archive");
    f.rpc("design_decide",json!({"thread":t,"key":"decide","version":2,"digest":d["design"]["digest"],"decision":"approve"}));
    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    f.rpc("team_propose",json!({"thread":t,"key":"team","version":3,"preset":"Pool","test":"test.js","execution_policy":policy()}));
    let preview = read();
    let assembly = &preview["assembly"];
    assert_eq!(assembly["execution_policy"]["worker_artifacts"], true);
    let id = f.replay(
        "design_start_plan",
        json!({"thread":t,"key":"launch","version":4,"digest":assembly["digest"]}),
    )["id"]
        .as_i64()
        .unwrap();
    assert_eq!(
        f.gate(id, "plan")["execution_policy"],
        assembly["execution_policy"]
    );
    assert_eq!(f.launches(".claude") + f.launches(".gemini"), 0);
    f.approve(id);
    f.status(id, "awaiting_human");
    trial.finish(f, "archive", &[id], &expected);
}

fn disk(f: &Fixture) -> i64 {
    ["core.sqlite3", "core.sqlite3-wal"]
        .iter()
        .map(|name| fs::metadata(f.home.join("state").join(name)).unwrap().len() as i64)
        .sum()
}

struct Trial {
    started: Instant,
    bytes: i64,
}

impl Trial {
    fn begin(f: &Fixture) -> Self {
        Self {
            bytes: disk(f),
            started: Instant::now(),
        }
    }

    fn finish(self, mut f: Fixture, case: &str, ids: &[i64], expected: &[(String, String)]) {
        let elapsed = self.started.elapsed().as_millis();
        let pid = f.health()["pid"].as_u64().unwrap();
        let ps = Command::new("/bin/ps")
            .args(["-o", "rss=", "-p", &pid.to_string()])
            .output()
            .unwrap();
        assert!(ps.status.success());
        let rss = std::str::from_utf8(&ps.stdout)
            .unwrap()
            .trim()
            .parse::<u64>()
            .unwrap();
        let growth = disk(&f) - self.bytes;
        let mut calls = 0;
        let mut context = 0;
        let mut reused = 0;
        for &id in ids {
            let report = f.get("execution_report", id);
            calls += report["totals"]["calls"].as_u64().unwrap();
            context += report["totals"]["serialized_bytes"].as_u64().unwrap();
            reused += report["reused_tasks"].as_u64().unwrap();
            for sample in report["attempts"].as_array().unwrap() {
                if sample["task_id"].is_string() {
                    assert!(sample["serialized_bytes"].as_u64().unwrap() <= 65536);
                }
            }
            if ids.len() == 1 {
                for task in ["a", "b"] {
                    assert_eq!(report["by_task"][task]["calls"], 4);
                }
            }
        }
        let id = *ids.last().unwrap();
        let events = f.events(id);
        for kind in ["tests_passed", "review_approved"] {
            assert_eq!(count(&events, kind), 1);
        }
        assert_eq!(count(&events, "task_completed"), 2);
        assert!(
            events
                .iter()
                .all(|e| e["message"].as_str().unwrap().len() <= 65536
                    && !e["message"].as_str().unwrap().contains("PRIVATE_PADDING"))
        );
        if ids.len() == 1 {
            let starts = events
                .iter()
                .take_while(|e| e["kind"] != "task_completed")
                .filter(|e| e["kind"] == "task_started")
                .count();
            assert_eq!(starts, 2);
        }
        // Each receipt must commit to exactly one of our two independent edits.
        for (path, digest) in expected {
            let e = events
                .iter()
                .find(|e| {
                    e["kind"] == "task_completed"
                        && e["message"].as_str().is_some_and(|m| {
                            let receipt: Value = serde_json::from_str(m).unwrap();
                            receipt["files"][path] == *digest
                                && receipt["workspace"]["files"][0]["after"] == *digest
                        })
                })
                .expect("Missing result hash");
            if case == "archive" {
                let diff = f.rpc("task_diff", json!({"id":id,"seq":e["seq"],"path":path}));
                assert!(diff["diff"].as_str().unwrap().contains("@@"));
            }
        }
        let changes = f.get("changes", id);
        assert_eq!(changes["files"].as_array().unwrap().len(), 2);
        let args = json!({"id":id,"digest":changes["digest"]});
        assert!(f.try_rpc("export_patch", args.clone()).is_err());
        f.rpc(
            "decide_candidate",
            json!({"id":id,"digest":changes["digest"],"accept":true}),
        );
        let export = f.rpc("export_patch", args);
        let patch = export["patch"].as_str().unwrap();
        assert_eq!(export["patch_sha256"], hash(patch));
        // Apply the actual exported diff to a detached copy of just the two
        // original files. The Fixture also re-hashes the entire source tree.
        let copy = f.home.join("verify");
        let mut size = 0;
        for (path, _) in expected {
            let dest = copy.join(path);
            fs::create_dir_all(dest.parent().unwrap()).unwrap();
            size += fs::copy(f.home.join("project").join(path), dest).unwrap();
        }
        let mut git = Command::new("/usr/bin/git")
            .env_clear()
            .current_dir(&copy)
            .args(["apply", "--no-index", "-"])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        git.stdin
            .take()
            .unwrap()
            .write_all(patch.as_bytes())
            .unwrap();
        assert!(git.wait().unwrap().success());
        for (path, sha) in expected {
            assert_eq!(&hash(fs::read(copy.join(path)).unwrap()), sha);
        }
        assert_eq!(f.changed_projects(), 0);
        f.interrupt();
        let db = f.db();
        assert_eq!(
            db.query_row("PRAGMA integrity_check", [], |row| row.get::<_, String>(0))
                .unwrap(),
            "ok"
        );
        assert!(
            !db.prepare("PRAGMA foreign_key_check")
                .unwrap()
                .exists([])
                .unwrap()
        );
        drop(db);
        let launches: usize = [".codex", ".claude", ".gemini"]
            .iter()
            .map(|c| f.launches(c))
            .sum();
        let home = f.home.clone();
        drop(f);
        assert!(!home.exists());
        println!(
            "OMNI_W8 {}",
            json!({"case":case,"bytes":size,"elapsed_ms":elapsed,"rss_kib":rss,
            "db_wal_growth":growth,"calls":calls,"launches":launches,"serialized_bytes":context,
            "reused":reused,"patch_sha256":hash(patch),
            "results_sha256":hash(serde_json::to_vec(expected).unwrap()),"cleanup":true})
        );
    }
}

#[test]
fn worker_large_quota_restart() {
    let (mut f, expected) = synthetic(200 * 1024, true);
    let mut job = f.job("interrupt", "w5-w7-hold w5-replace");
    job["execution_policy"] = policy();
    let trial = Trial::begin(&f);
    let parent = f.start(job);
    f.approve(parent);
    let db = f.db();
    f.wait("run", json!({"id":parent}), |_| {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND kind='tests_passed')",
            [parent],
            |r| r.get::<_, bool>(0),
        )
        .unwrap()
    });
    drop(db);
    f.interrupt();
    f.launch().unwrap();
    let events = f.events(parent);
    assert_eq!(count(&events, "replan_requested"), 1);
    assert_eq!(count(&events, "review_approved"), 0);
    assert_eq!(count(&events, "task_completed"), 2);
    let report = f.get("execution_report", parent);
    assert_eq!(report["by_provider"]["agy"]["errors"], 1);
    assert_eq!(report["by_task"]["a"]["calls"], 4);
    assert_eq!(report["by_task"]["b"]["calls"], 6);
    assert!(
        report["attempts"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["task_id"] == "b" && s["provider"] == "claude" && s["status"] != "error")
    );
    assert_eq!(
        f.get("recovery_status", parent)["checkpoint_tasks"],
        json!(["a", "b"])
    );
    let req = json!({"id":parent,"key":"resume"});
    let child = f.rpc("recover", req.clone())["id"].as_i64().unwrap();
    assert_eq!(f.rpc("recover", req)["id"], child);
    assert_eq!(
        f.gate(child, "plan")["execution_policy"]["worker_artifacts"],
        true
    );
    f.approve(child);
    f.status(child, "awaiting_human");
    let recovered = f.get("execution_report", child);
    assert_eq!(recovered["reused_tasks"], 2);
    assert_eq!(recovered["by_task"], json!({}));
    trial.finish(f, "quota_restart", &[parent, child], &expected);
}

#[test]
fn isolated_default_large_checked_patch_and_exact_export() {
    let (f, expected) = synthetic(200 * 1024, false);
    let trial = Trial::begin(&f);
    let id = f.start(f.job("default", "w5-w7-large"));
    f.approve(id);
    f.status(id, "awaiting_human");
    trial.finish(f, "isolated-default", &[id], &expected);
}
