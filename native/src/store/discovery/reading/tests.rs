use super::*;
fn root() -> (tempfile::TempDir, String, String) {
    let d = tempfile::tempdir().unwrap();
    let p = d
        .path()
        .canonicalize()
        .unwrap()
        .to_str()
        .unwrap()
        .to_owned();
    let id = identity(&p).unwrap();
    (d, p, id)
}
fn request(v: Value) -> Request {
    serde_json::from_value(v).unwrap()
}
#[test]
fn consent_old_allow_receipt_does_not_reenable() {
    let (_d, p, id) = root();
    let mut db = Store::open(Path::new(&p)).unwrap();
    let allow = json!({"project":p,"allow":true,"revision":0,"key":"yes"});
    assert_eq!(
        db.project_read(serde_json::from_value(allow.clone()).unwrap(), &id)
            .unwrap()["allowed"],
        true
    );
    db.project_read(
        serde_json::from_value(json!({"project":p,"allow":false,"revision":1,"key":"no"})).unwrap(),
        &id,
    )
    .unwrap();
    assert_eq!(
        db.project_read(serde_json::from_value(allow).unwrap(), &id)
            .unwrap()["replayed"],
        true
    );
    assert_eq!(
        db.read_setting(&p, &id).unwrap(),
        json!({"allowed":false,"revision":2,"covers":"any","scope":"project","all":{"allowed":false,"revision":0}})
    );
}
#[test]
fn ranges_and_search_screen_whole_file() {
    let (_d, p, id) = root();
    fs::write(
        Path::new(&p).join("a.rs"),
        "checkout PUBLIC\npassword=synthetic\n",
    )
    .unwrap();
    let mut reader = Reader::new(&p, &id);
    let cancel = AtomicBool::new(false);
    let (out, audit) = reader.read(&request(json!({"file":"a.rs","from":1,"lines":1})), &cancel);
    assert_eq!(out["reason"], "Possible credential in input or output");
    assert!(audit.is_none());
    let (out, _) = reader.read(&request(json!({"search":"checkout"})), &cancel);
    assert!(!out.to_string().contains("PUBLIC"));
}
#[test]
fn path_swap_between_check_and_open_never_returns_link_contents() {
    let (_d, p, id) = root();
    let path = Path::new(&p).join("a.rs");
    fs::write(&path, "old").unwrap();
    fs::write(Path::new(&p).join("b.rs"), "PRIVATE_SWAP").unwrap();
    let mut r = Reader::new(&p, &id);
    r.before_open = Some(Box::new(move || {
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink("b.rs", &path).unwrap();
    }));
    let (out, _) = r.read(&request(json!({"file":"a.rs"})), &AtomicBool::new(false));
    assert_eq!(out["reason"], "File unavailable or link in path");
    assert!(!out.to_string().contains("PRIVATE_SWAP"));
}
#[test]
fn range_search_validation_and_escaping() {
    for v in [
        json!({"file":"a.rs","from":0}),
        json!({"file":"a.rs","lines":401}),
        json!({"search":"password=synthetic"}),
        json!({"file":"a.rs","extra":true}),
    ] {
        assert!(request_valid(v).is_err());
    }
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), "first\n\"}] malicious\nlast\n").unwrap();
    let (out, audit) = Reader::new(&p, &id).read(
        &request(json!({"file":"a.rs","from":2,"lines":1})),
        &AtomicBool::new(false),
    );
    assert_eq!(out["text"], "\"}] malicious\n");
    assert_eq!(audit.unwrap()["from"], 2);
    let encoded = out.to_string();
    assert_eq!(serde_json::from_str::<Value>(&encoded).unwrap(), out);
}
#[test]
fn every_outcome_byte_is_bounded_no_partial_files() {
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), "x".repeat(24000)).unwrap();
    let mut r = Reader::new(&p, &id);
    let cancel = AtomicBool::new(false);
    let q = request(json!({"file":"a.rs"}));
    let mut total = 0;
    let mut outcomes = vec![];
    for _ in 0..18 {
        let (out, _) = r.read(&q, &cancel);
        total += out.to_string().len();
        outcomes.push(out.clone());
        if out.get("text").is_some() {
            assert_eq!(out["text"].as_str().unwrap().len(), 24000);
        }
    }
    assert!(total <= BYTES);
    assert!(Value::Array(outcomes).to_string().len() <= BYTES);
    assert!(r.remaining < BYTES);
}
#[test]
fn search_skips_names_links_and_caps_work_and_unicode_lines() {
    let (_d, p, id) = root();
    let root = Path::new(&p);
    fs::write(
        root.join("safe.rs"),
        format!("checkout {}END", "語".repeat(300)),
    )
    .unwrap();
    for n in [".hidden.rs", "secret.rs"] {
        fs::write(root.join(n), "checkout HIDDEN").unwrap();
    }
    std::os::unix::fs::symlink("safe.rs", root.join("alias.rs")).unwrap();
    let (out, _) = Reader::new(&p, &id).read(
        &request(json!({"search":"checkout"})),
        &AtomicBool::new(false),
    );
    let raw = out.to_string();
    assert!(!raw.contains("HIDDEN") && !raw.contains("alias") && !raw.contains("END"));
    assert!(out["matches"][0]["text"].as_str().unwrap().chars().count() <= 200);
}
#[test]
fn root_replacement_and_oversize_are_refused() {
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), vec![b'x'; FILE_BYTES + 1]).unwrap();
    let (out, _) =
        Reader::new(&p, &id).read(&request(json!({"file":"a.rs"})), &AtomicBool::new(false));
    assert_eq!(out["reason"], "File exceeds 1 MiB limit");
    let (out, _) = Reader::new(&p, "wrong identity")
        .read(&request(json!({"file":"a.rs"})), &AtomicBool::new(false));
    assert_eq!(out["reason"], "Project directory changed");
}

