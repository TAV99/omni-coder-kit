//! SEC2: a credential hides its whole block and every block that repeats its value.
//! Written by the reviewer before the change. Do not weaken a case to make it pass.
use super::*;
const S: &str = "ZQ9SECRETPART7";
const MARK: &str = "[Omni: block hidden, possible credential]";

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

/// The 28 replies of SECURITY-REVIEW-2026-12-25. The flag marks the one whose
/// secret stands before the credential line, so live text may show it first.
fn review_cases() -> Vec<(bool, String)> {
    let mut cases = vec![(true, format!("Your password is {S} here.\npassword={S}"))];
    cases.extend(
        [
            format!("DB_PASSWORD={S}\nThen log in with {S} as root."),
            format!("DB_PASSWORD={S}\n\nRun mysql -u root -p{S} now"),
            format!("password: {S}\nhost: localhost\nurl: admin/{S}@db"),
            format!("password = \"abc4711\"\npassword += \"{S}\""),
            format!("password = \"abc4711\";\npassword.push_str(\"{S}\");"),
            format!("password = \"abc4711\";\nstrcat(password, \"{S}\");"),
            format!("password = 'abc4711'\npassword << '{S}'"),
            format!("$password = 'abc4711';\n$password .= '{S}';"),
            format!("const password = function () {{\n  return \"{S}\";\n}};"),
            format!("const password = (function () {{\n  const v = \"{S}\";\n  return v;\n}})();"),
            format!("let password = match get(k) {{\n    Some(v) => v,\n    None => \"{S}\",\n}};"),
            format!("val password = when (env) {{\n    PROD -> \"{S}\"\n}}"),
            format!("if (password == null) {{\n  password2(\"{S}\");\n}}"),
            format!("password = [[abc4711\nsecond {S} words\n]]"),
            format!("password=(abc4711\nsecond {S} words)"),
            format!("password = %w[abc4711\nsecond {S} words]"),
            format!("password = \"abc4711\" & _\nChr(\"{S}\")"),
            format!("Use password=correct\nhorse {S} staple"),
            format!("DB_PASSWORD=hunter4711\nJWT_SECRET={S}"),
            format!("DB_PASSWORD=hunter4711\nSMTP_PASS={S}"),
            format!("DB_PASSWORD=hunter4711\nSESSION_TOKEN={S}"),
            format!("DB_PASSWORD=hunter4711\nENCRYPTION_KEY={S}"),
            format!("DB_PASSWORD=hunter4711\nROOT_PASSWD={S}"),
            format!("DB_PASSWORD=hunter4711\nSTRIPE_API_KEY: {S}"),
            format!("password=hunter4711\npassword := \"{S}\""),
            format!("db_password: hunter4711\napi_password:\n  {S}"),
            format!("password = 'hunter4711'\nIDENTIFIED BY '{S}'"),
        ]
        .map(|text| (false, text)),
    );
    assert_eq!(cases.len(), 28);
    cases
}

#[test]
fn sec2_review_replies_keep_no_secret_plain_or_fenced() {
    let mut wrong = Vec::new();
    for (_, text) in review_cases() {
        for text in [
            text.clone(),
            format!("Try this:\n```sh\n{text}\n```\nDone, restart it."),
            text.replace('\n', "\r\n"),
        ] {
            match discovery::screen_reply(&text) {
                Ok((out, masked)) if !out.contains(S) && out.contains(MARK) && masked > 0 => {
                    crate::context::check_text(&out).unwrap();
                }
                _ => wrong.push(text),
            }
        }
    }
    assert!(wrong.is_empty(), "{} replies: {wrong:#?}", wrong.len());
}

#[test]
fn sec2_review_replies_never_show_live_or_reach_the_database() {
    for (before, text) in review_cases() {
        crate::store::discovery::tests::assert_credential_storage(&text, S);
        let raw = json!({"reply":text}).to_string();
        for cut in (0..=raw.len()).filter(|&i| raw.is_char_boundary(i)) {
            let mut p = DiscoveryPreview::default();
            let g = p.begin("claude", "chat");
            for piece in [&raw[..cut], &raw[cut..]] {
                p.push(g, &delta(piece));
                assert!(before || !p.view().to_string().contains(S), "{text} {cut}");
            }
            p.push(g, &final_frame(&raw));
            assert!(!p.view().to_string().contains(S), "{text} {cut}");
            assert!(p.view()["text"].as_str().unwrap().contains(MARK), "{text}");
        }
    }
}

