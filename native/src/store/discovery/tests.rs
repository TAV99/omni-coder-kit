use super::*;

fn thread() -> Thread {
    Thread {
        id: 1,
        version: 1,
        project: String::new(),
        identity: String::new(),
        provider: "claude".into(),
        model: String::new(),
        effort: String::new(),
        pending: false,
        snapshot: Snapshot::default(),
    }
}
fn turn() -> Turn {
    Turn {
        thread: 1,
        version: 1,
        lead: crate::default_team().remove(0),
        prompt: String::new(),
        project: String::new(),
        identity: String::new(),
        kind: Kind::Chat,
        direct: false,
        ask: false,
        history_reads: Default::default(),
    }
}
#[test]
fn k3b_long_reply_sizes_and_utf8() {
    for unit in ["a", "Tiếng Việt 😀 "] {
        for kib in [8, 9, 100, 200] {
            let text = unit.repeat(kib * 1024 / unit.len());
            let result = turn()
                .parse(&mut thread(), &json!({"reply":text}).to_string())
                .unwrap();
            let kept = result["reply"].as_str().unwrap();
            assert_eq!(
                kept,
                &text[..text.floor_char_boundary(131072.min(text.len()))]
            );
            assert_eq!(result["cut"] == true, text.len() > 131072);
        }
    }
}
#[test]
fn k3b_partial_reply_every_byte_and_strict_envelopes() {
    let raw = r#"{"reply":"Xin chào \uD83D\uDE80", "questions":null}"#;
    for cut in 0..raw.len() {
        if !raw.is_char_boundary(cut) {
            continue;
        }
        if cut <= 10 {
            assert!(turn().parse(&mut thread(), &raw[..cut]).is_err());
            continue;
        }
        let out = turn().parse(&mut thread(), &raw[..cut]).unwrap();
        assert!("Xin chào 🚀".starts_with(out["reply"].as_str().unwrap()));
        assert_eq!(out["partial"], true);
    }
    for raw in [
        r#"{"read":[{"file":"a"}"#,
        r#"{"reply":"safe","read":["#,
        r#"{"reply":"safe","reply":"other"}"#,
        r#"{"reply":"safe"} garbage"#,
        r#"{"goal":"draft""#,
        r#"{"reply":"safe" "read":[{"file":"a.rs"}]"#,
        r#"{"reply":"safe","questions":[{"label":"password=secret"}"#,
    ] {
        assert!(turn().parse(&mut thread(), raw).is_err(), "{raw}");
    }
}
#[test]
fn sec2_mask_assignment_blocks() {
    let out = turn()
        .parse(
            &mut thread(),
            &json!({"reply":"password=\nhunter2"}).to_string(),
        )
        .unwrap();
    assert_eq!(out["masked"], 1);
    assert!(!out.to_string().contains("hunter2"));
    for line in [
        "password=hunter2",
        "api_key=synthetic",
        "client_secret: \"abc1234567890123456789\"",
    ] {
        let out = turn()
            .parse(
                &mut thread(),
                &json!({"reply":format!("Before\n{line}\nThen run it.")}).to_string(),
            )
            .unwrap();
        assert_eq!(out["reply"], "[Omni: block hidden, possible credential]");
        assert_eq!(out["masked"], 1);
    }
    for line in [
        "Authorization: Bearer synthetic",
        "api_key=ghp_abc12345678901234567890123456789012345",
    ] {
        assert!(
            turn()
                .parse(&mut thread(), &json!({"reply":line}).to_string())
                .is_err()
        );
    }
}

fn database() -> (tempfile::TempDir, Store, i64) {
    let dir = tempfile::tempdir().unwrap();
    let db = Store::open(dir.path()).unwrap();
    migrate(&db.0).unwrap();
    let p = dir.path().canonicalize().unwrap();
    let opened = db
        .discovery_open(
            serde_json::from_value(json!({"project":p,"provider":"claude","key":"open"})).unwrap(),
        )
        .unwrap();
    (dir, db, opened["thread"].as_i64().unwrap())
}
fn action(
    db: &mut Store,
    id: i64,
    version: i64,
    op: &str,
    mut fields: Value,
) -> Result<ResultStep> {
    fields["thread"] = json!(id);
    fields["version"] = json!(version);
    fields["key"] = json!(format!("step-{version}"));
    db.discovery_action(op, fields, true, None)
}
fn settle(db: &mut Store, id: i64, v: i64, raw: &str) {
    let ResultStep::Pending(turn) =
        action(db, id, v, "v1.discovery_send", json!({"text":"hello"})).unwrap()
    else {
        panic!()
    };
    db.finish_discovery(&turn, &Ok(raw.into()), false).unwrap();
}
#[test]
fn k3b_encoded_paging_controls_and_reads() {
    let (_dir, mut db, id) = database();
    for v in 0..10 {
        settle(
            &mut db,
            id,
            v,
            &json!({"reply":"\u{0001}".repeat(131072)}).to_string(),
        );
    }
    let mut before = None;
    let mut seen = Vec::new();
    loop {
        let page = db
            .discovery_read(Read {
                thread: id,
                before,
                limit: Some(10),
            })
            .unwrap();
        assert!(page.to_string().len() < 4 * 1024 * 1024);
        assert!(page["entries"].to_string().len() <= 2 * 1024 * 1024);
        let entries = page["entries"].as_array().unwrap();
        assert!(
            entries
                .windows(2)
                .all(|w| w[0]["version"].as_i64() < w[1]["version"].as_i64())
        );
        seen.extend(entries.iter().map(|e| e["version"].as_i64().unwrap()));
        before = page["next_before"].as_i64();
        if before.is_none() {
            break;
        }
    }
    seen.sort();
    assert_eq!(seen, (1..=10).collect::<Vec<_>>());
}

