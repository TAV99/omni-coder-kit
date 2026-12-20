//! Exercise isolated tasks through a disposable service with offline providers.
use super::*;
use std::{os::unix::fs::PermissionsExt, path::PathBuf, process::Command};

fn isolated(f: &Fixture, key: &str, goal: &str) -> Value {
    let mut job = f.job(key, goal);
    job["execution_policy"] = json!({"workspace":"isolated","worker_context":"task"});
    job["worker_questions"] = json!(goal.contains("dialogue"));
    job
}

/// Core keeps private views under its locked state directory, never in TMPDIR.
fn views(f: &Fixture) -> Vec<PathBuf> {
    fs::read_dir(f.home.join("state/scratch"))
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("omni-worker-"))
        .map(|e| e.path())
        .collect()
}

fn answer(f: &Fixture, id: i64, q: &Value) {
    let task = q["task_id"].as_str().unwrap();
    let text = if task == "a" {
        "Use one unit"
    } else {
        "Second unit"
    };
    f.rpc(
        "worker_answer",
        json!({"id":id,"task_id":task,"turn_id":q["turn_id"],"request_id":q["request_id"],
        "key":format!("ok-{task}"),"answers":[{"id":"method","text":text}]}),
    );
}

fn both(f: &Fixture, key: &str) -> (i64, Vec<Value>) {
    let id = f.start(isolated(f, key, "dialogue-both"));
    assert_eq!(
        f.gate(id, "plan")["execution_policy"]["workspace"],
        "isolated"
    );
    assert!(views(f).is_empty());
    f.approve(id);
    let s = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"]
            .as_array()
            .is_some_and(|a| a.len() == 2)
    });
    (id, s["worker_questions"].as_array().unwrap().clone())
}

#[test]
fn worker_isolation_keeps_two_private_views_on_a_dirty_project() {
    let mut f = Fixture::new();
    let root = f.home.join("project");
    for args in [
        vec!["init", "--quiet", "--template="],
        vec!["remote", "add", "origin", "file:///denied"],
        vec!["add", "a.js"],
    ] {
        assert!(
            Command::new("/usr/bin/git")
                .args(args)
                .current_dir(&root)
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &f.home)
                .status()
                .unwrap()
                .success()
        );
    }
    fs::write(root.join("a.js"), "// BASE_A dirty").unwrap();
    fs::write(root.join("private.js"), "PRIVATE").unwrap();
    fs::create_dir_all(root.join(".git/hooks")).unwrap();
    fs::write(root.join(".git/hooks/post-checkout"), "PRIVATE").unwrap();
    f.launch().unwrap();
    let mut invalid = isolated(&f, "bad", "sum");
    invalid["execution_policy"]["worker_context"] = json!("full");
    assert!(f.try_rpc("start", invalid).is_err());
    let (id, questions) = both(&f, "twins");
    let dirs = views(&f);
    assert_eq!(dirs.len(), 2);
    for file in ["a.js", "b.js"] {
        let dir = dirs.iter().find(|d| d.join(file).exists()).unwrap();
        assert_eq!(
            fs::metadata(dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
        assert_eq!(
            fs::read(dir.join(file)).unwrap(),
            fs::read(root.join(file)).unwrap()
        );
    }
    for q in questions {
        answer(&f, id, &q);
    }
    f.status(id, "awaiting_human");
    let proof = f.get("task_workspaces", id);
    let items = proof["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    assert_ne!(items[0]["isolation_digest"], items[1]["isolation_digest"]);
    assert!(
        items
            .iter()
            .all(|item| item["isolation_digest"].as_str().unwrap().len() == 64)
    );
    assert!(views(&f).is_empty());
    f.interrupt();
    f.launch().unwrap();
    assert_eq!(proof, f.get("task_workspaces", id));
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn worker_isolation_refuses_unexpected_workspace_contents() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let outside = f.home.join("denied.js");
    fs::write(&outside, "PRIVATE").unwrap();
    for fault in ["link", "mode", "extra", "missing", "changed", "hardlink"] {
        let (id, questions) = both(&f, fault);
        let dir = views(&f)
            .into_iter()
            .find(|d| d.join("a.js").exists())
            .unwrap();
        let file = dir.join("a.js");
        match fault {
            "link" => {
                fs::remove_file(&file).unwrap();
                symlink(&outside, &file).unwrap();
            }
            "mode" => fs::set_permissions(&file, fs::Permissions::from_mode(0o700)).unwrap(),
            "extra" => fs::write(dir.join(".generated"), "denied").unwrap(),
            "missing" => fs::remove_file(&file).unwrap(),
            "changed" => fs::write(&file, "unapproved").unwrap(),
            _ => {
                fs::remove_file(&file).unwrap();
                fs::hard_link(&outside, &file).unwrap();
            }
        }
        for q in questions {
            answer(&f, id, &q);
        }
        let failed = f.status(id, "failed");
        assert_eq!(
            failed["error_code"], "workspace_failed",
            "{fault}: {failed}"
        );
        assert!(views(&f).is_empty());
        assert_eq!(fs::read_to_string(&outside).unwrap(), "PRIVATE");
        assert!(
            !f.get("task_workspaces", id)["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["task_id"] == "a")
        );
    }
}

#[test]
fn worker_isolation_cancel_and_restart_never_reuse_scratch_or_approval() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let (id, _) = both(&f, "cancel");
    f.cancel(id);
    assert!(views(&f).is_empty());
    let calls_before_parent = f.launches(".claude");
    let mut job = isolated(&f, "parent", "sum");
    job["manual_recovery"] = json!(true);
    let id = f.start(job);
    f.approve(id);
    f.gate(id, "recovery");
    let parent = f.get("task_workspaces", id)["items"][0].clone();
    f.interrupt();
    let orphan = f.home.join("tmp/omni-worker-unrelated");
    fs::create_dir(&orphan).unwrap();
    fs::write(orphan.join("a.js"), "PRIVATE").unwrap();
    f.launch().unwrap();
    let child = f.rpc("recover", json!({"id":id,"key":"retry"}))["id"]
        .as_i64()
        .unwrap();
    assert_eq!(
        f.gate(child, "plan")["execution_policy"]["workspace"],
        "isolated"
    );
    assert!(views(&f).is_empty());
    assert_eq!(f.get("task_workspaces", child)["items"], json!([]));
    f.approve(child);
    f.gate(child, "recovery");
    let proof = f.get("task_workspaces", child)["items"][0].clone();
    assert_eq!(proof["reused"], true);
    assert_eq!(proof["result_tree"], parent["result_tree"]);
    assert_ne!(proof["isolation_digest"], parent["isolation_digest"]);
    assert_eq!(f.launches(".claude"), calls_before_parent + 1);
    f.cancel(child);
    assert!(views(&f).is_empty());
    assert_eq!(fs::read_to_string(orphan.join("a.js")).unwrap(), "PRIVATE");
}

#[test]
fn worker_isolation_imports_an_anchored_patch_and_rejects_cross_run_evidence() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut proofs = Vec::new();
    for key in ["patch-one", "patch-two"] {
        let id = f.start(isolated(&f, key, "dialogue-patch"));
        f.approve(id);
        f.status(id, "awaiting_human");
        let items = f.get("task_workspaces", id)["items"].clone();
        let item = items
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["task_id"] == "a")
            .unwrap();
        let diff = f.rpc(
            "task_diff",
            json!({"id":id,"seq":item["seq"],"path":"a.js"}),
        );
        assert!(
            diff["diff"]
                .as_str()
                .unwrap()
                .contains("+module.exports=1;")
        );
        proofs.push((id, item["seq"].as_i64().unwrap()));
    }
    let [(old, from), (id, to)] = proofs[..] else {
        unreachable!()
    };
    assert_eq!(f.db().execute("UPDATE events SET message=(SELECT message FROM events WHERE run_id=?1 AND seq=?2) WHERE run_id=?3 AND seq=?4",[old,from,id,to]).unwrap(),1);
    for method in ["graph", "task_workspaces", "agents"] {
        assert!(f.try_rpc(method, json!({"id":id})).is_err());
    }
}

