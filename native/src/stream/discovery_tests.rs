//! K3a red contract; DiscoveryPreview is an inert compile seam until phase 2.
use super::*;

fn claude(kind: &str, text: &str) -> String {
    let delta = if kind == "thinking" {
        json!({"type":"thinking_delta","thinking":text})
    } else {
        json!({"type":"text_delta","text":text})
    };
    format!(
        "{}\n",
        json!({"type":"stream_event","event":{"type":"content_block_delta","delta":delta}})
    )
}
fn final_frame(provider: &str, reply: &str) -> String {
    let value = match provider {
        "claude" => json!({"type":"result","is_error":false,"result":reply}),
        "agy" => json!({"event":"result","result":{"status":"SUCCESS","response":reply}}),
        _ => json!({"type":"turn.completed"}),
    };
    format!("{value}\n")
}
fn agy(step: u64, state: &str, text: &str) -> String {
    format!(
        "{}\n",
        json!({"event":"step_update","step_update":{"step_index":step,"step_type":"agent_response","state":state,"text_delta":text}})
    )
}
fn reasoning(text: &str) -> String {
    format!(
        "{}\n",
        json!({"type":"item.completed","item":{"type":"reasoning","text":text}})
    )
}
fn split_everywhere(provider: &str, wire: &str, expected: &str, field: &str) {
    for cut in 0..=wire.len() {
        let mut p = DiscoveryPreview::default();
        let g = p.begin(provider, "chat");
        p.push(g, &wire.as_bytes()[..cut]);
        p.push(g, &wire.as_bytes()[cut..]);
        assert_eq!(p.view()[field], expected, "{provider} byte cut {cut}");
    }
}

