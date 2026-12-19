use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::fs::symlink,
    path::Path,
    process::{Command, Output, Stdio},
};

const EDIT: &[&str] = &["--edit", "a.rs", "--read", "b.rs"];

fn invoke(root: &Path, grants: &[&str], input: &[u8]) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_omni-core"))
        .arg("worker-preview")
        .arg(root)
        .args(grants)
        .env("OMNI_NATIVE_HOME", "invalid-relative-home")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let _ = child.stdin.take().unwrap().write_all(input);
    child.wait_with_output().unwrap()
}

fn ok(root: &Path, grants: &[&str], request: Value) -> Value {
    let out = invoke(root, grants, request.to_string().as_bytes());
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(out.stderr.is_empty());
    serde_json::from_slice(&out.stdout).unwrap()
}

fn deny(root: &Path, grants: &[&str], request: Value) {
    let out = invoke(root, grants, request.to_string().as_bytes());
    assert!(!out.status.success() && out.stdout.is_empty());
    assert!(!String::from_utf8_lossy(&out.stderr).contains("PRIVATE"));
}

fn fixture() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("a.rs"), "fn sample() {}\n").unwrap();
    fs::write(dir.path().join("b.rs"), "sample();\n").unwrap();
    dir
}

fn snapshot(root: &Path, grants: &[&str]) -> Value {
    let result = ok(root, grants, json!({"op":"list"}));
    assert_eq!(result["snapshot"].as_str().unwrap().len(), 64);
    result["snapshot"].clone()
}

#[test]
fn ranges_late_utf8_pages_and_stale_snapshot() {
    let dir = fixture();
    let root = dir.path();
    let n = 2 * 1024 * 1024;
    let source = format!("{}aệ\r\n", "x".repeat(n));
    fs::write(root.join("a.rs"), &source).unwrap();
    let list = ok(root, EDIT, json!({"op":"list"}));
    assert_eq!(list["files"][0]["bytes"], source.len());
    assert_eq!(list["files"][1]["edit"], false);
    let read = |offset: usize, bytes: usize| json!({"op":"read","snapshot":list["snapshot"],"path":"a.rs","offset":offset,"bytes":bytes});
    let page = ok(root, EDIT, read(n, 3));
    assert_eq!(page["text"], "a");
    assert_eq!(page["next"], n + 1);
    let end = ok(root, EDIT, read(n + 1, 5));
    assert_eq!(end["text"], "ệ\r\n");
    assert!(end["next"].is_null());
    for (offset, bytes) in [
        (n + 2, 3),
        (n + 1, 1),
        (source.len() + 1, 1),
        (0, 16385),
        (0, 0),
    ] {
        deny(root, EDIT, read(offset, bytes));
    }
    deny(root, &["--read", "a.rs", "--read", "b.rs"], read(n, 3));
    fs::write(root.join("b.rs"), "changed").unwrap();
    deny(root, EDIT, read(n, 3));
    assert_eq!(fs::read_to_string(root.join("a.rs")).unwrap(), source);
}

#[test]
fn ranges_enforce_grants_input_and_content_checks() {
    let dir = fixture();
    let root = dir.path();
    let base = snapshot(root, EDIT);
    fs::write(root.join("other.rs"), "PRIVATE").unwrap();
    deny(
        root,
        EDIT,
        json!({"op":"read","snapshot":base,"path":"other.rs","offset":0,"bytes":7}),
    );
    symlink(root.join("other.rs"), root.join("link.rs")).unwrap();
    for path in [
        "../a.rs",
        "a.rs/..",
        "link.rs",
        "password.rs",
        ".git/a.rs",
        "image.bin",
    ] {
        deny(root, &["--read", path], json!({"op":"list"}));
    }
    deny(
        root,
        &["--read", "a.rs", "--edit", "a.rs"],
        json!({"op":"list"}),
    );
    deny(root, EDIT, json!({"op":"list","extra":true}));
    for data in [
        br#"{"op":"list","op":"list"}"#.as_slice(),
        &vec![b' '; 65537],
    ] {
        let out = invoke(root, EDIT, data);
        assert!(!out.status.success() && out.stdout.is_empty());
    }
    let a = root.join("a.rs");
    fs::write(&a, format!("{}password=PRIVATE", "a".repeat(100000))).unwrap();
    deny(root, EDIT, json!({"op":"list"}));
    fs::write(&a, "PRIVATE\0").unwrap();
    deny(root, EDIT, json!({"op":"list"}));
    fs::write(&a, vec![b'x'; 4 * 1024 * 1024 + 1]).unwrap();
    deny(root, EDIT, json!({"op":"list"}));
    fs::write(&a, "ok").unwrap();
    fs::hard_link(&a, root.join("alias.rs")).unwrap();
    deny(root, EDIT, json!({"op":"list"}));
}