#[test]
fn worker_isolation_restart_during_staging_requires_a_new_plan() {
    use std::time::{Duration, Instant};
    let mut f = Fixture::new();
    f.launch().unwrap();
    let id = f.start(isolated(&f, "crash", "sum"));
    f.approve(id);
    let deadline = Instant::now() + Duration::from_secs(5);
    let dir = loop {
        if let Some(dir) = views(&f).into_iter().find(|d| d.join("a.js").is_file()) {
            break dir;
        }
        assert!(
            Instant::now() < deadline,
            "no private view during base staging"
        );
        std::thread::sleep(Duration::from_millis(2));
    };
    f.interrupt();
    fs::write(dir.join("a.js"), "untrusted crash residue").unwrap();
    f.launch().unwrap();
    // The next Core clears what the crash left before it serves anyone.
    assert!(!dir.exists());
    f.status(id, "interrupted");
    let child = f.rpc("recover", json!({"id":id,"key":"staged-restart"}))["id"]
        .as_i64()
        .unwrap();
    f.gate(child, "plan");
    assert_eq!(f.get("task_workspaces", child)["items"], json!([]));
    f.approve(child);
    f.status(child, "awaiting_human");
    assert!(!dir.exists());
    assert_eq!(f.changed_projects(), 0);
}

#[test]
fn worker_isolation_cancellation_leaves_replaced_directory_alone() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let (id, _) = both(&f, "swapped");
    let original = views(&f).pop().unwrap();
    let moved = f.home.join("moved");
    fs::rename(&original, &moved).unwrap();
    fs::create_dir(&original).unwrap();
    fs::write(original.join("sentinel"), "not owned").unwrap();
    f.cancel(id);
    assert_eq!(
        fs::read_to_string(original.join("sentinel")).unwrap(),
        "not owned"
    );
}
