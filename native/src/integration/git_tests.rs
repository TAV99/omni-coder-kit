use super::{tests::fixture, *};
use std::{fs, os::unix::fs::PermissionsExt, process::Command};

pub(super) fn git(project: &Path, args: &[&str]) -> String {
    let mut cmd = Command::new("/usr/bin/git");
    cmd.env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .current_dir(project)
        .args(args);
    if std::env::var_os("SEC1_GLOBAL_GIT_TEST_WORKER").is_some() {
        cmd.env("HOME", std::env::var_os("HOME").unwrap());
    }
    let (status, stdout, stderr) = crate::provider::capture_process(
        cmd,
        "",
        &std::sync::atomic::AtomicBool::new(false),
        std::time::Duration::from_secs(5),
    )
    .unwrap();
    assert!(
        status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&stderr)
    );
    String::from_utf8(stdout).unwrap().trim_end().to_owned()
}

pub(super) fn repo(home: &Path) -> (Connection, PathBuf, String) {
    let (mut store, project) = fixture(home, true);
    git(&project, &["init", "-q", "-b", "main"]);
    git(&project, &["config", "user.name", "Test"]);
    git(&project, &["config", "commit.gpgSign", "false"]);
    git(
        &project,
        &["config", "user.email", "fixture@example.invalid"],
    );
    fs::set_permissions(project.join("value.py"), fs::Permissions::from_mode(0o755)).unwrap();
    git(&project, &["add", "value.py", "test_value.py"]);
    git(&project, &["commit", "-qm", "fixture"]);
    let digest = preview(home, 1).unwrap();
    store
        .decide(1, &json!({"id":1,"digest":digest,"accept":true}))
        .unwrap();
    (connect(home, true).unwrap(), project, digest)
}

fn status(db: &Connection) -> Value {
    shipping::inspect(db, 1).unwrap().status()
}

#[test]
fn local_branch_contains_only_reviewed_bytes_and_preserves_user_state() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    fs::write(project.join("notes.txt"), "staged").unwrap();
    git(&project, &["add", "notes.txt"]);
    fs::write(project.join("notes.txt"), "unstaged").unwrap();
    fs::write(project.join("local.tmp"), "untracked").unwrap();
    let index = fs::read(project.join(".git/index")).unwrap();
    let hook = project.join(".git/hooks/reference-transaction");
    fs::write(&hook, "#!/bin/sh\ntouch should-not-run\nexit 1\n").unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
    let plan = status(&db);
    assert_eq!(plan["state"], "ready", "{plan}");
    assert_eq!(plan["can_commit"], true);
    let head = plan["head"].as_str().unwrap();
    let branch = plan["branch"].as_str().unwrap();
    assert!(branch.starts_with("codex/"));
    let record = shipping::create(&mut db, 1, &digest, head).unwrap();
    assert_eq!(record.branch, branch);
    assert_eq!(git(&project, &["rev-parse", "HEAD"]), head);
    assert_eq!(git(&project, &["branch", "--show-current"]), "main");
    assert_eq!(git(&project, &["rev-parse", branch]), record.commit);
    assert_eq!(git(&project, &["rev-parse", &format!("{branch}^")]), head);
    assert_eq!(
        git(&project, &["diff", "--name-only", head, branch]),
        "pkg/internal/add.py\nvalue.py"
    );
    assert_eq!(
        git(&project, &["show", &format!("{branch}:value.py")]),
        "from pkg.internal.add import x"
    );
    assert_eq!(
        git(
            &project,
            &["show", &format!("{branch}:pkg/internal/add.py")]
        ),
        "x=2"
    );
    assert!(git(&project, &["ls-tree", branch, "value.py"]).starts_with("100755 "));
    assert_eq!(fs::read(project.join(".git/index")).unwrap(), index);
    assert_eq!(
        fs::read_to_string(project.join("notes.txt")).unwrap(),
        "unstaged"
    );
    assert_eq!(
        fs::read_to_string(project.join("value.py")).unwrap(),
        "x=0\n"
    );
    assert!(!project.join("pkg").exists() && !project.join("should-not-run").exists());
    assert!(shipping::create(&mut db, 1, &digest, head).is_err());
    drop(db);
    let db = connect(&home, true).unwrap();
    let saved = status(&db);
    assert_eq!(saved["state"], "committed");
    assert_eq!(saved["commit"], record.commit);
    assert_eq!(saved["can_commit"], false);
    assert_eq!(saved["status"], "awaiting_human");
    fs::remove_file(&hook).unwrap();
    git(&project, &["branch", "-f", branch, "main"]);
    assert_eq!(status(&db)["state"], "branch_changed");
}