#[test]
fn sec2_only_the_blocks_that_need_it_are_hidden() {
    for (text, expected, count) in [
        ("Before\n\nDB_PASSWORD=hunter4711\nDB_HOST=x\n\nAfter it.".to_owned(), format!("Before\n\n{MARK}\n\nAfter it."), 1),
        ("One:\n```\nport=80\n```\nTwo:\n```\nDB_PASSWORD=hunter4711\n\nJWT_SECRET=abc\n```\nEnd.".into(),
         format!("One:\n```\nport=80\n```\nTwo:\n{MARK}\nEnd."), 1),
        ("~~~\npassword=hunter4711\n```\nstill inside\n~~~\nEnd.".into(), format!("{MARK}\nEnd."), 1),
        ("````\n```\npassword=hunter4711\n```\ninside\n````\nEnd.".into(), format!("{MARK}\nEnd."), 1),
        // An unclosed fence runs to the end, as in a partial reply.
        ("Start.\n```\npassword=hunter4711\n\nmore text here".into(), format!("Start.\n{MARK}"), 1),
        // An open bracket keeps the block open over a blank line.
        (format!("password = [\n  'hunter4711',\n\n  '{S}'\n]\n\nAfter it."), format!("{MARK}\n\nAfter it."), 1),
        ("a) one\nb) two\npassword=hunter4711\n\nAfter it.".into(), format!("{MARK}\n\nAfter it."), 1),
        // The value is hidden wherever it returns, before or after.
        ("Use hunter4711 now.\n\nFine.\n\npassword='hunter4711'\n\n```\nmysql -phunter4711\n```".into(),
         format!("{MARK}\n\nFine.\n\n{MARK}\n\n{MARK}"), 3),
        ("password='ab,cd;ef'\n\nType ab,cd;ef there.\n\nFine.".into(), format!("{MARK}\n\n{MARK}\n\nFine."), 2),
        // Inline triple backticks do not open a fence.
        ("```x``` is code\n\npassword=hunter4711\n\nAfter it.".into(), format!("```x``` is code\n\n{MARK}\n\nAfter it."), 1),
    ] {
        let got = discovery::screen_reply(&text).unwrap_or_else(|_| panic!("refused {text}"));
        assert_eq!(got, (expected, count), "{text}");
    }
}

#[test]
fn sec2_other_credentials_still_refuse_even_inside_a_hidden_block() {
    let token = format!("gh{}_{}", "p", "a1B2".repeat(9));
    let aws = format!("AK{}{}", "IA", "X7".repeat(8));
    for other in [
        token,
        aws,
        format!("Authorization: Bearer {}", "a1B2".repeat(6)),
        format!("-----BEGIN PRIVATE {}-----", "KEY"),
        "postgres://admin:hunter4711x@db.local/x".into(),
    ] {
        for text in [
            format!("password=hunter4711\n{other}"),
            format!("```\npassword=hunter4711\n\n{other}\n```"),
            format!("password=hunter4711\n\n{other}"),
            format!("{other}\n\npassword=hunter4711"),
        ] {
            assert!(discovery::screen_reply(&text).is_err(), "{text}");
        }
    }
}

#[test]
fn sec2_long_replies_are_screened_in_linear_time() {
    let limit = std::time::Duration::from_secs(if cfg!(debug_assertions) { 20 } else { 1 });
    let size = 2 * 1024 * 1024;
    let same = "#password=x\n".repeat(size / 12);
    let spaced = "password=x\n\n".repeat(size / 12);
    let (mut distinct, mut n) = (String::new(), 0);
    while distinct.len() < size {
        distinct.push_str(&format!("password=value{n:07}\n\n"));
        n += 1;
    }
    for text in [&same, &spaced, &distinct] {
        let start = std::time::Instant::now();
        let out = discovery::screen_reply(text);
        assert!(start.elapsed() < limit, "{:?}", start.elapsed());
        // More than 64 different values refuse.
        assert_eq!(out.is_err(), std::ptr::eq(text, &distinct));
    }
}

#[test]
fn sec2_a_quoted_value_is_known_whole_whatever_follows_it() {
    for (line, value) in [
        ("const password = 'ab,cd;ef';", "ab,cd;ef"),
        ("  \"password\": \"ab(cd)ef\",", "ab(cd)ef"),
        ("password='ab;cd;ef' # note", "ab;cd;ef"),
        ("export password=ab.c=d;", "ab.c=d"),
        ("password = \"ab\\\"cd;ef\";", "ab\\\"cd;ef"),
    ] {
        let text = format!("{line}\n\nType {value} there.\n\nFine.");
        let got = discovery::screen_reply(&text).unwrap();
        assert_eq!(got, (format!("{MARK}\n\n{MARK}\n\nFine."), 2), "{line}");
    }
}

#[test]
fn sec2_indented_text_after_a_blank_line_belongs_to_the_hidden_block() {
    for text in [
        format!("password: hunter4711\n\n\tmore {S} words\n\nFine."),
        format!("password = 'hunter4711'\n\n  + '{S}'\n\n  + '{S}'\n\nFine."),
        format!("password = 'hunter4711'\n \t\r\n\r\n  .concat('{S}')\n\nFine."),
    ] {
        let (out, _) = discovery::screen_reply(&text).unwrap();
        assert!(!out.contains(S) && out.ends_with("\n\nFine."), "{out}");
    }
    // Indentation joins only what follows a hidden block.
    let (out, count) =
        discovery::screen_reply("One.\n\n  two\n\npassword=hunter4711\n\nThree.\n\n  four")
            .unwrap();
    assert_eq!(
        (out, count),
        (format!("One.\n\n  two\n\n{MARK}\n\nThree.\n\n  four"), 1)
    );
}