// Security review 2026-12-19: a linked folder, a FIFO and a patch that adds
// credential-like text must fail without blocking or writing the project.
#[test]
fn ranges_refuse_linked_folders_fifos_and_secret_patches() {
    let dir = fixture();
    let root = dir.path();
    let outside = tempfile::tempdir().unwrap();
    fs::write(outside.path().join("c.rs"), "PRIVATE").unwrap();
    symlink(outside.path(), root.join("linked")).unwrap();
    deny(root, &["--read", "linked/c.rs"], json!({"op":"list"}));
    let fifo = std::ffi::CString::new(root.join("pipe.rs").to_str().unwrap()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    deny(root, &["--read", "pipe.rs"], json!({"op":"list"}));
    let base = snapshot(root, EDIT);
    let edit = replacement("a.rs", 3, "sample", "password=PRIVATE");
    deny(
        root,
        EDIT,
        json!({"op":"patch","snapshot":base,"edits":[edit]}),
    );
    assert_eq!(
        fs::read_to_string(root.join("a.rs")).unwrap(),
        "fn sample() {}\n"
    );
}

#[test]
fn navigation_pages_scoped_matches_and_verifies_graphify() {
    let dir = fixture();
    let root = dir.path();
    fs::write(
        root.join("a.rs"),
        "// mẫu\npub fn sample() {}\nsample_more();\nsample();\n",
    )
    .unwrap();
    fs::write(root.join("other.rs"), "fn sample() {}").unwrap();
    let base = snapshot(root, EDIT);
    let mut query = json!({"op":"search","snapshot":base,"query":"sample","limit":2});
    let first = ok(root, EDIT, query.clone());
    assert_eq!(
        first["matches"][0],
        json!({"path":"a.rs","line":2,"offset":"// mẫu\npub fn ".len()})
    );
    assert_eq!(first["matches"][1]["line"], 3);
    query["cursor"] = first["next"].clone();
    let second = ok(root, EDIT, query.clone());
    assert_eq!(second["matches"][0]["line"], 4);
    assert_eq!(second["matches"][1]["path"], "b.rs");
    assert!(second["next"].is_null());
    query["cursor"]["path"] = json!("other.rs");
    deny(root, EDIT, query);
    let refs = ok(
        root,
        EDIT,
        json!({"op":"references","snapshot":base,"query":"sample"}),
    );
    assert_eq!(refs["matches"].as_array().unwrap().len(), 3);
    let mut symbol = json!({"op":"symbol","snapshot":base,"query":"sample"});
    let hits = ok(root, EDIT, symbol.clone());
    assert_eq!(hits["matches"].as_array().unwrap().len(), 1);
    symbol["hint"] = json!({"source_file":"a.rs","source_location":"L2"});
    assert_eq!(ok(root, EDIT, symbol.clone()), hits);
    symbol["hint"]["source_location"] = json!("L4");
    deny(root, EDIT, symbol.clone());
    symbol["hint"] = json!({"source_file":"other.rs","source_location":"L1"});
    deny(root, EDIT, symbol);
}

#[test]
fn navigation_rejects_invalid_queries_and_pins_pages() {
    let dir = fixture();
    let root = dir.path();
    let base = snapshot(root, EDIT);
    for q in ["", "a\nb", &"x".repeat(257)] {
        deny(root, EDIT, json!({"op":"search","snapshot":base,"query":q}));
    }
    for limit in [0, 65] {
        deny(
            root,
            EDIT,
            json!({"op":"symbol","snapshot":base,"query":"sample","limit":limit}),
        );
    }
    let mut request = json!({"op":"references","snapshot":base,"query":"sample","limit":1});
    let first = ok(root, EDIT, request.clone());
    request["cursor"] = first["next"].clone();
    fs::write(root.join("b.rs"), "sample(2);").unwrap();
    deny(root, EDIT, request);
}

fn replacement(path: &str, offset: usize, old: &str, new: &str) -> Value {
    json!({"path":path,"offset":offset,"old":old,"new":new})
}

#[test]
fn patch_search_read_and_apply_two_mib_in_disposable_copy() {
    use sha2::{Digest, Sha256};
    let dir = fixture();
    let root = dir.path();
    let grants = &["--edit", "b.rs", "--edit", "a.rs"];
    let original = format!(
        "{}fn sample() -> i32 {{ 0 }}\r\n// tail",
        "// abcdefghijklmnopqrstuvwxyz\r\n".repeat(68000)
    );
    assert!(original.len() > 2 * 1024 * 1024);
    fs::write(root.join("a.rs"), &original).unwrap();
    let base = snapshot(root, grants);
    let found = ok(
        root,
        grants,
        json!({"op":"symbol","snapshot":base,"query":"sample"}),
    );
    let offset = found["matches"][0]["offset"].as_u64().unwrap() as usize;
    let page = ok(
        root,
        grants,
        json!({"op":"read","snapshot":base,"path":"a.rs","offset":offset,"bytes":24}),
    );
    assert!(
        page["text"]
            .as_str()
            .unwrap()
            .starts_with("sample() -> i32 { 0 }")
    );
    let request = json!({"op":"patch","snapshot":base,"edits":[
        replacement("a.rs",offset,"sample","renamed"),
        replacement("b.rs",0,"sample","renamed"),
        replacement("a.rs",offset+"sample() -> i32 { ".len(),"0","42"),
    ]});
    let preview = ok(root, grants, request);
    assert_eq!(preview["files"].as_array().unwrap().len(), 2);
    let diff = preview["diff"].as_str().unwrap();
    assert!(diff.len() < 2048);
    let copy = tempfile::tempdir().unwrap();
    for name in ["a.rs", "b.rs"] {
        fs::copy(root.join(name), copy.path().join(name)).unwrap();
    }
    let mut git = Command::new("git")
        .args(["apply", "-"])
        .current_dir(copy.path())
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    git.stdin
        .take()
        .unwrap()
        .write_all(diff.as_bytes())
        .unwrap();
    assert!(git.wait().unwrap().success());
    let expected = original
        .replace("sample", "renamed")
        .replace("{ 0 }", "{ 42 }");
    assert_eq!(
        fs::read_to_string(copy.path().join("a.rs")).unwrap(),
        expected
    );
    assert_eq!(
        fs::read_to_string(copy.path().join("b.rs")).unwrap(),
        "renamed();\n"
    );
    assert_eq!(
        preview["files"][0]["sha256"],
        format!("{:x}", Sha256::digest(expected.as_bytes()))
    );
    assert_eq!(snapshot(root, grants), base);
}

#[test]
fn patch_rejects_untrusted_batches_atomically() {
    let dir = fixture();
    let root = dir.path();
    fs::write(root.join("a.rs"), "fn sample() {}\n// ê\n").unwrap();
    let base = snapshot(root, EDIT);
    let good = replacement("a.rs", 3, "sample", "work");
    let request = |edits: Value| json!({"op":"patch","snapshot":base,"edits":edits});
    for bad in [
        replacement("b.rs", 0, "sample", "work"),
        replacement("other.rs", 0, "sample", "work"),
        replacement("a.rs", 4, "ample", "overlap"),
        replacement("a.rs", 0, "fn", "unordered"),
        replacement("a.rs", 9, "bad", "mismatch"),
        replacement("a.rs", 9, "", "ambiguous"),
        replacement("a.rs", usize::MAX, "x", "overflow"),
        replacement("a.rs", 19, "ê", "broken"),
        replacement("a.rs", 9, "()", "\n<<<<<<< PRIVATE"),
        replacement("a.rs", 9, "()", "password=PRIVATE"),
        replacement("a.rs", 9, "()", "\0PRIVATE"),
        replacement("a.rs", 9, "()", "()"),
    ] {
        deny(root, EDIT, request(json!([good, bad])));
    }
    deny(root, EDIT, request(json!([])));
    deny(root, EDIT, request(json!(vec![good.clone(); 129])));
    assert_eq!(snapshot(root, EDIT), base);
    fs::write(root.join("a.rs"), "fn sample() { changed() }").unwrap();
    deny(root, EDIT, request(json!([good])));
}

#[test]
fn patch_compact_form_for_a_two_mib_line() {
    let dir = fixture();
    let root = dir.path();
    let n = 2 * 1024 * 1024;
    fs::write(root.join("a.rs"), "a".repeat(n)).unwrap();
    let base = snapshot(root, EDIT);
    let edit = replacement("a.rs", n - 1, "a", "b");
    let mut req = json!({"op":"patch","snapshot":base,"edits":[edit]});
    deny(root, EDIT, req.clone());
    req["format"] = json!("edits");
    let result = ok(root, EDIT, req.clone());
    assert_eq!(result["edits"], req["edits"]);
    assert!(result.get("diff").is_none());
    assert_eq!(result["files"][0]["bytes"], n);
    assert!(result.to_string().len() < 1024);
    assert_eq!(snapshot(root, EDIT), base);
}

#[test]
fn ranges_enforce_grant_counts_and_bind_project_identity() {
    let dir = fixture();
    let root = dir.path();
    let other = fixture();
    let base = snapshot(root, EDIT);
    assert_eq!(snapshot(root, &["--read", "b.rs", "--edit", "a.rs"]), base);
    deny(
        other.path(),
        EDIT,
        json!({"op":"read","snapshot":base,"offset":0,"bytes":5,"path":"a.rs"}),
    );
    let files: Vec<_> = (0..33).map(|i| format!("file{i}.rs")).collect();
    for file in &files {
        fs::write(root.join(file), "line").unwrap();
    }
    for (flag, count) in [("--edit", 12), ("--read", 32)] {
        let grants: Vec<_> = files.iter().flat_map(|f| [flag, f.as_str()]).collect();
        snapshot(root, &grants[..count * 2]);
        deny(root, &grants[..(count + 1) * 2], json!({"op":"list"}));
    }
}

#[test]
fn ranges_snapshot_and_patch_candidate_size_boundaries() {
    let dir = fixture();
    let root = dir.path();
    let large = "x".repeat(4 * 1024 * 1024);
    for name in ["a.rs", "b.rs", "c.rs", "d.rs"] {
        fs::write(root.join(name), &large).unwrap();
    }
    let grants = &[
        "--edit", "a.rs", "--read", "b.rs", "--read", "c.rs", "--read", "d.rs", "--edit", "e.rs",
    ];
    fs::write(root.join("e.rs"), "a").unwrap();
    deny(root, grants, json!({"op":"list"}));
    fs::write(root.join("d.rs"), &large[1..]).unwrap();
    let base = snapshot(root, grants);
    for path in ["a.rs", "e.rs"] {
        let old = if path == "a.rs" { "x" } else { "a" };
        deny(
            root,
            grants,
            json!({"op":"patch","format":"edits","snapshot":base,"edits":[replacement(path,0,old,"ab")]}),
        );
    }
}