#[test]
fn k3b_direct_prompt_and_surviving_draft() {
    let (_dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.design_edit",
        json!({"design":{"goal":"goal","approach":"approach","acceptance":"criteria"}}),
    )
    .unwrap();
    let t = db.discovery_thread(id).unwrap();
    action(
        &mut db,
        id,
        2,
        "v1.design_decide",
        json!({"digest":t.snapshot.design.unwrap().digest,"decision":"approve"}),
    )
    .unwrap();
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        3,
        "v1.discovery_send",
        json!({"mode":"direct","text":"Explain this"}),
    )
    .unwrap() else {
        panic!()
    };
    let instruction = turn.prompt.lines().nth(1).unwrap();
    assert!(!instruction.contains("design") && !instruction.contains("acceptance"));
    assert!(db.discovery_thread(id).unwrap().snapshot.design.is_some());
    assert!(!db.discovery_thread(id).unwrap().snapshot.approved);
    db.finish_discovery(&turn, &Ok("Plain direct answer".into()), false)
        .unwrap();
    assert!(db.discovery_thread(id).unwrap().snapshot.design.is_some());
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        4,
        "v1.discovery_send",
        json!({"text":"legacy"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(turn.prompt.contains("Discuss goals and design"));
    assert!(db.discovery_thread(id).unwrap().snapshot.design.is_none());
}
#[test]
fn k3b_lead_adoption_replay_cancel_failure_and_migration() {
    let (_dir, mut db, id) = database();
    for (v, provider) in [(0, "codex"), (1, "agy"), (2, "claude")] {
        let fields = json!({"text":"hello","lead":{"provider":provider,"model":"","effort":""}});
        let ResultStep::Pending(turn) =
            action(&mut db, id, v, "v1.discovery_send", fields.clone()).unwrap()
        else {
            panic!()
        };
        assert_eq!(turn.lead.provider, provider);
        assert_ne!(db.discovery_thread(id).unwrap().provider, provider);
        if v > 0 {
            assert!(turn.prompt.contains("hello"));
        }
        db.finish_discovery(&turn, &Ok(r#"{"reply":"hello"}"#.into()), false)
            .unwrap();
        assert_eq!(db.discovery_thread(id).unwrap().provider, provider);
        assert!(matches!(
            action(&mut db, id, v, "v1.discovery_send", fields),
            Ok(ResultStep::Receipt(_))
        ));
    }
    for (v, cancel) in [(3, false), (4, true)] {
        let ResultStep::Pending(turn) = action(
            &mut db,
            id,
            v,
            "v1.discovery_send",
            json!({"text":"hello","lead":{"provider":"codex"}}),
        )
        .unwrap() else {
            panic!()
        };
        db.finish_discovery(&turn, &Err(anyhow::anyhow!("fixture failure")), cancel)
            .unwrap();
        assert_eq!(db.discovery_thread(id).unwrap().provider, "claude");
    }
    migrate(&db.0).unwrap();
    migrate(&db.0).unwrap();
    let page = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(page["entries"][0]["lead"]["provider"], "codex");
    assert_eq!(page["entries"][1]["lead"]["provider"], "agy");
}

#[test]
fn k3b_open_replay_after_adoption_and_old_database_backfill() {
    let (dir, mut db, id) = database();
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        0,
        "v1.discovery_send",
        json!({"text":"hello","lead":{"provider":"codex"}}),
    )
    .unwrap() else {
        panic!()
    };
    db.finish_discovery(&turn, &Ok(r#"{"reply":"hello"}"#.into()), false)
        .unwrap();
    assert_eq!(db.discovery_open(serde_json::from_value(json!({"project":dir.path().canonicalize().unwrap(),"provider":"claude","key":"open"})).unwrap()).unwrap()["replayed"],true);
    db.0.execute_batch("ALTER TABLE discovery_steps DROP COLUMN lead")
        .unwrap();
    migrate(&db.0).unwrap();
    migrate(&db.0).unwrap();
    assert_eq!(
        db.discovery_read(Read {
            thread: id,
            before: None,
            limit: None
        })
        .unwrap()["entries"][0]["lead"]["provider"],
        "codex"
    );
}

#[test]
fn k3b_masks_never_persist_source_or_failed_reply() {
    let (dir, mut db, id) = database();
    for (v, raw) in [
        (
            0,
            r#"{"reply":"Before\npassword=K3B_PRIVATE_VALUE_4711\nThen run it."}"#,
        ),
        (
            1,
            r#"{"reply":"Authorization: Bearer K3B_PRIVATE_VALUE_4711"}"#,
        ),
    ] {
        settle(&mut db, id, v, raw);
        let page = db
            .discovery_read(Read {
                thread: id,
                before: None,
                limit: None,
            })
            .unwrap();
        assert!(!page.to_string().contains("K3B_PRIVATE_VALUE_4711"));
    }
    let page = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(page["entries"][0]["output"]["masked"], 1);
    assert_eq!(page["entries"][1]["output"]["reason"], "credential_refused");
    for file in std::fs::read_dir(dir.path()).unwrap() {
        let path = file.unwrap().path();
        if path.is_file() {
            let bytes = std::fs::read(path).unwrap();
            assert!(
                !bytes
                    .windows(b"K3B_PRIVATE_VALUE_4711".len())
                    .any(|w| w == b"K3B_PRIVATE_VALUE_4711")
            );
        }
    }
}

#[test]
fn k3b_interrupted_new_cli_and_design_change_adopt_only_on_success() {
    let (_dir, mut db, id) = database();
    let ResultStep::Pending(_) = action(
        &mut db,
        id,
        0,
        "v1.discovery_send",
        json!({"text":"hello","lead":{"provider":"codex"}}),
    )
    .unwrap() else {
        panic!()
    };
    migrate(&db.0).unwrap();
    assert_eq!(db.discovery_thread(id).unwrap().provider, "claude");
    settle(&mut db, id, 1, r#"{"reply":"hello"}"#);
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        2,
        "v1.design_propose",
        json!({"lead":{"provider":"agy"}}),
    )
    .unwrap() else {
        panic!()
    };
    assert_eq!(turn.lead.provider, "agy");
    db.finish_discovery(
        &turn,
        &Ok(r#"{"goal":"Goal","approach":"Approach","acceptance":"Criteria"}"#.into()),
        false,
    )
    .unwrap();
    assert_eq!(db.discovery_thread(id).unwrap().provider, "agy");
}

#[test]
fn k3b_bad_escape_keeps_only_decoded_prefix_and_never_a_read() {
    let out = turn()
        .parse(&mut thread(), r#"{"reply":"Decoded prefix\q discarded"}"#)
        .unwrap();
    assert_eq!(out["reply"], "Decoded prefix");
    assert_eq!(out["partial"], true);
    for raw in [
        r#"{"reply":"Decoded prefix\q","read":[{"file":"a.rs"}]}"#,
        r#"{"reply":"Decoded prefix\q","reply":"duplicate"}"#,
        r#"{"reply":"Decoded prefix\q"} trailing"#,
    ] {
        assert!(turn().parse(&mut thread(), raw).is_err());
    }
}

// Reuse the full streaming credential matrix at the durable settlement boundary.
pub(crate) fn assert_credential_storage(sample: &str, secret: &str) {
    let (dir, mut db, id) = database();
    settle(&mut db, id, 0, &json!({"reply":sample}).to_string());
    let page = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    let entry = &page["entries"][0];
    if entry["state"] == "done" {
        assert!(entry["output"]["masked"].as_u64().unwrap() > 0);
        check_text(entry["output"]["reply"].as_str().unwrap()).unwrap();
    } else {
        assert_eq!(entry["output"]["reason"], "credential_refused");
    }
    if secret.len() >= 6 {
        assert!(!page.to_string().contains(secret));
        for file in std::fs::read_dir(dir.path()).unwrap() {
            let path = file.unwrap().path();
            if path.is_file() {
                let bytes = std::fs::read(path).unwrap();
                assert!(!bytes.windows(secret.len()).any(|w| w == secret.as_bytes()));
            }
        }
    }
}

#[test]
fn k3b_review_direct_plain_links_and_exact_fences() {
    let mut t = turn();
    t.direct = true;
    for plain in [
        "Complete plain reply",
        "[a link](https://example.invalid)",
        "before\n```json\n{\"reply\":\"inside\"}\n```",
        "```\nnot JSON\n```",
    ] {
        let output = t.parse(&mut thread(), plain).unwrap();
        assert_eq!(output["reply"], plain);
        assert!(output.get("partial").is_none());
    }
    for raw in [
        "```json\n{\"reply\":\"inside\"}\n```",
        "```\n{\"reply\":\"inside\"}\n```",
    ] {
        assert_eq!(t.parse(&mut thread(), raw).unwrap()["reply"], "inside");
    }
    for raw in [
        "```json\n{\"read\":[]}\n```",
        "```json\n{\"reply\":\"a\",\"reply\":\"b\"}\n```",
    ] {
        assert!(t.parse(&mut thread(), raw).is_err());
    }
}

#[test]
fn k3b_review_code_assignment_masking() {
    for line in [
        "const password = req.body.password;",
        "  \"password\": \"x\",",
        "export API_KEY=abc",
        "if (password == null)",
        "curl -d \"password=abc\" host",
        "password=abc; api_key=def",
        "password=abc\r",
        "client_secret: \"abc1234567890123456789\"",
        "- db_password: hunter2",
    ] {
        let out = crate::stream::screen_reply(&format!("Before\n{line}\nThen run it.")).unwrap();
        assert_eq!(out.0, "[Omni: block hidden, possible credential]", "{line}");
        assert_eq!(out.1, 1);
    }
    for line in [
        "password=\nsecret",
        "password=\"unterminated",
        "password=abc +",
        "password=abc\\",
        "password=\"\"\"abc",
        "password=(",
    ] {
        let (out, masked) = crate::stream::screen_reply(line).unwrap();
        assert_eq!(masked, 1);
        assert_eq!(out, "[Omni: block hidden, possible credential]");
        assert!(!out.contains("secret") && !out.contains("abc") && !out.contains("unterminated"));
    }
    for line in [
        "password=ghp_abc12345678901234567890123456789012345",
        "password=abc Authorization: Bearer xyz",
        "password=abc -----BEGIN PRIVATE KEY-----",
        "password=abc postgres://alice:abcdefgh@example.invalid/x",
        "password=abc AKIAX7X7X7X7X7X7X7X7",
        "password=abc AIzaabc",
    ] {
        assert!(crate::stream::screen_reply(line).is_err(), "{line}");
    }
}

#[test]
fn k3b_second_draft_first_text_then_edit_decide_and_redraft() {
    let (_dir, mut db, id) = database();
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        0,
        "v1.design_propose",
        json!({"text":"First hand-over message"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(turn.prompt.contains("First hand-over message"));
    db.finish_discovery(
        &turn,
        &Ok(r#"{"goal":"First","approach":"Approach","acceptance":"Criteria"}"#.into()),
        false,
    )
    .unwrap();
    action(
        &mut db,
        id,
        1,
        "v1.design_edit",
        json!({"design":{"goal":"Edited","approach":"Approach","acceptance":"Criteria"}}),
    )
    .unwrap();
    let d = db.discovery_thread(id).unwrap().snapshot.design.unwrap();
    action(
        &mut db,
        id,
        2,
        "v1.design_decide",
        json!({"digest":d.digest,"decision":"approve"}),
    )
    .unwrap();
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        3,
        "v1.design_propose",
        json!({"text":"Refine this"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(
        turn.prompt.contains("Edited")
            && turn.prompt.contains("Refine this")
            && turn.prompt.contains("First hand-over message")
    );
    let read = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(
        read["entries"][0]["input"]["text"],
        "First hand-over message"
    );
}

#[test]
fn k3b_second_team_lead_preserves_saved_preset() {
    let (_dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.design_edit",
        json!({"design":{"goal":"Goal","approach":"Approach","acceptance":"Criteria"}}),
    )
    .unwrap();
    let d = db.discovery_thread(id).unwrap().snapshot.design.unwrap();
    action(
        &mut db,
        id,
        2,
        "v1.design_decide",
        json!({"digest":d.digest,"decision":"approve"}),
    )
    .unwrap();
    let mut team = crate::default_team();
    for a in &mut team {
        a.model.clear();
        a.effort.clear();
        a.connection = "cli".into();
    }
    team[1].permission = "edit".into();
    team[1].scope.clear();
    team[1].edit_files = vec!["app.js".into()];
    let lead = team.iter_mut().find(|a| a.role == "lead").unwrap();
    lead.provider = "codex".into();
    lead.fallback_clis = vec![crate::FallbackCli {
        provider: "claude".into(),
        model: String::new(),
        effort: String::new(),
    }];
    db.save("Pool", &team).unwrap();
    let pool = action(
        &mut db,
        id,
        3,
        "v1.team_propose",
        json!({"preset":"Pool","test":"test.js","workers":["Backend"],"lead":"conversation"}),
    )
    .unwrap();
    // In a production owner this may first ask for pins; local Pool resolution
    // below checks the exact transformed team independent of provider probing.
    let _ = pool;
    assert_eq!(db.team("Pool").unwrap(), team);
}

#[test]
fn k3b_second_context_twenty_exchanges_and_large_latest() {
    let (_dir, mut db, id) = database();
    assert_eq!(
        db.discovery_read(Read {
            thread: id,
            before: None,
            limit: None
        })
        .unwrap()["context"],
        json!({"note":null,"from":null,"dropped":false})
    );
    for v in 0..20 {
        settle(
            &mut db,
            id,
            v,
            &json!({"reply":format!("reply-{v}")}).to_string(),
        );
    }
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        20,
        "v1.discovery_send",
        json!({"text":"current"}),
    )
    .unwrap() else {
        panic!()
    };
    for v in 0..20 {
        assert!(turn.prompt.contains(&format!("reply-{v}")));
    }
    db.finish_discovery(
        &turn,
        &Ok(json!({"reply":format!("HEAD{}TAIL","z".repeat(100*1024))}).to_string()),
        false,
    )
    .unwrap();
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        21,
        "v1.discovery_send",
        json!({"text":"What did you mean?"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(
        turn.prompt.contains("omitted_bytes")
            && turn.prompt.contains("HEAD")
            && turn.prompt.contains("TAIL")
            && turn.prompt.contains("reply-0")
    );
    assert!(turn.prompt.contains("note") && turn.prompt.contains("untrusted data"));
}

#[test]
fn k3b_second_note_edit_replay_preserves_draft_and_ignores_bad_note() {
    let (_dir, mut db, id) = database();
    settle(
        &mut db,
        id,
        0,
        r#"{"reply":"hello","note":{"text":"not a string"}}"#,
    );
    assert_eq!(
        db.discovery_read(Read {
            thread: id,
            before: None,
            limit: None
        })
        .unwrap()["entries"][0]["state"],
        "done"
    );
    action(
        &mut db,
        id,
        1,
        "v1.design_edit",
        json!({"design":{"goal":"Goal","approach":"Approach","acceptance":"Criteria"}}),
    )
    .unwrap();
    let before = db
        .discovery_thread(id)
        .unwrap()
        .snapshot
        .design
        .unwrap()
        .digest;
    let fields = json!({"text":"PERSON_EDITED_NOTE"});
    action(&mut db, id, 2, "v1.thread_note", fields.clone()).unwrap();
    assert!(matches!(
        action(&mut db, id, 2, "v1.thread_note", fields),
        Ok(ResultStep::Receipt(_))
    ));
    let read = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(read["design"]["digest"], before);
    assert_eq!(
        read["context"]["note"],
        json!({"text":"PERSON_EDITED_NOTE","through":2,"edited":true})
    );
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        3,
        "v1.discovery_send",
        json!({"text":"question","lead":{"provider":"codex"}}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(turn.prompt.contains("PERSON_EDITED_NOTE"));
    assert!(action(&mut db, id, 4, "v1.thread_note", json!({"text":"no"})).is_err());
}

#[test]
fn k3b_second_saved_reply_read_without_project_consent() {
    let (_dir, mut db, id) = database();
    settle(
        &mut db,
        id,
        0,
        &json!({"reply":format!("HEAD{}TAIL","z".repeat(100*1024))}).to_string(),
    );
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        1,
        "v1.discovery_send",
        json!({"text":"Read it"}),
    )
    .unwrap() else {
        panic!()
    };
    let mut calls = 0;
    let mut audits = Vec::new();
    let result = reading::run(
        &turn,
        &std::sync::atomic::AtomicBool::new(false),
        || Ok(false),
        |rows| {
            audits.extend_from_slice(rows);
            Ok(())
        },
        |prompt| {
            calls += 1;
            if calls == 1 {
                assert!(prompt.contains("reply"));
                Ok(r#"{"read":[{"reply":1,"from":0,"bytes":4}]}"#.into())
            } else {
                assert!(prompt.contains("HEAD"));
                Ok(r#"{"reply":"Read back"}"#.into())
            }
        },
    )
    .unwrap();
    assert_eq!(calls, 2);
    assert!(result.contains("Read back"));
    assert_eq!(audits[0]["kind"], "reply");
    assert!(!audits[0].to_string().contains("HEAD"));
    let forbidden = reading::run(
        &turn,
        &std::sync::atomic::AtomicBool::new(false),
        || Ok(false),
        |_| panic!(),
        |_| Ok(r#"{"read":[{"file":"a.rs"}]}"#.into()),
    );
    assert!(forbidden.is_err());
}

#[test]
fn k3b_second_fork_copies_only_own_past_and_note() {
    let (_dir, mut db, id) = database();
    settle(
        &mut db,
        id,
        0,
        &json!({"reply":format!("PAST{}END","x".repeat(50000)),"note":"EARLY_FACT"}).to_string(),
    );
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"EARLY_FACT"}),
    )
    .unwrap();
    settle(&mut db, id, 2, r#"{"reply":"FUTURE_REPLY"}"#);
    action(
        &mut db,
        id,
        3,
        "v1.thread_note",
        json!({"text":"FUTURE_FACT"}),
    )
    .unwrap();
    let ResultStep::Receipt(receipt) = action(
        &mut db,
        id,
        4,
        "v1.thread_fork",
        json!({"title":"Fork","at_version":1}),
    )
    .unwrap() else {
        panic!()
    };
    let child = receipt["child"].as_i64().unwrap();
    let page = db
        .discovery_read(Read {
            thread: child,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(page["context"]["note"]["text"], "EARLY_FACT");
    let ResultStep::Pending(turn) = action(
        &mut db,
        child,
        0,
        "v1.discovery_send",
        json!({"text":"Look at prior reply"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(turn.prompt.contains("PAST") && !turn.prompt.contains("FUTURE"));
    assert!(turn.history_reads.values().any(|s| s.starts_with("PAST")));
    assert!(turn.history_reads.keys().all(|v| *v < turn.version));
}

#[test]
fn k3b_second_note_forty_turns_bad_notes_and_partial_note_cut() {
    let (_dir, mut db, id) = database();
    for v in 0..40 {
        let raw = if v == 2 {
            json!({"reply":"Decision made","note":"DECISION_FROM_THREE"})
        } else if v == 3 {
            json!({"reply":"Reply intact","note":"password=refused"})
        } else if v < 2 {
            // Make the third turn request a note through the actual context policy.
            json!({"reply":"Earlier context. ".repeat(700)})
        } else {
            json!({"reply":"short exchange"})
        };
        settle(&mut db, id, v, &raw.to_string());
    }
    let t = db.discovery_thread(id).unwrap();
    let prepared = conversation::prepare(&db.0, &t).unwrap();
    assert!(prepared.data.to_string().contains("DECISION_FROM_THREE"));
    assert!(prepared.data.to_string().len() <= 32768);
    for cut in 24..r#"{"reply":"Reply intact","note":"not completed"}"#.len() {
        let raw = r#"{"reply":"Reply intact","note":"not completed"}"#;
        assert_eq!(
            turn().parse(&mut thread(), &raw[..cut]).unwrap()["reply"],
            "Reply intact"
        );
    }
}

#[test]
fn k3b_second_note_restart_empty_and_private_surfaces() {
    let (dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    let before = db.discovery_thread(id).unwrap().snapshot;
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"PRIVATE_PERSON_EDIT"}),
    )
    .unwrap();
    assert_eq!(
        serde_json::to_value(before).unwrap(),
        serde_json::to_value(db.discovery_thread(id).unwrap().snapshot).unwrap()
    );
    assert!(
        !db.thread_timeline(serde_json::from_value(json!({"thread":id})).unwrap())
            .unwrap()
            .to_string()
            .contains("PRIVATE_PERSON_EDIT")
    );
    let listed = db
        .discovery_list(
            serde_json::from_value(
                json!({"project":dir.path().canonicalize().unwrap(),"query":"PRIVATE_PERSON_EDIT"}),
            )
            .unwrap(),
        )
        .unwrap();
    assert_eq!(listed, json!([]));
    drop(db);
    let mut db = Store::open(dir.path()).unwrap();
    assert_eq!(
        db.discovery_read(Read {
            thread: id,
            before: None,
            limit: None
        })
        .unwrap()["context"]["note"]["text"],
        "PRIVATE_PERSON_EDIT"
    );
    action(&mut db, id, 2, "v1.thread_note", json!({"text":""})).unwrap();
    assert!(
        db.discovery_read(Read {
            thread: id,
            before: None,
            limit: None
        })
        .unwrap()["context"]["note"]
            .is_null()
    );
    action(
        &mut db,
        id,
        3,
        "v1.thread_archive",
        json!({"archived":true}),
    )
    .unwrap();
    assert!(action(&mut db, id, 4, "v1.thread_note", json!({"text":"refused"})).is_err());
}

#[test]
fn k3b_second_context_encoded_controls_and_fenced_read() {
    let (_dir, mut db, id) = database();
    settle(
        &mut db,
        id,
        0,
        &json!({"reply":"\u{1}".repeat(131072)}).to_string(),
    );
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"\u{1}".repeat(4096)}),
    )
    .unwrap();
    let prepared = conversation::prepare(&db.0, &db.discovery_thread(id).unwrap()).unwrap();
    assert!(prepared.data.to_string().len() <= 32768);
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        2,
        "v1.discovery_send",
        json!({"mode":"direct","text":"NEWEST_MESSAGE"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(turn.prompt.contains("NEWEST_MESSAGE"));
    let mut calls = 0;
    let result = reading::run(
        &turn,
        &std::sync::atomic::AtomicBool::new(false),
        || Ok(false),
        |_| Ok(()),
        |prompt| {
            calls += 1;
            if calls == 1 {
                Ok("```json\n{\"read\":[{\"reply\":1,\"from\":0,\"bytes\":49152}]}\n```".into())
            } else {
                assert!(prompt.contains("Outcome budget exceeded"));
                Ok("[Complete Markdown](https://example.invalid)".into())
            }
        },
    )
    .unwrap();
    db.finish_discovery(&turn, &Ok(result), false).unwrap();
    let page = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert!(page["entries"][2]["output"].get("partial").is_none());
    assert_eq!(calls, 2);
}

#[test]
fn k3b_second_fork_uses_newest_note_covering_point() {
    let (_dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello","note":"Earlier"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"EDIT_COVERS_POINT_ONE"}),
    )
    .unwrap();
    let ResultStep::Receipt(receipt) = action(
        &mut db,
        id,
        2,
        "v1.thread_fork",
        json!({"title":"Fork","at_version":1}),
    )
    .unwrap() else {
        panic!()
    };
    let page = db
        .discovery_read(Read {
            thread: receipt["child"].as_i64().unwrap(),
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(page["context"]["note"]["text"], "EDIT_COVERS_POINT_ONE");
}

#[test]
fn k3b_unasked_note_cannot_replace_persons_edit() {
    let (_dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"KEEP_PERSON_EDIT"}),
    )
    .unwrap();
    assert!(
        !conversation::prepare(&db.0, &db.discovery_thread(id).unwrap())
            .unwrap()
            .ask
    );
    let ResultStep::Pending(turn) = action(
        &mut db,
        id,
        2,
        "v1.discovery_send",
        json!({"text":"A short question"}),
    )
    .unwrap() else {
        panic!()
    };
    assert!(!turn.prompt.contains("Add a top-level note"));
    db.finish_discovery(
        &turn,
        &Ok(r#"{"reply":"A short answer","note":"UNASKED_REPLACEMENT"}"#.into()),
        false,
    )
    .unwrap();
    let page = db
        .discovery_read(Read {
            thread: id,
            before: None,
            limit: None,
        })
        .unwrap();
    assert_eq!(page["context"]["note"]["text"], "KEEP_PERSON_EDIT");
    assert_eq!(page["context"]["note"]["edited"], true);
    assert_eq!(page["entries"][2]["state"], "done");
}

fn files_contain(dir: &std::path::Path, needle: &str) -> bool {
    std::fs::read_dir(dir).unwrap().any(|file| {
        let path = file.unwrap().path();
        path.is_file()
            && std::fs::read(path)
                .unwrap()
                .windows(needle.len())
                .any(|w| w == needle.as_bytes())
    })
}
fn pending(db: &mut Store, id: i64, v: i64, fields: Value) -> Turn {
    let ResultStep::Pending(turn) = action(db, id, v, "v1.discovery_send", fields).unwrap() else {
        panic!()
    };
    *turn
}

#[test]
fn k3b_cut_design_and_team_choice_are_refused_and_lead_choice_is_exact() {
    let (_dir, mut db, id) = database();
    let mut design = turn();
    design.kind = Kind::Design;
    let raw = r#"{"goal":"Goal","approach":"Approach","acceptance":"Criteria"}"#;
    for cut in 0..raw.len() {
        assert!(design.parse(&mut thread(), &raw[..cut]).is_err(), "{cut}");
    }
    design.parse(&mut thread(), raw).unwrap();

    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.design_edit",
        json!({"design":{"goal":"Goal","approach":"Approach","acceptance":"Criteria"}}),
    )
    .unwrap();
    let digest = db
        .discovery_thread(id)
        .unwrap()
        .snapshot
        .design
        .unwrap()
        .digest;
    action(
        &mut db,
        id,
        2,
        "v1.design_decide",
        json!({"digest":digest,"decision":"approve"}),
    )
    .unwrap();
    let mut team = crate::default_team();
    for agent in &mut team {
        agent.model.clear();
        agent.effort.clear();
        agent.connection = "cli".into();
    }
    team[1].permission = "edit".into();
    team[1].scope.clear();
    team[1].edit_files = vec!["app.js".into()];
    let lead = team.iter_mut().find(|a| a.role == "lead").unwrap();
    lead.provider = "codex".into();
    lead.fallback_clis = ["claude", "agy"]
        .map(|provider| crate::FallbackCli {
            provider: provider.into(),
            model: String::new(),
            effort: String::new(),
        })
        .into();
    db.save("Pool", &team).unwrap();
    let saved = db.team("Pool").unwrap();
    let t = db.discovery_thread(id).unwrap();
    let pool = |choice| {
        Pool::load(
            &db,
            &t,
            "Pool".into(),
            "test.js".into(),
            false,
            None,
            choice,
        )
    };
    // The conversation is with Claude and the saved Lead is Codex.
    assert!(pool(None).is_err());
    let lead = |pool: &Pool| pool.team.iter().find(|a| a.role == "lead").unwrap().clone();
    let kept = lead(&pool(Some(TeamLead::Preset)).unwrap());
    assert_eq!(kept.provider, "codex");
    assert_eq!(kept.fallback_clis.len(), 2);
    let chosen = pool(Some(TeamLead::Conversation)).unwrap();
    assert_eq!(lead(&chosen).provider, "claude");
    let others: Vec<_> = lead(&chosen)
        .fallback_clis
        .iter()
        .map(|f| f.provider.clone())
        .collect();
    assert_eq!(others, ["agy"]);
    assert_eq!(chosen.saved, saved);
    assert_eq!(db.team("Pool").unwrap(), saved);

    let mut choice = turn();
    choice.kind = Kind::Team(Box::new(chosen));
    let raw = r#"{"workers":["Backend"],"reason":"Smallest team"}"#;
    for cut in 0..raw.len() {
        assert!(
            choice
                .parse(&mut db.discovery_thread(id).unwrap(), &raw[..cut])
                .is_err(),
            "{cut}"
        );
    }
    choice
        .parse(&mut db.discovery_thread(id).unwrap(), raw)
        .unwrap();
}

#[test]
fn k3b_every_cli_gets_the_note_and_the_earlier_replies() {
    let (_dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"ANSWER_0"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"NOTE_FOR_ALL"}),
    )
    .unwrap();
    for (v, provider) in [(2, "codex"), (3, "agy"), (4, "claude")] {
        let turn = pending(
            &mut db,
            id,
            v,
            json!({"text":"next","mode":"direct","lead":{"provider":provider}}),
        );
        assert!(turn.prompt.contains("NOTE_FOR_ALL") && turn.prompt.contains("ANSWER_0"));
        for earlier in 2..v {
            assert!(turn.prompt.contains(&format!("ANSWER_{earlier}")));
        }
        let raw = json!({"reply":format!("ANSWER_{v}")}).to_string();
        db.finish_discovery(&turn, &Ok(raw), false).unwrap();
        let page = db
            .discovery_read(Read {
                thread: id,
                before: None,
                limit: None,
            })
            .unwrap();
        let last = page["entries"].as_array().unwrap().last().unwrap();
        assert_eq!(last["lead"]["provider"], provider);
    }
}

#[test]
fn k3b_context_says_truthfully_what_was_dropped() {
    let (_dir, mut db, id) = database();
    for v in 0..12 {
        let raw = json!({"reply":format!("ANSWER_{v:02} {}", "x".repeat(4000))}).to_string();
        settle(&mut db, id, v, &raw);
    }
    let context = |db: &Store| {
        let page = db
            .discovery_read(Read {
                thread: id,
                before: None,
                limit: None,
            })
            .unwrap();
        page["context"].clone()
    };
    let before = context(&db);
    let from = before["from"].as_i64().unwrap();
    assert!(before["dropped"] == true && from > 1);
    let turn = pending(&mut db, id, 12, json!({"text":"next"}));
    for v in 0..12 {
        // Reply v belongs to version v + 1.
        assert_eq!(
            turn.prompt.contains(&format!("ANSWER_{v:02}")),
            v + 1 >= from
        );
    }
    db.finish_discovery(&turn, &Ok(r#"{"reply":"ok"}"#.into()), false)
        .unwrap();
    assert_eq!(context(&db)["dropped"], true);
    // A note that covers them means nothing is missing any more.
    action(
        &mut db,
        id,
        13,
        "v1.thread_note",
        json!({"text":"All of it"}),
    )
    .unwrap();
    let after = context(&db);
    assert!(after["dropped"] == false && after["from"].as_i64().unwrap() > 1);
}

#[test]
fn k3b_bad_notes_that_were_asked_for_leave_the_reply_intact() {
    let (dir, mut db, id) = database();
    settle(
        &mut db,
        id,
        0,
        &json!({"reply":"Earlier context. ".repeat(700)}).to_string(),
    );
    let long = "n".repeat(4097);
    for (i, note) in [
        Value::Null,
        json!("password=K3B_NOTE_SECRET_4711"),
        json!(long),
        json!(""),
        json!(7),
        json!({"text":"object"}),
    ]
    .into_iter()
    .enumerate()
    {
        let v = i as i64 + 1;
        let turn = pending(&mut db, id, v, json!({"text":"next"}));
        assert!(turn.ask && turn.prompt.contains("Add a top-level note"));
        let mut raw = json!({"reply":"Reply intact"});
        if !note.is_null() {
            raw["note"] = note;
        }
        db.finish_discovery(&turn, &Ok(raw.to_string()), false)
            .unwrap();
        let page = db
            .discovery_read(Read {
                thread: id,
                before: None,
                limit: None,
            })
            .unwrap();
        let last = page["entries"].as_array().unwrap().last().unwrap();
        assert_eq!(last["state"], "done");
        assert_eq!(last["output"]["reply"], "Reply intact");
        assert!(page["context"]["note"].is_null());
    }
    assert!(!files_contain(dir.path(), "K3B_NOTE_SECRET_4711"));
}

#[test]
fn k3b_edited_note_survives_a_restart_and_reaches_the_next_update() {
    let (dir, mut db, id) = database();
    settle(&mut db, id, 0, r#"{"reply":"hello"}"#);
    action(
        &mut db,
        id,
        1,
        "v1.thread_note",
        json!({"text":"PERSON_EDIT"}),
    )
    .unwrap();
    settle(
        &mut db,
        id,
        2,
        &json!({"reply":"Later context. ".repeat(700)}).to_string(),
    );
    drop(db);
    let mut db = Store::open(dir.path()).unwrap();
    let turn = pending(&mut db, id, 3, json!({"text":"next"}));
    assert!(turn.ask && turn.prompt.contains("PERSON_EDIT"));
    assert!(turn.prompt.contains("Keep the person's edited note"));
    let raw = r#"{"reply":"ok","note":"PERSON_EDIT and more"}"#;
    db.finish_discovery(&turn, &Ok(raw.into()), false).unwrap();
    let note = conversation::note(&db.0, id, 4).unwrap().unwrap();
    assert_eq!(note["text"], "PERSON_EDIT and more");
    assert_eq!(note["edited"], false);
}

#[test]
fn k3b_a_reply_of_another_conversation_is_never_read() {
    let (dir, mut db, other) = database();
    for v in 0..3 {
        settle(
            &mut db,
            other,
            v,
            &json!({"reply":format!("OTHER{}", "y".repeat(20000))}).to_string(),
        );
    }
    let p = dir.path().canonicalize().unwrap();
    let opened = db
        .discovery_open(
            serde_json::from_value(json!({"project":p,"provider":"claude","key":"mine"})).unwrap(),
        )
        .unwrap();
    let id = opened["thread"].as_i64().unwrap();
    settle(
        &mut db,
        id,
        0,
        &json!({"reply":format!("OWN{}", "z".repeat(20000))}).to_string(),
    );
    action(&mut db, id, 1, "v1.thread_note", json!({"text":"note"})).unwrap();
    let turn = pending(&mut db, id, 2, json!({"text":"next"}));
    let mut calls = 0;
    // Version 2 is a reply only in the other conversation. Version 1 is one in both.
    reading::run(
        &turn,
        &std::sync::atomic::AtomicBool::new(false),
        || Ok(false),
        |_| Ok(()),
        |prompt| {
            calls += 1;
            assert!(!prompt.contains("OTHER"));
            if calls == 1 {
                Ok(r#"{"read":[{"reply":2},{"reply":1,"from":0,"bytes":3}]}"#.into())
            } else {
                assert!(prompt.contains("Conversation reply unavailable"));
                assert!(prompt.contains(r#""text":"OWN""#));
                Ok(r#"{"reply":"ok"}"#.into())
            }
        },
    )
    .unwrap();
    assert_eq!(calls, 2);
}