#[test]
fn git_rechecks_the_base_selection_and_ref_before_writing() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    let plan = status(&db);
    let head = plan["head"].as_str().unwrap();
    let branch = plan["branch"].as_str().unwrap();
    assert!(shipping::create(&mut db, 1, "wrong", head).is_err());
    fs::write(project.join("value.py"), "x=9\n").unwrap();
    assert!(shipping::create(&mut db, 1, &digest, head).is_err());
    git(&project, &["commit", "-qam", "different base"]);
    fs::write(project.join("value.py"), "x=0\n").unwrap();
    assert_eq!(status(&db)["state"], "base_mismatch");
    git(&project, &["commit", "-qam", "restore"]);
    assert!(shipping::create(&mut db, 1, &digest, head).is_err());
    assert_eq!(git(&project, &["branch", "--list", branch]), "");
    git(&project, &["branch", branch]);
    let current = git(&project, &["rev-parse", "HEAD"]);
    assert_eq!(status(&db)["state"], "branch_exists");
    assert!(shipping::create(&mut db, 1, &digest, &current).is_err());
    assert_eq!(git(&project, &["rev-parse", branch]), current);
}

#[test]
fn recovered_ref_is_recognized_without_claiming_an_unfinished_preparation() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    let head = git(&project, &["rev-parse", "HEAD"]);
    // Simulate a failure persisting the receipt after Git creates the ref.
    db.execute_batch("CREATE TRIGGER lost_receipt BEFORE INSERT ON events WHEN NEW.kind='git_committed' BEGIN SELECT RAISE(ABORT,'interrupted'); END;").unwrap();
    assert!(shipping::create(&mut db, 1, &digest, &head).is_err());
    drop(db);
    let mut db = connect(&home, true).unwrap();
    let view = status(&db);
    assert_eq!(view["state"], "committed");
    assert_eq!(view["recovered"], true);
    assert_eq!(view["can_commit"], false);
    assert_eq!(
        view["commit"],
        git(&project, &["rev-parse", view["branch"].as_str().unwrap()])
    );
    assert!(shipping::create(&mut db, 1, &digest, &head).is_err());
}

#[test]
fn active_jobs_and_signing_requirements_block_local_commits() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    let head = git(&project, &["rev-parse", "HEAD"]);
    db.execute("INSERT INTO runs(key,project,job,status,phase) SELECT 'busy',project,job,'running','think' FROM runs WHERE id=1",[]).unwrap();
    assert_eq!(status(&db)["state"], "project_active");
    assert!(shipping::create(&mut db, 1, &digest, &head).is_err());
    db.execute("UPDATE runs SET status='cancelled' WHERE key='busy'", [])
        .unwrap();
    git(&project, &["config", "commit.gpgSign", "true"]);
    assert_eq!(status(&db)["state"], "signing_required");
    assert!(shipping::create(&mut db, 1, &digest, &head).is_err());
    assert_eq!(git(&project, &["branch", "--list", "codex/*"]), "");
}

