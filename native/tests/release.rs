//! P16 exercises the local release artifact, even from the debug test runner.
#![cfg(target_os = "macos")]
use serde_json::Value;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::Command,
};

fn candidate() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("target/release/omni-core")
}

fn run(name: &str, args: &[&Path], ok: bool) -> Option<Value> {
    let out = Command::new("/bin/bash")
        .arg(format!("scripts/{name}.sh"))
        .args(args)
        .env("OMNI_NATIVE_HOME", "PRIVATE_FIXTURE_MARKER")
        .env("OMNI_P15_DELIVERY_PARENT", "PRIVATE_FIXTURE_MARKER")
        .output()
        .unwrap();
    assert_eq!(
        out.status.success(),
        ok,
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    for stream in [&out.stdout, &out.stderr] {
        let text = String::from_utf8_lossy(stream);
        for private in [
            "PRIVATE_FIXTURE_MARKER",
            "/Users/",
            "/private/",
            "/var/folders/",
        ] {
            assert!(!text.contains(private), "private output");
        }
    }
    if !ok {
        assert!(out.stdout.is_empty());
        return None;
    }
    let report: Value = serde_json::from_slice(&out.stdout).unwrap();
    let path = args.last().unwrap().join("report.json");
    assert_eq!(out.stdout, fs::read(&path).unwrap());
    assert_eq!(
        fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(report["distribution_ready"], false);
    assert!(
        report["blockers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|b| b == "signing")
    );
    Some(report)
}

fn sandbox() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("p16-")
        .tempdir_in("/private/tmp")
        .unwrap()
}

#[test]
fn p16_release_manifest() {
    // Every checkout can check the recorded pair without rebuilding either binary.
    let current: Value =
        serde_json::from_str(include_str!("../evidence/p16/candidate.json")).unwrap();
    let restored: Value =
        serde_json::from_str(include_str!("../evidence/p16/restore.json")).unwrap();
    let candidate: Value = serde_json::from_str(include_str!(
        "../../scripts/core-reliability/candidate-1.json"
    ))
    .unwrap();
    let prior: Value = serde_json::from_str(include_str!(
        "../../scripts/core-reliability/candidate-cd5684de/candidate-1.json"
    ))
    .unwrap();
    assert_eq!(current["sha256"], candidate["sha256"]);
    assert_eq!(restored["old_sha256"], prior["sha256"]);
    for field in [
        "sha256",
        "protocol",
        "architecture",
        "schema",
        "source_revision",
        "build_inputs_sha256",
    ] {
        assert!(!current[field].is_null());
        assert_eq!(current[field], restored[field], "{field}");
    }
    assert_eq!(current["core_checks"], "passed");
    assert_eq!(restored["restore_drill"], "passed");
    for report in [current, restored] {
        assert_eq!(report["distribution_ready"], false);
        assert_eq!(report["desktop_checks"], "missing");
        let text = report.to_string();
        assert!(!text.contains("PRIVATE_FIXTURE_MARKER") && !text.contains('/'));
    }
}

#[test]
#[ignore = "requires the pinned macOS arm64 release artifact and offline build inputs"]
fn p16_release_stage() {
    let root = sandbox();
    let dest = root.path().join("Ứng dụng");
    let report = run("release-check", &[&candidate(), &dest], true).unwrap();
    assert_eq!(report["protocol"], 1);
    assert_eq!(report["schema"], 3);
    assert_eq!(report["core_checks"], "passed");
    assert_eq!(report["p15_tests"], 12);
    assert_eq!(report["leaked_children"], 0);
    assert_eq!(report["remaining_sockets"], 0);
    assert_eq!(report["timeouts"], 0);
    assert!(report["peak_rss_bytes"].as_u64().unwrap() > 0);
    assert_eq!(report["architecture"], "arm64");
    assert_eq!(
        report["sha256"],
        "5493c6b278406451350706a88e2b4f8ae8781d1616ddf8ab4ed7c3873ff34b3e"
    );
}

#[test]
fn p16_release_refusals() {
    let tmp = sandbox();
    let root = tmp.path();
    let existing = root.join("used");
    fs::create_dir(&existing).unwrap();
    fs::write(existing.join("core.sock"), b"owned elsewhere").unwrap();
    let link = root.join("link");
    symlink(&existing, &link).unwrap();
    for dest in [&existing, &link] {
        run("release-check", &[&candidate(), dest], false);
    }
    assert_eq!(
        fs::read(existing.join("core.sock")).unwrap(),
        b"owned elsewhere"
    );
    let invalid = root.join("invalid");
    fs::write(&invalid, b"PRIVATE_FIXTURE_MARKER").unwrap();
    fs::set_permissions(&invalid, fs::Permissions::from_mode(0o700)).unwrap();
    run("release-check", &[&invalid, &root.join("out")], false);
    assert!(!root.join("out/report.json").exists());
    assert!(
        Command::new("/usr/bin/python3")
            .args(["-I", "-B", "tests/support/release_checks.py"])
            .status()
            .unwrap()
            .success()
    );
}

#[test]
fn p16_restore_refusals() {
    let root = sandbox();
    for old in [&root.path().join("missing"), &candidate()] {
        run(
            "restore-drill",
            &[old, &candidate(), &root.path().join("new")],
            false,
        );
        assert!(!root.path().join("new").exists());
    }
}

#[test]
#[ignore = "requires OLD_CORE pointing to the approved prior release"]
fn p16_restore_drill() {
    let tmp = sandbox();
    let old = PathBuf::from(std::env::var_os("OLD_CORE").expect("set OLD_CORE"));
    let dest = tmp.path().join("restore");
    let report = run("restore-drill", &[&old, &candidate(), &dest], true).unwrap();
    assert_eq!(report["restore_drill"], "passed");
    assert_ne!(report["old_sha256"], report["sha256"]);
    assert_eq!(report["old_schema"], 3);
    assert_eq!(report["migration_from"], 2);
    assert_eq!(report["schema"], 3);
    assert_eq!(report["runs"], 2);
    assert!(report["events"].as_u64().unwrap() > 0);
    for key in [
        "backup_integrity",
        "source_unchanged",
        "receipt_replay",
        "failed_migration",
        "future_refused",
        "corrupt_refused",
        "limited_write_refused",
        "rollback_matches",
    ] {
        assert_eq!(report[key], true, "{key}");
    }
    assert!(dest.join("private/failed.sqlite3").is_file());
}

fn support_checks(script: &str, args: &[&str]) {
    let output = Command::new("/usr/bin/python3")
        .args(["-I", "-B"])
        .arg(format!("tests/support/{script}_checks.py"))
        .args(args)
        .output()
        .unwrap();
    let log = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success() && log.contains("Ran ") && !log.contains("Ran 0 tests"),
        "{log}"
    );
}

#[test]
fn p16_offline_support() {
    support_checks("soak", &[]);
    support_checks("diagnostic", &[]);
}

#[test]
#[ignore = "requires the pinned macOS arm64 release artifact and CLI doubles"]
fn p16_isolated_health_report() {
    support_checks("diagnostic", &["--real"]);
}

#[test]
fn p16_support_manifest() {
    let dir = sandbox();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let out = dir.path().join("report.json");
    let evidence = Path::new(env!("CARGO_MANIFEST_DIR")).join("evidence/p16");
    let output = Command::new("/bin/bash")
        .args(["scripts/support.sh", "--out"])
        .arg(&out)
        .arg("--soak")
        .arg(evidence.join("soak.json"))
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(output.stdout.is_empty() && output.stderr.is_empty());
    let bytes = fs::read(out).unwrap();
    assert_eq!(bytes, fs::read(evidence.join("support.json")).unwrap());
    let report: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(report["soak"]["status"], "passed");
    assert_eq!(report["service"]["status"], "not_requested");
    assert_eq!(report["distribution_ready"], false);
}
