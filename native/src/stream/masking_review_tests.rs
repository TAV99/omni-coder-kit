//! Continuation regressions added after the second-order review.
use super::*;

fn delta(text: &str) -> Vec<u8> {
    format!("{}\n", json!({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":text}}})).into_bytes()
}
fn final_frame(raw: &str) -> Vec<u8> {
    format!(
        "{}\n",
        json!({"type":"result","is_error":false,"result":raw})
    )
    .into_bytes()
}

fn suffix_cases() -> [&'static str; 4] {
    [
        "password=await,\nThen run it.",
        "password=return,\nThen run it.",
        "password=x\nREVIEW_PRIVATE_VALUE_5719 /* comment */",
        "password=x\nREVIEW_PRIVATE_VALUE_5719 // comment",
    ]
}

#[test]
fn sec2_review_continuations_are_hidden_at_every_live_byte() {
    let secret = "REVIEW_PRIVATE_VALUE_5719";
    let mut cases = Vec::new();
    for operator in [
        "\\", "+", "-", "*", "/", "%", "=", "|", "&", "^", "~", "?", ":", ".", "<", ">", "(", "[",
        "{",
    ] {
        cases.push(format!("password = x {operator}\n'{secret}'"));
    }
    for word in [
        "or", "and", "not", "await", "return", "else", "if", "in", "new",
    ] {
        cases.push(format!("password = {word}\n'{secret}'"));
    }
    for head in [
        "password=<<STOP",
        "password = x /* open",
        "password = x /* closed */",
        "password=x // note",
        "password=x\t# note",
        "password = foo.bar,",
        "password = f(),",
    ] {
        cases.push(format!("{head}\n'{secret}'"));
    }
    for tail in [
        secret.to_owned(),
        format!("'{secret}';"),
        format!("{secret}: x"),
        format!("'{secret}': x"),
        "After".into(),
        "'mật-khẩu'".into(),
        "/* uncertain comment */".into(),
    ] {
        cases.push(format!("password = word,\r\n \t\r\n {tail}"));
    }
    cases.extend(suffix_cases().into_iter().map(str::to_owned));
    for text in cases {
        let (out, masked) = discovery::screen_reply(&text).unwrap();
        assert_eq!(masked, if text.contains("\r\n \t\r\n") { 2 } else { 1 });
        assert!(!out.contains(secret));
        crate::store::discovery::tests::assert_credential_storage(&text, secret);
        let raw = json!({"reply":text}).to_string();
        for cut in 0..=raw.len() {
            if !raw.is_char_boundary(cut) {
                continue;
            }
            let mut p = DiscoveryPreview::default();
            let g = p.begin("claude", "chat");
            p.push(g, &delta(&raw[..cut]));
            assert!(!p.view().to_string().contains(secret));
            p.push(g, &delta(&raw[cut..]));
            assert!(!p.view().to_string().contains(secret), "{text}, cut {cut}");
            p.push(g, &final_frame(&raw));
            assert_eq!(p.view()["text"], out, "{text}, cut {cut}");
        }
        // Transport chunks may also split UTF-8 and JSON escapes at any byte.
        let wire = delta(&raw);
        for cut in 0..=wire.len() {
            let mut p = DiscoveryPreview::default();
            let g = p.begin("claude", "chat");
            p.push(g, &wire[..cut]);
            p.push(g, &wire[cut..]);
            assert!(!p.view().to_string().contains(secret));
            p.push(g, &final_frame(&raw));
            assert_eq!(p.view()["text"], out);
        }
    }
}

#[test]
fn sec2_review_mask_waits_for_final_frame() {
    for after in [
        "\"name\": \"b\"",
        "return login(password);",
        "}",
        "npm start",
        "Then run it.",
    ] {
        let head = "password = 'REVIEW_PRIVATE_VALUE_5719',\n\n";
        let text = format!("{head}{after}");
        let raw = json!({"reply":text}).to_string();
        for cut in 0..=raw.len() {
            let mut p = DiscoveryPreview::default();
            let g = p.begin("claude", "chat");
            p.push(g, &delta(&raw[..cut]));
            p.push(g, &delta(&raw[cut..]));
            assert!(
                !p.view()["text"]
                    .as_str()
                    .unwrap()
                    .contains("REVIEW_PRIVATE_VALUE_5719")
            );
            p.push(g, &final_frame(&raw));
            assert_eq!(
                p.view()["text"],
                format!("[Omni: block hidden, possible credential]\n\n{after}")
            );
        }
    }
    let mut p = DiscoveryPreview::default();
    let g = p.begin("claude", "chat");
    p.push(
        g,
        &delta("{\"reply\":\"password=REVIEW_PRIVATE_VALUE_5719\\n\\n"),
    );
    assert_eq!(p.view()["text"], "");
    p.push(g, &delta("Then run it.\"}"));
    assert!(!p.view().to_string().contains("REVIEW_PRIVATE_VALUE_5719"));
    let mut p = DiscoveryPreview::default();
    let g = p.begin("claude", "chat");
    let raw = r#"{"reply":"password=REVIEW_PRIVATE_VALUE_5719"}"#;
    p.push(g, &delta(raw));
    assert_eq!(p.view()["text"], "");
    p.push(g, &final_frame(raw));
    assert_eq!(
        p.view()["text"],
        "[Omni: block hidden, possible credential]"
    );
}

#[test]
fn sec2_review_literal_suffixes_and_keyword_commas_hide_the_block() {
    for text in suffix_cases() {
        let (out, masked) = discovery::screen_reply(text).unwrap();
        assert_eq!(masked, 1);
        assert!(!out.contains("REVIEW_PRIVATE_VALUE_5719"));
    }
}

fn assert_live_decision(text: &str, expected: Option<&str>) {
    let hidden = |preview: &DiscoveryPreview| {
        let view = preview.view().to_string();
        assert!(!view.contains("hunter47"));
        if expected.is_none() || text.contains("REVIEW_PRIVATE_5719") {
            assert!(!view.contains("REVIEW_PRIVATE"));
        }
    };
    let raw = json!({"reply":text}).to_string();
    for cut in 0..=raw.len() {
        if !raw.is_char_boundary(cut) {
            continue;
        }
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", "chat");
        p.push(g, &delta(&raw[..cut]));
        hidden(&p);
        p.push(g, &delta(&raw[cut..]));
        hidden(&p);
        p.push(g, &final_frame(&raw));
        if let Some(expected) = expected {
            assert_eq!(p.view()["text"], expected, "{text} byte {cut}");
        } else {
            assert_eq!(p.view()["state"], "unavailable", "{text} byte {cut}");
        }
    }
    let wire = delta(&raw);
    for cut in 0..=wire.len() {
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", "chat");
        p.push(g, &wire[..cut]);
        hidden(&p);
        p.push(g, &wire[cut..]);
        hidden(&p);
        p.push(g, &final_frame(&raw));
        if let Some(expected) = expected {
            assert_eq!(p.view()["text"], expected);
        } else {
            assert_eq!(p.view()["state"], "unavailable");
        }
    }
}

// Continuation syntax does not affect the block boundary.
#[test]
fn sec2_continuations_in_the_same_block_are_hidden() {
    const S: &str = "REVIEW_PRIVATE_5719";
    for text in [
        format!("password = \"abc4711\"\n  + \"{S}\""),
        format!("password = \"abc4711\"\n+ \"{S}\""),
        format!("password = 'abc4711'\n  . '{S}';"),
        format!("password = 'abc4711'\n  || '{S}'"),
        format!("password = 'abc4711'\n  ?? '{S}'"),
        format!("password = 'abc4711'\n)\n  .concat('{S}')"),
        format!("password = 'abc4711'\n  .concat(\"{S}\")"),
        format!("password = 'abc4711'\nconcat(\"{S}\")"),
        format!("password = 'abc4711'\n  b\"{S} x\""),
        format!("password = 'abc4711'\n  @\"{S} x\""),
        format!("password = 'abc4711'\nor '{S} x y'"),
        format!("password = 'abc4711'\n\\\n{S} x"),
        format!("password: hunter4711\n  battery {S}"),
        format!("password: hunter4711\n  battery staple: {S}"),
        format!("password: hunter4711\n\n\tmore {S} words"),
        format!("- password: hunter4711\n  {S} x y"),
        format!("password: |2\n  abc {S}"),
        format!("password: >2-\n  abc {S}"),
        format!("password: hunter4711\n{S}=="),
        format!("password: hunter4711\n{S}="),
        format!("password: hunter4711\n{S}"),
        // Additional language-specific continuations and indentation ambiguity.
        format!("password='hunter4711'\n// comment\n+ '{S}'"),
        format!("password='hunter4711'\n}};\n.concat('{S}')"),
        format!("password='hunter4711'\n-- SQL comment\n|| '{S}'"),
        format!("password='hunter4711'\nfr'{S} two words'"),
        format!("$password='hunter4711'\n. '{S}';"),
        format!("password='hunter4711'\n%Q[{S} two words]"),
        format!("password='hunter4711'\n`{S} two words`"),
        format!("password='hunter4711'\n#\"{S} two words\"#"),
        format!("password='hunter4711'\nr##\"{S} two words\"##"),
        format!("password='hunter4711'\nL\"{S} two words\""),
        format!("password='hunter4711'\nN'{S} two words'"),
        format!("password='hunter4711'\n${{PRIVATE:-'{S} two words'}}"),
        format!("password='hunter4711'\nString . raw `{S} two words`"),
        format!("password='hunter4711'\nunless {S} continues here"),
        format!("password='hunter4711'\njoin ('{S} two words')"),
        format!("password='hunter4711'\nobj.FoRmAt('{S} two words')"),
        format!("password='hunter4711'\nobj.append('{S} two words')"),
        format!("password='hunter4711'\nMODE => {S} two words"),
        format!("password='hunter4711'\nMODE == {S} two words"),
        format!("password='hunter4711'\nMODE :: {S} two words"),
        format!("password='hunter4711'\n\tNEXT={S}"),
        format!("\tpassword='hunter4711'\n \tNEXT={S}"),
        format!("password='hunter4711'\n# comment\n  NEXT={S}"),
        format!("- password: hunter4711\n  folded {S} words"),
        format!("- password: hunter4711\n  print('{S}')"),
        format!("password='hunter4711'\n#[Attribute('{S} two words')]"),
        format!("if (password == null) {{\n  '{S}'\n}}"),
        format!("if (password == null) {{\n  {S}\n}}"),
        format!("password='hunter4711'\ndb->append(\"{S} two words\")"),
        format!("password='hunter4711'\nobj . format('{S} two words')"),
        format!("password='hunter4711'\nObject [\"join\"](\"{S} two words\")"),
        format!("password='hunter4711'\nformat!(\"{S} two words\")"),
        format!("password='hunter4711'\njoin '{S} two words'"),
        format!("password='hunter4711'\n\u{2003}HOST={S}"),
    ] {
        // Only what the rule before masking refused can be a new leak.
        if crate::context::check_text(&text).is_ok() {
            println!("BASE-OK {text:?}");
            continue;
        }
        let (out, masked) = discovery::screen_reply(&text).unwrap();
        assert_eq!(masked, if text.contains("\n\n") { 2 } else { 1 }, "{text}");
        assert!(!out.contains(S), "{text}");
        assert_live_decision(&text, Some(&out));
    }
}

#[test]
fn sec2_settings_blocks_hide_the_value() {
    let mut refused = Vec::new();
    for text in [
        "Tạo tệp .env:\n```\nDB_HOST=localhost\nDB_PASSWORD=hunter4711\nDB_PORT=5432\n```\nSau đó khởi động lại máy chủ.",
        "DB_PASSWORD=hunter4711\nDB_HOST=localhost",
        "DB_PASSWORD=hunter4711\n\n# Cache\nREDIS_URL=redis://localhost",
        "export DB_PASSWORD='hunter4711'\nexport DB_HOST='localhost'",
        "db:\n  password: hunter4711\n  host: localhost\nweb:\n  port: 80",
        "db:\n  password: hunter4711\nweb:\n  port: 80",
        "{\n  \"password\": \"hunter4711\",\n  \"host\": \"localhost\"\n}",
        "{\n  password: 'hunter4711',\n  host: 'localhost',\n}\nThen run the app.",
        "{\n  password: 'hunter4711'\n}\nconst port = 80;",
        "- db_password: hunter4711\n- db_host: localhost",
        "DB_PASSWORD=hunter4711\nThen run the app.",
        "DB_PASSWORD=hunter4711\n\nSau đó chạy lại ứng dụng.",
        "DB_PASSWORD=hunter4711",
        "DB_PASSWORD=hunter4711\nAPI_SECRET_KEY=hunter4712Value4712\nDB_HOST=localhost",
        "  password: hunter4711\n  host: localhost",
        "- password: hunter4711\n  host: localhost",
        "password=hunter4711\nset HOST=localhost",
        "password=hunter4711\nconst port = 80;",
        "password=hunter4711\nlet port := 80;",
        "password=hunter4711\n'host.name': localhost",
        "password=hunter4711\n```toml\nport=80\n```",
        "password=hunter4711\n~~~yaml\nhost: localhost\n~~~",
        "password=hunter4711\n// comment\n};\nport=80",
        "password=hunter4711\nprint('done')",
        "password=hunter4711\ndb.connect(password)",
        "password=hunter4711\nRun tests",
        "password=hunter4711\nJoin these tables",
        "password=hunter4711\nFormat the output",
        "password=hunter4711\n- Run tests",
        "password=hunter4711\n1. Run tests",
        "\tpassword=hunter4711\n  HOST=localhost",
        "\tpassword=hunter4711\n\tHOST=localhost",
        "if (password == null) {\n\treturn;\n}",
        "if (password == null) {\n  break;\n}",
        "if (password == null) {\n  continue;\n}",
        "if (password == null) {\n  pass\n}",
        // The first case moved from suffix_cases: an independent setting.
        // The next two unindented variants contrast with the indented refusals.
        "password=hunter4711\nREVIEW_PRIVATE_VALUE_5719: run()",
        "password = hunter4711,\r\n \t\r\nREVIEW_PRIVATE_VALUE_5719: x",
        "password = hunter4711,\r\n \t\r\n'REVIEW_PRIVATE_VALUE_5719': x",
    ] {
        match super::discovery::screen_reply(text) {
            Ok((out, masked)) => {
                assert!(masked > 0 && !out.contains("hunter47"), "{text}");
                assert_live_decision(text, Some(&out));
            }
            Err(_) => refused.push(text),
        }
    }
    assert!(refused.is_empty(), "{refused:#?}");
}

#[test]
fn sec2_hides_adjacent_settings_below_the_credential_threshold() {
    // The screen threshold is unchanged, but the adjacent setting shares the hidden block.
    let setting = "API_SECRET_KEY=hunter4712";
    assert!(crate::context::check_text(setting).is_ok());
    assert!(crate::context::check_text("API_SECRET_KEY=hunter4712Value4712").is_err());
    let (out, masked) = discovery::screen_reply(&format!(
        "DB_PASSWORD=hunter4711\n{setting}\nDB_HOST=localhost"
    ))
    .unwrap();
    assert_eq!(masked, 1);
    assert!(!out.contains(setting));
    assert!(!out.contains("hunter4712"));
    assert!(!out.contains("DB_PASSWORD=hunter4711"));
}