#[test]
fn sec1_configured_hooks_are_disabled_during_delivery() {
    let mut failures = vec![];
    for (name, event) in [
        ("sec1.Ref.Hook", "reference-transaction"),
        ("sec1= mixed.Name", "post-index-change"),
    ] {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (mut db, project, digest) = repo(&home);
        let marker = home.join("hook-ran");
        let key = format!("hook.{name}");
        git(&project, &["config", &format!("{key}.event"), event]);
        git(
            &project,
            &[
                "config",
                &format!("{key}.command"),
                &format!("touch '{}'", marker.display()),
            ],
        );
        // Duplicate names from multiple entries must be harmless to the eventual enumerator.
        git(
            &project,
            &["config", "--add", &format!("{key}.event"), event],
        );
        let head = git(&project, &["rev-parse", "HEAD"]);
        let result = shipping::create(&mut db, 1, &digest, &head);
        if result.is_err() || marker.exists() {
            failures.push(format!(
                "{name}: create={:?}, hook ran={}",
                result.err(),
                marker.exists()
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn sec1_unprotected_configured_hook_control() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (_db, project, _) = repo(&home);
    let marker = home.join("hook-control");
    git(
        &project,
        &["config", "hook.sec1.event", "reference-transaction"],
    );
    git(
        &project,
        &[
            "config",
            "hook.sec1.command",
            &format!("touch '{}'", marker.display()),
        ],
    );
    git(&project, &["update-ref", "refs/heads/sec1-control", "HEAD"]);
    assert!(
        marker.exists(),
        "Git must support configured hooks for this regression suite"
    );
}

#[test]
fn sec1_program_starting_git_settings_control() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    let marker = home.join("program-ran");
    let program = home.join("marker-program");
    fs::write(
        &program,
        format!("#!/bin/sh\ntouch '{}'\nexit 1\n", marker.display()),
    )
    .unwrap();
    fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
    for key in [
        "core.fsmonitor",
        "core.pager",
        "diff.external",
        "diff.x.textconv",
        "filter.x.clean",
        "filter.x.process",
        "gpg.program",
        "credential.helper",
        "alias.ls-files",
    ] {
        git(&project, &["config", key, program.to_str().unwrap()]);
    }
    // Exercise driver/filter selection as well as merely storing the settings.
    fs::write(project.join(".gitattributes"), "*.py diff=x filter=x\n").unwrap();
    // K1 uses this exact Git reader and inventory argv; no read-consent state is changed.
    let inventory = crate::graph::read_project_git(
        &project,
        &[
            "-c",
            "core.excludesFile=/dev/null",
            "ls-files",
            "--cached",
            "--others",
            "--exclude-standard",
            "-z",
            "--",
            ".",
        ],
        &std::sync::atomic::AtomicBool::new(false),
    )
    .unwrap();
    assert!(inventory.split('\0').any(|p| p == "value.py"));
    let view = status(&db);
    assert_eq!(view["state"], "ready");
    shipping::create(&mut db, 1, &digest, view["head"].as_str().unwrap()).unwrap();
    assert!(!marker.exists());
}

#[test]
fn sec1_global_configured_hooks_are_disabled() {
    // Re-enter only this test with a disposable HOME. No process-wide environment mutation,
    // real user config write, or production consent seam is needed.
    const WORKER: &str = "SEC1_GLOBAL_GIT_TEST_WORKER";
    if std::env::var_os(WORKER).is_none() {
        let dir = crate::private_scratch().unwrap();
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", dir.path())
            .env(WORKER, "1")
            .args([
                "--exact",
                "integration::git_tests::sec1_global_configured_hooks_are_disabled",
                "--nocapture",
            ]);
        let (status, out, err) = crate::provider::capture_process(
            cmd,
            "",
            &std::sync::atomic::AtomicBool::new(false),
            std::time::Duration::from_secs(60),
        )
        .unwrap();
        assert!(
            status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&out),
            String::from_utf8_lossy(&err)
        );
        return;
    }
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, project, digest) = repo(&home);
    let marker = home.join("global-hook-ran");
    for (name, event) in [
        ("global.Ref= Hook", "reference-transaction"),
        ("global.Index", "post-index-change"),
    ] {
        git(
            &project,
            &["config", "--global", &format!("hook.{name}.event"), event],
        );
        git(
            &project,
            &[
                "config",
                "--global",
                &format!("hook.{name}.command"),
                &format!("touch '{}'", marker.display()),
            ],
        );
    }
    let head = git(&project, &["rev-parse", "HEAD"]);
    let result = shipping::create(&mut db, 1, &digest, &head);
    assert!(
        result.is_ok() && !marker.exists(),
        "global hook ran={}, error={:?}",
        marker.exists(),
        result.err()
    );
}
