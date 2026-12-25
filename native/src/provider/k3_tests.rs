//! Argument goldens never execute a CLI. They protect existing turn/run modes.
use super::*;
#[test]
fn k3a_06_claude_failure_uses_only_last_result_frame() {
    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", "printf '%s\\n' \"$1\" \"$2\"; exit 1", "offline-double",
        &json!({"type":"stream_event","event":{"text":"Discuss rate limit"}}).to_string(),
        &json!({"type":"result","is_error":true,"api_error_status":503,"result":"PRIVATE_PROVIDER_TEXT"}).to_string()]);
    let error = execute_observed(
        cmd,
        "",
        &AtomicBool::new(false),
        Duration::from_secs(2),
        Some(&|_| {}),
        None,
    )
    .unwrap_err();
    let exit = error.downcast_ref::<CliExit>().expect(
        "result status must survive as typed exit, conversation words are not quota evidence",
    );
    assert_eq!(exit.evidence()["api_status"], 503);
    assert!(!quota_error(&error.to_string()));
    assert!(!error.to_string().contains("PRIVATE_PROVIDER_TEXT"));
}

fn args(provider: &str, stream: bool) -> Vec<String> {
    let mut cmd = Command::new("offline-never-executed");
    cli_request_mode(
        &mut cmd,
        provider,
        "chosen-model",
        "high",
        Path::new("/tmp/k3-scratch"),
        stream,
    )
    .unwrap();
    assert_eq!(cmd.get_envs().count(), 0);
    cmd.get_args()
        .map(|s| s.to_str().unwrap().to_owned())
        .collect()
}
fn golden(name: &str, actual: Vec<String>) {
    let all: Value =
        serde_json::from_str(include_str!("../../tests/fixtures/k3_args.json")).unwrap();
    assert_eq!(json!(actual), all[name]);
}
#[test]
fn k3a_09_codex_arguments_unchanged() {
    golden("codex", args("codex", false));
    golden("codex", args("codex", true));
}
#[test]
fn k3a_09_agy_arguments_unchanged() {
    golden("agy", args("agy", false));
    golden("agy", args("agy", true));
}
#[test]
fn k3a_09_claude_turn_arguments_unchanged() {
    golden("claude_turn", args("claude", false));
}
#[test]
fn k3a_09_claude_run_stream_arguments_unchanged() {
    golden("claude_stream", args("claude", true));
}

#[test]
fn k3a_volume_8000_pieces_are_linear_and_discard_only_partial_envelopes() {
    use std::io::Cursor;
    for piece in [" ", "safe-data-body!!"] {
        let mut p = crate::stream::DiscoveryPreview::default();
        let generation = p.begin("claude", "chat");
        let frame = |text: &str| {
            format!(
                "{}\n",
                json!({"type":"stream_event","padding":"x".repeat(300),"event":{"type":"content_block_delta","delta":{"type":"text_delta","text":text}}})
            )
        };
        let mut wire = frame("{\"reply\":\"");
        for _ in 0..8000 {
            wire.push_str(&frame(piece));
        }
        wire.push_str(&frame("\"}"));
        wire.push_str(&format!("{}\n",json!({"type":"result","is_error":false,"result":json!({"reply":piece.repeat(8000)}).to_string()})));
        let wire_bytes = wire.len();
        let start = Instant::now();
        let p = std::sync::Mutex::new(p);
        let retained = capture_discovery(
            Cursor::new(wire),
            Arc::default(),
            Some(&|b| p.lock().unwrap().push(generation, b)),
            "claude",
        )
        .unwrap();
        eprintln!(
            "K3a 8000 pieces, {} text bytes, {} observed bytes: {:?}",
            piece.len() * 8000,
            wire_bytes,
            start.elapsed()
        );
        assert_eq!(p.lock().unwrap().view()["state"], "complete");
        assert_eq!(String::from_utf8(retained).unwrap().lines().count(), 1);
    }
}