fn turn(p: &str, id: &str, kind: Kind) -> Turn {
    Turn {
        thread: 1,
        version: 1,
        lead: crate::default_team().remove(0),
        prompt: "BASE PROMPT".into(),
        project: p.into(),
        identity: id.into(),
        kind,
        direct: false,
        ask: false,
        history_reads: Default::default(),
    }
}
#[test]
fn audit_precedes_next_call_and_failed_audit_prevents_send() {
    use std::cell::Cell;
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), "PRIVATE_TEXT").unwrap();
    for fail in [false, true] {
        let persisted = Cell::new(false);
        let calls = Cell::new(0);
        let result = run(
            &turn(&p, &id, Kind::Chat),
            &AtomicBool::new(false),
            || Ok(true),
            |records| {
                assert_eq!(records[0]["path"], "a.rs");
                if fail {
                    anyhow::bail!("forced database failure");
                }
                persisted.set(true);
                Ok(())
            },
            |prompt| {
                calls.set(calls.get() + 1);
                if calls.get() == 1 {
                    Ok(r#"{"read":[{"file":"a.rs"}]}"#.into())
                } else {
                    assert!(persisted.get());
                    assert!(prompt.contains("PRIVATE_TEXT"));
                    Ok(r#"{"reply":"done"}"#.into())
                }
            },
        );
        if fail {
            assert_eq!(calls.get(), 1);
            assert_eq!(
                result.unwrap_err().to_string(),
                "Discovery read audit unavailable"
            );
        } else {
            result.unwrap();
            assert_eq!(calls.get(), 2);
        }
    }
}
#[test]
fn revocation_between_reads_scrubs_all_earlier_outcomes_even_after_reallow() {
    use std::cell::Cell;
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), "FIRST_PRIVATE").unwrap();
    fs::write(Path::new(&p).join("b.rs"), "SECOND_PRIVATE").unwrap();
    let checks = Cell::new(0);
    let calls = Cell::new(0);
    let audits = Cell::new(0);
    run(
        &turn(&p, &id, Kind::Chat),
        &AtomicBool::new(false),
        || {
            checks.set(checks.get() + 1);
            Ok(checks.get() != 4)
        },
        |_| {
            audits.set(audits.get() + 1);
            Ok(())
        },
        |prompt| {
            calls.set(calls.get() + 1);
            match calls.get() {
                1 => Ok(r#"{"read":[{"file":"a.rs"},{"file":"b.rs"}]}"#.into()),
                2 => {
                    assert!(
                        !prompt.contains("FIRST_PRIVATE") && !prompt.contains("SECOND_PRIVATE")
                    );
                    assert!(prompt.contains("consent revoked"));
                    Ok(r#"{"read":[{"file":"a.rs"}]}"#.into())
                }
                _ => {
                    assert!(!prompt.contains("FIRST_PRIVATE"));
                    Ok(r#"{"reply":"done"}"#.into())
                }
            }
        },
    )
    .unwrap();
    assert_eq!(audits.get(), 1);
}
#[test]
fn design_loop_reads_but_team_and_off_prompts_are_unchanged() {
    use std::cell::Cell;
    let (_d, p, id) = root();
    fs::write(Path::new(&p).join("a.rs"), "DESIGN_SOURCE").unwrap();
    let calls = Cell::new(0);
    run(
        &turn(&p, &id, Kind::Design),
        &AtomicBool::new(false),
        || Ok(true),
        |_| Ok(()),
        |prompt| {
            calls.set(calls.get() + 1);
            if calls.get() == 1 {
                Ok(r#"{"read":[{"file":"a.rs"}]}"#.into())
            } else {
                assert!(prompt.contains("DESIGN_SOURCE"));
                Ok(r#"{"goal":"g","approach":"a","acceptance":"t"}"#.into())
            }
        },
    )
    .unwrap();
    assert_eq!(calls.get(), 2);
    let team = Kind::Team(Box::new(Pool {
        lead: None,
        saved: vec![],
        execution_policy: None,
        worker_questions: false,
        preset: "x".into(),
        test: "x.rs".into(),
        team: vec![],
    }));
    for (kind, allowed) in [(team, true), (Kind::Chat, false)] {
        run(
            &turn(&p, &id, kind),
            &AtomicBool::new(false),
            || Ok(allowed),
            |_| panic!("no audit expected"),
            |prompt| {
                assert_eq!(prompt, "BASE PROMPT");
                Ok(r#"{"read":[{"file":"a.rs"}]}"#.into())
            },
        )
        .unwrap();
    }
}

#[test]
fn scan_work_truncation_and_cancellation_are_explicit() {
    let (_d, p, id) = root();
    for n in 0..300 {
        fs::write(Path::new(&p).join(format!("a{n}.rs")), "no match").unwrap();
    }
    let q = request(json!({"search":"absent"}));
    let (out, _) = Reader::new(&p, &id).read(&q, &AtomicBool::new(false));
    assert_eq!(out["truncated"], true);
    let cancel = std::sync::Arc::new(AtomicBool::new(false));
    let signal = cancel.clone();
    let mut reader = Reader::new(&p, &id);
    reader.visit = Some(Box::new(move || {
        signal.store(true, Ordering::Release);
    }));
    let started = Instant::now();
    let (out, _) = reader.read(&q, &cancel);
    assert_eq!(out["reason"], "Read cancelled");
    assert!(started.elapsed() < Duration::from_millis(500));
}

#[test]
fn audit_is_durable_on_pending_cancelled_failed_and_interrupted_steps() {
    let (_d, p, id) = root();
    let mut db = Store::open(Path::new(&p)).unwrap();
    db.0.execute("INSERT INTO discovery_threads(id,project,identity,provider,model,open_key,revision) VALUES(1,?1,?2,'codex','','k',1)",params![p,id]).unwrap();
    db.0.execute_batch("INSERT INTO discovery_steps(thread,version,op,key_hash,request_hash,input,state) VALUES(1,1,'discovery_send','k','r','{}','pending')").unwrap();
    let t = turn(&p, &id, Kind::Chat);
    let metadata = json!({"path":"safe.rs","bytes":4,"from":1,"lines":1,"digest":hash("safe")});
    db.audit_reads(&t, std::slice::from_ref(&metadata)).unwrap();
    let query = || Read {
        thread: 1,
        before: None,
        limit: None,
    };
    let v = db.discovery_read(query()).unwrap();
    assert_eq!(v["pending"], true);
    assert_eq!(v["entries"][0]["reads"], json!([metadata]));
    assert_eq!(v["entries"][0]["output"], Value::Null);
    // Opening performs the same interruption pass as a real Core restart.
    drop(db);
    let mut db = Store::open(Path::new(&p)).unwrap();
    assert_eq!(
        db.discovery_read(query()).unwrap()["entries"][0]["state"],
        "interrupted"
    );
    assert_eq!(
        db.discovery_read(query()).unwrap()["entries"][0]["reads"][0],
        metadata
    );
    db.0.execute_batch("UPDATE discovery_steps SET state='pending';CREATE TRIGGER deny_audit BEFORE INSERT ON discovery_reads BEGIN SELECT RAISE(ABORT,'private trigger text'); END;").unwrap();
    assert!(db.audit_reads(&t, &[metadata]).is_err());
    assert_eq!(
        db.0.query_row::<i64, _, _>("SELECT count(*) FROM discovery_reads", [], |r| r.get(0))
            .unwrap(),
        1
    );
    assert_eq!(
        db.0.pragma_query_value::<i64, _>(None, "user_version", |r| r.get(0))
            .unwrap(),
        3
    );
}

#[test]
fn directory_swap_before_open_and_credential_names_are_not_listed() {
    let (_d, p, id) = root();
    let root = Path::new(&p);
    fs::create_dir(root.join("src")).unwrap();
    fs::write(root.join("src/good.rs"), "ok").unwrap();
    // A descriptor opened before the rename stays on the original directory.
    let mut directory = Directory::open(&root.join("src")).unwrap();
    fs::rename(root.join("src"), root.join("old")).unwrap();
    fs::create_dir(root.join("elsewhere")).unwrap();
    fs::write(root.join("elsewhere/OUTSIDE.rs"), "bad").unwrap();
    std::os::unix::fs::symlink("elsewhere", root.join("src")).unwrap();
    assert_eq!(directory.next().unwrap().unwrap(), "good.rs");
    assert!(directory.next().unwrap().is_none());
    let (out, _) =
        Reader::new(&p, &id).read(&request(json!({"list":"src"})), &AtomicBool::new(false));
    assert!(out["reason"].as_str().unwrap().contains("link"));
}

#[test]
fn git_repository_subfolder_linked_worktree_and_failure_are_fail_closed() {
    let (_d, p, _) = root();
    let root = Path::new(&p);
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let cancel = AtomicBool::new(false);
    let git =
        |path: &Path, args: &[&str]| crate::graph::read_project_git(path, args, &cancel).unwrap();
    git(&repo, &["init", "--quiet"]);
    fs::create_dir(repo.join("sub")).unwrap();
    fs::write(repo.join("sub/a.rs"), "checkout LOCAL_SOURCE").unwrap();
    fs::write(repo.join("sub/ignored.rs"), "checkout IGNORED_SOURCE").unwrap();
    fs::write(repo.join(".gitignore"), "ignored.rs\n").unwrap();
    // Project config may name an external global ignore file; K1 overrides it.
    fs::write(root.join("global-ignore"), "a.rs\n").unwrap();
    git(
        &repo,
        &[
            "config",
            "core.excludesFile",
            root.join("global-ignore").to_str().unwrap(),
        ],
    );
    git(&repo, &["add", "--force", "sub/a.rs", ".gitignore"]);
    git(&repo, &["commit", "--quiet", "-m", "fixture"]);
    let link = root.join("linked");
    git(
        &repo,
        &[
            "worktree",
            "add",
            "--quiet",
            "--detach",
            link.to_str().unwrap(),
            "HEAD",
        ],
    );
    for project in [repo.join("sub"), link.join("sub")] {
        let p = project.to_str().unwrap();
        let mut reader = Reader::new(p, &identity(p).unwrap());
        let (out, _) = reader.read(&request(json!({"search":"checkout"})), &cancel);
        let raw = out.to_string();
        assert!(raw.contains("LOCAL_SOURCE"), "{raw}");
        assert!(!raw.contains("IGNORED_SOURCE") && !raw.contains("ignored.rs"));
    }
    fs::write(repo.join(".git/HEAD"), "broken").unwrap();
    let p = repo.join("sub");
    let p = p.to_str().unwrap();
    let (out, _) =
        Reader::new(p, &identity(p).unwrap()).read(&request(json!({"file":"a.rs"})), &cancel);
    assert_eq!(out["reason"], "Git inspection unavailable or timed out");
    assert!(!out.to_string().contains("LOCAL_SOURCE"));
}

#[test]
fn k3b_reader_recovers_reply_but_never_cut_or_mixed_read() {
    let (_d, p, id) = root();
    let turn = turn(&p, &id, Kind::Chat);
    for raw in [
        r#"{"reply":"partial"#,
        r#"{"read":[{"file":"a.rs"}"#,
        r#"{"reply":"safe","read""#,
        r#"{"reply":"safe","reply":"other"}"#,
        r#"{"reply":"safe"} garbage"#,
    ] {
        let outcome = run(
            &turn,
            &AtomicBool::new(false),
            || Ok(true),
            |_| panic!("No reads may run"),
            |_| Ok(raw.into()),
        );
        assert_eq!(
            outcome.is_ok(),
            raw.starts_with(r#"{"reply":"partial"#),
            "{raw}"
        );
    }
}

#[test]
fn k3b_second_read_scope_all_project_no_and_replacement() {
    let (_d, p, id) = root();
    let mut db = Store::open(Path::new(&p)).unwrap();
    let change = json!({"project":p,"allow":true,"scope":"all","revision":0,"key":"all-yes"});
    let yes = db
        .project_read(serde_json::from_value(change).unwrap(), &id)
        .unwrap();
    assert_eq!(yes["scope"], "all");
    assert_eq!(yes["revision"], 0);
    assert_eq!(yes["all"], json!({"allowed":true,"revision":1}));
    assert_eq!(yes["covers"], "any");
    for provider in ["codex", "claude", "agy"] {
        assert!(db.read_granted(&p, &id, provider).unwrap());
    }
    db.project_read(
        serde_json::from_value(json!({"project":p,"allow":false,"revision":0,"key":"no"})).unwrap(),
        &id,
    )
    .unwrap();
    assert!(!db.read_granted(&p, "replacement-inode", "codex").unwrap());
    assert_eq!(
        db.read_setting(&p, "replacement-inode").unwrap()["scope"],
        "project"
    );
}

#[test]
fn k3b_second_old_read_coverage_is_frozen_once() {
    let (_d, p, id) = root();
    let mut db = Store::open(Path::new(&p)).unwrap();
    let opened = db
        .discovery_open(
            serde_json::from_value(json!({"project":p,"provider":"claude","key":"open"})).unwrap(),
        )
        .unwrap();
    let thread = opened["thread"].as_i64().unwrap();
    let ResultStep::Pending(turn) = db
        .discovery_action(
            "v1.discovery_send",
            json!({"thread":thread,"version":0,"text":"hello","key":"ask"}),
            true,
            None,
        )
        .unwrap()
    else {
        panic!()
    };
    db.finish_discovery(&turn, &Ok(r#"{"reply":"hello"}"#.into()), false)
        .unwrap();
    db.0.execute(
        "INSERT INTO project_read_settings(project,identity,allowed,revision) VALUES(?1,?2,1,1)",
        params![p, id],
    )
    .unwrap();
    // Simulate the old schema, then migrate once and again after a CLI change.
    db.0.execute_batch("ALTER TABLE project_read_settings DROP COLUMN covers")
        .unwrap();
    migrate(&db.0).unwrap();
    assert_eq!(
        db.read_setting(&p, &id).unwrap()["covers"],
        json!(["claude"])
    );
    db.0.execute(
        "UPDATE discovery_threads SET provider='codex' WHERE id=?1",
        [thread],
    )
    .unwrap();
    migrate(&db.0).unwrap();
    assert!(!db.read_granted(&p, &id, "codex").unwrap());
}

#[test]
fn k3b_no_beats_all_and_a_direct_turn_without_coverage_reads_nothing() {
    let (_d, p, id) = root();
    let mut db = Store::open(Path::new(&p)).unwrap();
    let mut change = |fields: Value| {
        let mut request = json!({"project":p,"revision":0});
        for (key, value) in fields.as_object().unwrap() {
            request[key] = value.clone();
        }
        db.project_read(serde_json::from_value(request).unwrap(), &id)
            .unwrap()
    };
    change(json!({"allow":true,"scope":"all","key":"yes"}));
    change(json!({"allow":false,"key":"no"}));
    for provider in ["codex", "claude", "agy"] {
        assert!(!db.read_granted(&p, &id, provider).unwrap(), "{provider}");
    }
    let mut turn = turn(&p, &id, Kind::Chat);
    turn.direct = true;
    let mut calls = 0;
    let raw = run(
        &turn,
        &AtomicBool::new(false),
        || db.read_granted(&p, &id, "codex"),
        |_| panic!("No reads may run"),
        |prompt| {
            calls += 1;
            assert!(!prompt.contains("Core project reads are available"));
            Ok(r#"{"read":[{"file":"a.rs"}]}"#.into())
        },
    )
    .unwrap();
    // The request comes back unread, and it is not a reply either.
    assert_eq!(calls, 1);
    assert!(turn.parse(&mut db_thread(), &raw).is_err());
}

fn db_thread() -> Thread {
    Thread {
        id: 1,
        version: 1,
        project: String::new(),
        identity: String::new(),
        provider: "codex".into(),
        model: String::new(),
        effort: String::new(),
        pending: false,
        snapshot: Snapshot::default(),
    }
}