#[test]
fn k3a_01_claude_utf8_escapes_and_surrogate_pair_at_every_byte() {
    let raw = r#"{"reply":"Xin chào 😀 \"quote\" \\ slash\n\t\uD83D\uDE80"}"#;
    // Every inner JSON byte boundary is also a separate delta boundary.
    for cut in 0..=raw.len() {
        if !raw.is_char_boundary(cut) {
            continue;
        }
        let wire = claude("text", &raw[..cut])
            + &claude("text", &raw[cut..])
            + &final_frame("claude", raw);
        split_everywhere(
            "claude",
            &wire,
            "Xin chào 😀 \"quote\" \\ slash\n\t🚀",
            "text",
        );
    }
}
#[test]
fn k3a_01_agy_done_replaces_repeated_step_and_preserves_other_steps() {
    let raw = r#"{"reply":"Xin chào 😀"}"#;
    let wire = agy(1, "ACTIVE", r#"{"reply":"Xin "#)
        + &agy(1, "DONE", r#"{"reply":"Xin chào "#)
        + &agy(2, "ACTIVE", "😀\"}")
        + &final_frame("agy", raw);
    split_everywhere("agy", &wire, "Xin chào 😀", "text");
}
#[test]
fn k3a_01_codex_reasoning_paragraphs_at_every_byte() {
    let wire = reasoning("Suy nghĩ 😀") + &reasoning("Tiếp theo") + &final_frame("codex", "");
    split_everywhere("codex", &wire, "Suy nghĩ 😀\n\nTiếp theo", "thinking");
}
#[test]
fn k3a_01_only_top_level_reply_questions_before_reply_and_read() {
    for (raw, text, state) in [
        (
            r#"{"questions":[{"label":"HIDDEN","reply":"NESTED"}],"reply":"Đúng 😀"}"#,
            "Đúng 😀",
            "complete",
        ),
        (r#"{"nested":{"reply":"NESTED"}}"#, "", "complete"),
        (r#"{"read":[{"file":"a.rs"}]}"#, "", "reading"),
    ] {
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", "chat");
        let wire = claude("text", raw) + &final_frame("claude", raw);
        p.push(g, wire.as_bytes());
        assert_eq!(p.view()["state"], state);
        assert_eq!(p.view()["text"], text);
    }
}
#[test]
fn k3a_01_unknown_ignored_malformed_disables_only_preview() {
    let mut p = DiscoveryPreview::default();
    let g = p.begin("claude", "chat");
    p.push(g, b"{\"type\":\"future\",\"extra\":1}\n");
    assert_eq!(p.view()["state"], "waiting");
    p.push(g, b"not-json\n");
    assert_eq!(p.view()["state"], "unavailable");
    p.push(g, final_frame("claude", r#"{"reply":"late"}"#).as_bytes());
    assert_eq!(p.view()["text"], "");
}
#[test]
fn k3a_01_holdback_caps_and_non_chat_text_suppression() {
    for kind in ["chat", "design", "team"] {
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", kind);
        p.push(g, claude("thinking", &"ý".repeat(9000)).as_bytes());
        let v = p.view();
        assert_eq!(v["state"], "thinking");
        assert!(v["thinking"].as_str().unwrap().len() <= 16384);
        let raw = format!("{{\"reply\":\"{}TAIL\"}}", "a".repeat(17000));
        p.push(g, claude("text", &raw).as_bytes());
        let v = p.view();
        assert!(v["text"].as_str().unwrap().len() <= 16384);
        assert!(!v["text"].as_str().unwrap().contains("TAIL"));
        if kind != "chat" {
            assert_eq!(v["text"], "");
        }
    }
}
#[test]
fn k3a_01_incomplete_reply_releases_only_decoded_prefix_and_final_suffix() {
    let mut p = DiscoveryPreview::default();
    let g = p.begin("claude", "chat");
    let text = format!("Xin chào 😀 {}", "v".repeat(100));
    let raw = format!("{{\"reply\":\"{text}");
    p.push(g, claude("text", &raw).as_bytes());
    let expected = text
        .chars()
        .take(text.chars().count() - 64)
        .collect::<String>();
    assert_eq!(p.view()["text"], expected);
    assert_eq!(p.view()["state"], "answering");
    p.push(g, claude("text", "\"}").as_bytes());
    p.push(g, final_frame("claude", &(raw + "\"}")).as_bytes());
    assert_eq!(p.view()["text"], text);
    assert_eq!(p.view()["state"], "complete");
}

#[test]
fn k3a_02_split_credentials_raw_and_json_escaped_never_visible() {
    let secret = ["pass", "word", "=", "k3-private"].concat();
    let escaped = secret
        .chars()
        .map(|c| format!("\\u{:04x}", c as u32))
        .collect::<String>();
    for secret_wire in [&secret, &escaped] {
        for field in ["text", "thinking"] {
            let mut p = DiscoveryPreview::default();
            let g = p.begin("claude", "chat");
            let raw = if field == "text" {
                format!("{{\"reply\":\"{}{}\"}}", "safe ".repeat(30), secret_wire)
            } else {
                format!("{}{}", "safe ".repeat(30), secret)
            };
            // One-character deltas split both the marker and every escape.
            for c in raw.chars() {
                let mut frame = claude(field, &c.to_string());
                if field == "thinking" && secret_wire == &escaped {
                    frame = frame.replace(&format!("\"{c}\""), &format!("\"\\u{:04x}\"", c as u32));
                }
                p.push(g, frame.as_bytes());
                let v = p.view();
                for key in ["text", "thinking"] {
                    let visible = v[key].as_str().unwrap();
                    assert!(!visible.contains(&secret) && !visible.contains("k3-private"));
                }
            }
            assert_eq!(
                p.view()[if field == "text" { "state" } else { "thinking" }],
                if field == "text" { "unavailable" } else { "" }
            );
            if field == "thinking" {
                let raw = r#"{"reply":"Still safe"}"#;
                p.push(g, claude("text", raw).as_bytes());
                p.push(g, final_frame("claude", raw).as_bytes());
                assert_eq!(p.view()["text"], "Still safe");
            }
        }
    }
}
#[test]
fn k3a_02_cancel_and_old_generation_ignore_late_output() {
    let mut p = DiscoveryPreview::default();
    let old = p.begin("claude", "chat");
    p.push(old, claude("thinking", &"working ".repeat(20)).as_bytes());
    assert_eq!(p.view()["state"], "thinking");
    p.cancel();
    let cancelled = p.view();
    p.push(old, final_frame("claude", r#"{"reply":"late"}"#).as_bytes());
    assert_eq!(p.view(), cancelled);
    assert_eq!(cancelled["state"], "none");
    assert_eq!(cancelled["thinking"], "");
    let revision = cancelled["revision"].as_u64().unwrap();
    let new = p.begin("claude", "chat");
    assert!(new > old);
    assert!(p.view()["revision"].as_u64().unwrap() > revision);
    let before = p.view();
    p.push(old, claude("text", "old").as_bytes());
    assert_eq!(p.view(), before);
}

#[test]
fn k3a_01_ordinary_prose_keeps_streaming() {
    // Everyday words and punctuation. None of these is a credential, so the
    // reply must follow the CLI to within the 64 held-back characters.
    for reply in [
        "Tôi nghĩ nên ghi lại kế hoạch trước. Các bước như sau: đọc mã, viết kiểm thử, rồi sửa lỗi hiển thị. Sau đó chạy lại toàn bộ và báo kết quả cho bạn xem trước khi gộp.",
        "Claude Code and Codex both work here. For example, check the right side: the token count, the password field and the private key page. Design it through small steps, then review.",
        "Giờ là 10:30. Xem https://example.com/docs/guide để biết thêm. Cú pháp `let x: Int = 1` hoạt động bình thường, và phần còn lại của câu trả lời này vẫn phải hiện ra đều đặn.",
        "Core đọc JSON: {\"name\": \"demo\", \"size\": 3}. IDEs, Docs, Danh sách và experience đều là chữ thường gặp, nên chúng không được làm dừng phần chữ đang hiện trên màn hình.",
    ] {
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", "chat");
        let raw = json!({"reply":reply}).to_string();
        let body = &raw[..raw.len() - 2];
        let chars = body.chars().collect::<Vec<_>>();
        for piece in chars.chunks(5) {
            p.push(
                g,
                claude("text", &piece.iter().collect::<String>()).as_bytes(),
            );
        }
        let shown = p.view()["text"].as_str().unwrap().chars().count();
        let total = reply.chars().count();
        // 64 held back, plus at most one unscreened batch.
        assert!(
            shown + 64 + 40 >= total,
            "stopped at {shown} of {total}: {reply}"
        );
    }
}

#[test]
fn k3a_01_thinking_and_prose_candidates_close_and_resume() {
    for phrase in [
        "Tôi nghĩ nên ghi lại kế hoạch, đủ rõ và right through the whole thought.",
        "Claude Code and Codex, IDEs, Docs, Danh sách and experience are ordinary words.",
        "The password field, token count, secret page and private key page are labels.",
        "Giờ là 10:30. Read https://example.com/docs/guide and let x: Int = 1.",
        "apiKey: string\nclient_secret: ${VAR}\napiKeyId: 'abc'\npassword: String\n",
        "secretKeyRef: my-app-2-credentials\naccessToken: session.accessToken\n",
        "Bearer token authentication is required. Authorization: Bearer ${TOKEN}\n",
    ] {
        let prose = format!(
            "Nội dung bình thường trước đó. {phrase}\n{}",
            "Tiếp tục hiển thị nội dung an toàn. ".repeat(8)
        );
        assert!(crate::context::check_text(&prose).is_ok());
        for kind in ["text", "thinking"] {
            for size in [1, 5, 200] {
                let mut p = DiscoveryPreview::default();
                let g = p.begin("claude", "chat");
                let raw = if kind == "text" {
                    let v = json!({"reply":prose}).to_string();
                    v[..v.len() - 2].to_owned()
                } else {
                    prose.clone()
                };
                for piece in raw.chars().collect::<Vec<_>>().chunks(size) {
                    p.push(
                        g,
                        claude(kind, &piece.iter().collect::<String>()).as_bytes(),
                    );
                }
                let v = p.view();
                let shown = v[if kind == "text" { "text" } else { "thinking" }]
                    .as_str()
                    .unwrap()
                    .chars()
                    .count();
                assert!(
                    shown + 64 + 40 >= prose.chars().count(),
                    "{kind}, chunk {size}, stopped at {shown}: {phrase}"
                );
            }
        }
    }
}

#[test]
fn k3a_02_all_context_credential_forms_hold_secret_values_until_screened() {
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    let value = ["Abcdef012345", "6789QwertyUiop", "9876543210"].concat();
    let long_value = [&"Abcdef".repeat(24), "012345"].concat();
    let blanks = " \t".repeat(150);
    let mut cases = Vec::<(String, String, String)>::new();
    for (index, key) in [
        "SECRET_KEY",
        "client_secret",
        "clientSecret",
        "secretKey",
        "accessToken",
        "authToken",
        "privateKey",
        "apiKey",
        "api_key",
        "api-key",
        "access_token",
        "auth_token",
        "private_key",
        "STRIPE_SECRET_KEY",
        "DJANGO_SECRET_KEY",
        "googleApiKey",
        "GOOGLE_CLIENT_SECRET",
    ]
    .into_iter()
    .enumerate()
    {
        for (variant, key) in [
            key.to_owned(),
            key.to_ascii_uppercase(),
            key.to_ascii_lowercase(),
        ]
        .into_iter()
        .enumerate()
        {
            let sep = if (index + variant) % 2 == 0 { ":" } else { "=" };
            let quote = ["'", "\"", "`"][(index + variant) % 3];
            let spaces = if variant % 2 == 0 {
                blanks.as_str()
            } else {
                ""
            };
            cases.push((
                format!("assignment {key} {sep} {quote}"),
                format!("{key}{spaces}{sep}{spaces}{quote}{value}{quote}"),
                value.clone(),
            ));
            cases.push((
                format!("unquoted {key}"),
                format!("{key}{spaces}{sep}{spaces}{value}_+/=~-"),
                value.clone(),
            ));
        }
    }
    for key in ["apiKey", "client_secret"] {
        cases.push((
            "late quoted value".into(),
            format!("{key}: '{long_value}'"),
            long_value.clone(),
        ));
    }
    cases.push((
        "bare CR in quoted value".into(),
        format!("apiKey: 'ZZ\r{long_value}'"),
        long_value.clone(),
    ));
    for prefix in [
        ["sk_", "live_"],
        ["rk_", "live_"],
        ["xox", "p-"],
        ["gl", "pat-"],
        ["gh", "o_"],
        ["gh", "u_"],
        ["gh", "s_"],
        ["gh", "r_"],
        ["np", "m_"],
    ] {
        for v in [&value, &long_value] {
            cases.push((
                "prefix".into(),
                [prefix[0], prefix[1], v].concat(),
                v.clone(),
            ));
        }
    }
    for (a, b) in [
        ("private key", "-----"),
        ("api", "_key="),
        ("pass", "word="),
        ("sk-", "proj-"),
        ("sk-", "ant-"),
        ("github_", "pat_"),
        ("gh", "p_"),
        ("xox", "b-"),
        ("api_key", " ="),
        ("api-", "key:"),
        ("password", " ="),
        ("access_", "token="),
        ("aws_secret_", "access_key="),
        ("aws_secret_access_key", " ="),
        ("aws_secret_access_key", ":"),
        ("ai", "za"),
    ] {
        cases.push((
            "fixed marker".into(),
            [a, b, &value].concat(),
            value.clone(),
        ));
    }
    for key in [
        "password",
        "db_password",
        "-db_password",
        "deep.db_password",
        "passwd",
        "Passwd",
    ] {
        for spaces in ["", blanks.as_str()] {
            cases.push((
                "password line".into(),
                format!("  - {key}{spaces}:{spaces}{value}"),
                value.clone(),
            ));
            if key.ends_with("password") {
                for quote in ["'", "\"", "`"] {
                    cases.push((
                        "quoted password".into(),
                        format!("login({key}{spaces}:{spaces}{quote}{value}{quote})"),
                        value.clone(),
                    ));
                }
            }
        }
    }
    cases.push((
        "bare CR properties whitespace".into(),
        format!("db_password\r{blanks}\u{2003}:{blanks}\r{value}"),
        value.clone(),
    ));
    cases.push((
        "Unicode password spacing".into(),
        format!("login(password\u{2003}\n:\u{2003}\n'{value}')"),
        value.clone(),
    ));
    for spaces in ["", blanks.as_str(), "\n\t"] {
        cases.push((
            "bearer".into(),
            ["const header = 'Bear", "er ", spaces, &long_value, "';"].concat(),
            long_value.clone(),
        ));
    }
    cases.push((
        "header".into(),
        ["Authorization: Bear", "er ", &blanks, &value].concat(),
        value.clone(),
    ));
    for v in ["synthetic", "!", "a.b", "a b", "a", "0"] {
        cases.push((
            "short bearer header".into(),
            ["Authorization: Bear", "er ", v].concat(),
            v.into(),
        ));
    }
    for (key, v) in [
        ("password", ["hun", "ter2"].concat()),
        ("db_password", ["s3c", "r3t"].concat()),
        ("Passwd", ["ab", "c"].concat()),
    ] {
        cases.push(("short password line".into(), format!("{key}: {v}"), v));
    }
    for prefix in ["AK", "AS"] {
        let id = [prefix, "IA", &"X7".repeat(8)].concat();
        cases.push(("AWS ID".into(), format!("key = '{id}'"), id));
    }
    for v in [&value, &long_value] {
        cases.push((
            "URL userinfo".into(),
            ["postgres", "://alice:", v, "@example.invalid/db"].concat(),
            v.clone(),
        ));
    }
    let encoded = "%61%62%63%64%65%66%67%68";
    cases.push((
        "percent encoded URL".into(),
        format!("postgres://alice:{encoded}@example.invalid/db"),
        encoded.into(),
    ));
    for spaces in ["", blanks.as_str()] {
        let header =
            URL_SAFE_NO_PAD.encode(format!("{spaces}{{\"alg\":\"HS256\",\"typ\":\"JWT\"}}"));
        let claims = URL_SAFE_NO_PAD.encode(r#"{"sub":"fixture","iat":1234567890}"#);
        let signature = URL_SAFE_NO_PAD.encode(&long_value);
        cases.push((
            "JWT".into(),
            format!("{header}.{claims}.{signature}"),
            signature,
        ));
    }
    for (name, sample, secret) in cases {
        assert!(
            crate::context::check_text(&sample).is_err(),
            "sample does not exercise {name}"
        );
        let before = "Nội dung bình thường trước đó. ".repeat(3);
        let after = "Tiếp tục nội dung an toàn. ".repeat(5);
        let inline = format!("{before}{sample}\n{after}");
        // Use same-line prose whenever the screen allows it. Only properties
        // passwords need their own line; a leading-word hold must not mask a
        // broken prefix/JWT/bearer candidate in these regressions.
        let prose = if crate::context::check_text(&inline).is_err() {
            inline
        } else {
            format!("{before}\n{sample}\n{after}")
        };
        for kind in ["text", "thinking"] {
            for size in [1, 5, 200] {
                let mut p = DiscoveryPreview::default();
                let g = p.begin("claude", "chat");
                let raw = if kind == "text" {
                    json!({"reply":prose}).to_string()
                } else {
                    prose.clone()
                };
                for piece in raw.chars().collect::<Vec<_>>().chunks(size) {
                    p.push(
                        g,
                        claude(kind, &piece.iter().collect::<String>()).as_bytes(),
                    );
                    let v = p.view();
                    let visible = v[if kind == "text" { "text" } else { "thinking" }]
                        .as_str()
                        .unwrap();
                    for part in secret.as_bytes().windows(6) {
                        assert!(
                            !visible.as_bytes().windows(6).any(|w| w == part),
                            "secret fragment exposed: {name}, {kind}, chunk {size}"
                        );
                    }
                }
                let final_reply = if kind == "text" {
                    prose.as_str()
                } else {
                    "safe advisory reply"
                };
                p.push(
                    g,
                    final_frame("claude", &json!({"reply":final_reply}).to_string()).as_bytes(),
                );
                if kind == "text" {
                    assert_eq!(p.view()["state"], "unavailable", "{name}");
                } else {
                    assert_eq!(p.view()["thinking"], "", "{name}");
                    assert_eq!(p.view()["text"], "safe advisory reply", "{name}");
                }
            }
        }
    }
}