#[test]
fn k3a_late_credential_completion_never_releases_candidate_values() {
    use crate::stream::DiscoveryPreview;
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    let cases = [
        ["api", "Key: '", &"a".repeat(100), "9'"].concat(),
        ["postgres", "://u:", &"a".repeat(100), "@example.invalid/db"].concat(),
        format!(
            "{}.{}.{}",
            URL_SAFE_NO_PAD.encode(format!("{}{{\"alg\":\"HS256\"}}", " ".repeat(100))),
            URL_SAFE_NO_PAD.encode("{}"),
            URL_SAFE_NO_PAD.encode("x".repeat(30))
        ),
    ];
    for candidate in cases {
        assert!(crate::context::check_text(&candidate).is_err());
        let mut p = DiscoveryPreview::default();
        let g = p.begin("claude", "chat");
        for c in format!("{{\"reply\":\"{}", candidate.replace('"', "\\\"")).chars() {
            let frame = format!(
                "{}\n",
                json!({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":c.to_string()}}})
            );
            p.push(g, frame.as_bytes());
            assert!(!p.view()["text"].as_str().unwrap().contains(&"a".repeat(65)));
        }
        let final_frame = format!(
            "{}\n",
            json!({"type":"result","is_error":false,"result":json!({"reply":candidate}).to_string()})
        );
        p.push(g, final_frame.as_bytes());
        // K3b: a complete one-line assignment is hidden. Anything else still ends the reply.
        if candidate.starts_with("apiKey") {
            assert_eq!(p.view()["state"], "complete");
            assert_eq!(
                p.view()["text"],
                "[Omni: block hidden, possible credential]"
            );
        } else {
            assert_eq!(p.view()["state"], "unavailable");
        }
    }
}

#[test]
fn k3a_discovery_status_table_is_saved_with_only_redacted_exit_facts() {
    use std::os::unix::process::ExitStatusExt;
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut db = crate::store::Store::open(dir.path()).unwrap();
    for (code, reason) in [
        (401, "auth_required"),
        (403, "access_denied"),
        (404, "model_unavailable"),
        (400, "request_rejected"),
        (413, "request_rejected"),
        (422, "request_rejected"),
        (429, "quota"),
        (500, "overloaded"),
        (502, "overloaded"),
        (503, "overloaded"),
        (504, "overloaded"),
        (529, "overloaded"),
        (418, "provider_error"),
        (0, "provider_error"),
    ] {
        let thread = db
            .discovery_open(
                serde_json::from_value(
                    json!({"project":project,"provider":"claude","key":format!("status{code}")}),
                )
                .unwrap(),
            )
            .unwrap()["thread"]
            .as_i64()
            .unwrap();
        let crate::store::discovery::ResultStep::Pending(turn) = db
            .discovery_action(
                "v1.discovery_send",
                json!({"thread":thread,"version":0,"key":"send","text":"hello"}),
                true,
                None,
            )
            .unwrap()
        else {
            panic!("pending turn expected")
        };
        let stdout = format!(
            "{}\n{}\n",
            json!({"type":"stream_event","text":"Discuss rate limit PRIVATE_PROVIDER_TEXT"}),
            json!({"type":"result","is_error":true,"api_error_status":code,"result":"PRIVATE_PROVIDER_TEXT"})
        );
        let error = discovery_output(
            std::process::ExitStatus::from_raw(256),
            stdout.as_bytes(),
            b"",
            "claude",
        )
        .unwrap_err();
        assert!(!format!("{error:?}").contains("PRIVATE_PROVIDER_TEXT"));
        db.finish_discovery(&turn, &Err(error), false).unwrap();
        let read = db
            .discovery_read(serde_json::from_value(json!({"thread":thread})).unwrap())
            .unwrap();
        assert_eq!(read["entries"][0]["output"]["reason"], reason);
        assert_eq!(
            read["entries"][0]["output"]["exit"]["api_status"],
            if code == 0 { Value::Null } else { json!(code) }
        );
        assert!(!read.to_string().contains("PRIVATE_PROVIDER_TEXT"));
    }
}

#[test]
fn k3a_discovery_tool_frames_survive_capture_and_are_refused() {
    let wire = format!(
        "{}\n{}\n",
        json!({"type":"assistant","message":{"content":[{"type":"tool_use","name":"shell"}]}}),
        json!({"type":"result","is_error":false,"result":"{\"reply\":\"unsafe\"}"})
    );
    let retained =
        capture_discovery(std::io::Cursor::new(wire), Arc::default(), None, "claude").unwrap();
    assert!(
        parse_discovery_reply(
            "claude",
            std::str::from_utf8(&retained).unwrap(),
            retained.len()
        )
        .is_err()
    );
}

#[test]
fn k3a_capture_keeps_retained_limit_and_stops_at_observed_limit() {
    use std::{io::Cursor, sync::atomic::AtomicUsize};
    let frame = format!(
        "{}\n",
        json!({"type":"stream_event","padding":"x".repeat(300)})
    );
    let wire = frame.repeat(32 * 1024 * 1024 / frame.len() + 1);
    let observed = AtomicUsize::new(0);
    let overflow = Arc::new(AtomicBool::new(false));
    let error = capture_discovery(
        Cursor::new(wire),
        overflow.clone(),
        Some(&|b| {
            observed.fetch_add(b.len(), Ordering::Relaxed);
        }),
        "claude",
    )
    .unwrap_err();
    assert_eq!(error.to_string(), "Provider exceeded output limit");
    assert!(overflow.load(Ordering::Acquire));
    assert!(observed.load(Ordering::Relaxed) > 31 * 1024 * 1024);
    assert!(observed.load(Ordering::Relaxed) <= 32 * 1024 * 1024);
    let unknown = "{\"type\":\"unknown\"}\n".repeat(120000);
    let overflow = Arc::new(AtomicBool::new(false));
    assert!(capture_discovery(Cursor::new(unknown), overflow.clone(), None, "claude").is_err());
    assert!(overflow.load(Ordering::Acquire));
}
#[test]
fn k3a_malformed_preview_does_not_fail_valid_final_or_expose_debug_payload() {
    let mut p = crate::stream::DiscoveryPreview::default();
    let g = p.begin("claude", "chat");
    let wire = format!(
        "not-json\n{}",
        json!({"type":"result","is_error":false,"result":"{\"reply\":\"safe\"}"})
    );
    let p = std::sync::Mutex::new(p);
    let retained = capture_discovery(
        std::io::Cursor::new(wire),
        Arc::default(),
        Some(&|b| p.lock().unwrap().push(g, b)),
        "claude",
    )
    .unwrap();
    assert_eq!(p.lock().unwrap().view()["state"], "unavailable");
    assert_eq!(
        parse_discovery_reply(
            "claude",
            std::str::from_utf8(&retained).unwrap(),
            retained.len()
        )
        .unwrap(),
        "{\"reply\":\"safe\"}"
    );
}

#[test]
fn k3a_discovery_settings_are_scoped_to_claude_discovery_mode() {
    for provider in ["claude", "codex", "agy"] {
        let mut cmd = Command::new("offline-never-executed");
        cli_discovery_request_mode(
            &mut cmd,
            provider,
            "chosen-model",
            "high",
            Path::new("/tmp/k3-scratch"),
        )
        .unwrap();
        let actual = cmd
            .get_args()
            .map(|s| s.to_str().unwrap().to_owned())
            .collect::<Vec<_>>();
        let mut expected = args(provider, true);
        if provider == "claude" {
            expected.extend([
                "--settings".into(),
                r#"{"showThinkingSummaries":true}"#.into(),
            ]);
        }
        assert_eq!(actual, expected);
    }
}

#[test]
fn k3a_codex_agy_retained_malformed_lines_still_fail_the_turn() {
    for (provider, wire) in [
        (
            "codex",
            format!(
                "{}\n{}\n",
                json!({"type":"item.completed","item":{"type":"agent_message","text":"safe"}}),
                json!({"type":"turn.completed"})
            ),
        ),
        (
            "agy",
            format!(
                "{}\n",
                json!({"event":"result","result":{"status":"SUCCESS","response":"safe"}})
            ),
        ),
    ] {
        assert_eq!(
            parse_discovery_reply(provider, &wire, wire.len()).unwrap(),
            "safe"
        );
        for output in [
            format!("not-json\n{wire}"),
            format!("{wire}{{\"unfinished\":"),
            format!("{wire}not-json\n"),
        ] {
            let retained = capture_discovery(
                std::io::Cursor::new(&output),
                Arc::default(),
                None,
                provider,
            )
            .unwrap();
            assert_eq!(retained, output.as_bytes());
            assert!(
                parse_discovery_reply(
                    provider,
                    std::str::from_utf8(&retained).unwrap(),
                    retained.len()
                )
                .is_err()
            );
        }
    }
}

#[test]
fn k3b_discovery_envelope_can_hold_a_large_escaped_chat_reply() {
    let raw = json!({"reply":"\u{0001}".repeat(200*1024)}).to_string();
    let wire = json!({"type":"result","is_error":false,"result":raw}).to_string();
    assert_eq!(
        parse_discovery_reply("claude", &wire, wire.len()).unwrap(),
        raw
    );
}
