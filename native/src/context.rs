//! Snapshot explicit, bounded inputs once before handing anything to a provider.
use anyhow::{Context, Result, ensure};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Component, Path},
};

const SOURCE_BYTES: usize = 32 * 1024;
pub(crate) const MAX_SKILLS: usize = 10;
pub(crate) const SKILL_BYTES: usize = 48 * 1024;
const MAX_FILES: usize = 32;

pub(crate) fn eligible(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    !name.starts_with('.')
        && !name.contains(['\\', ':'])
        && !name.chars().any(char::is_control)
        && ![
            "credential",
            "password",
            "secret",
            "token",
            "private_key",
            "api_key",
            "apikey",
            "id_rsa",
        ]
        .iter()
        .any(|needle| lower.contains(needle))
}

pub(crate) fn source_file(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|x| x.to_str()),
        Some(
            "rs" | "swift"
                | "go"
                | "py"
                | "java"
                | "kt"
                | "c"
                | "cpp"
                | "h"
                | "js"
                | "ts"
                | "tsx"
                | "mts"
                | "cts"
                | "jsx"
                | "mjs"
                | "cjs"
                | "html"
                | "css"
                | "md"
                | "txt"
                | "sql"
        )
    )
}

pub(crate) fn read_text(path: &Path, budget: &mut usize) -> Result<String> {
    #[cfg(target_os = "macos")]
    let nofollow = libc::O_NOFOLLOW_ANY;
    #[cfg(not(target_os = "macos"))]
    let nofollow = libc::O_NOFOLLOW;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(nofollow | libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    ensure!(
        meta.is_file() && meta.nlink() == 1,
        "Only regular files without hard links are allowed"
    );
    let mut text = String::new();
    file.take(*budget as u64 + 1).read_to_string(&mut text)?;
    ensure!(
        text.len() <= *budget,
        "Input exceeds the context budget. Select a smaller scope or fewer skills"
    );
    *budget -= text.len();
    ensure!(!text.contains('\0'), "Binary input is not supported");
    check_text(&text)?;
    Ok(text)
}

pub(super) fn check_text(text: &str) -> Result<()> {
    let lower = text.to_ascii_lowercase();
    ensure!(
        ![
            "private key-----",
            "api_key=",
            "password=",
            "sk-proj-",
            "sk-ant-",
            "github_pat_",
            "ghp_",
            "xoxb-",
            "api_key =",
            "api-key:",
            "password =",
            "access_token=",
            "aws_secret_access_key=",
            "aws_secret_access_key =",
            "aws_secret_access_key:",
            "aiza"
        ]
        .iter()
        .any(|needle| lower.contains(needle))
            && !bearer_header(text)
            && !credential_formats(text)
            && !aws_access_key(text)
            && !quoted_password(&lower)
            && !lower.lines().any(password_line),
        "Possible credential in input or output"
    );
    Ok(())
}

fn placeholder(value: &str) -> bool {
    let value = value.to_ascii_lowercase();
    value.contains("${")
        || value.starts_with('<')
        || value.contains("...")
        || [
            "your_",
            "your-",
            "replace_",
            "replace-",
            "change_me",
            "changeme",
            "example",
            "placeholder",
        ]
        .iter()
        .any(|p| value.contains(p))
        || matches!(
            value.as_str(),
            "password" | "postgres" | "secret" | "token" | "username" | "raw_secret" | "raw_token"
        )
}

fn bearer_header(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let prefix = "authorization: bearer ";
    lower.match_indices(prefix).any(|(i, _)| {
        let rest = text[i + prefix.len()..].trim_start_matches([' ', '\t']);
        if rest.starts_with("${") {
            return false;
        }
        let value = rest
            .split(|c: char| c.is_whitespace() || "\"'`,()[]{}".contains(c))
            .next()
            .unwrap_or_default();
        !value.is_empty() && !placeholder(value)
    })
}

fn assigned_value(value: &str) -> bool {
    value.chars().count() >= 16
        && value.bytes().any(|b| b.is_ascii_alphabetic())
        && value.bytes().any(|b| b.is_ascii_digit())
        && !placeholder(value)
}

fn credential_formats(text: &str) -> bool {
    let word = |c: char| c.is_ascii_alphanumeric() || c == '_';
    let lower = text.to_ascii_lowercase();
    for key in [
        "secret_key",
        "client_secret",
        "clientsecret",
        "secretkey",
        "accesstoken",
        "authtoken",
        "privatekey",
        "apikey",
        "api_key",
        "api-key",
        "access_token",
        "auth_token",
        "private_key",
    ] {
        for (i, _) in lower.match_indices(key) {
            let rest = &text[i + key.len()..];
            // Prefixes such as DJANGO_ are allowed; suffixes such as _BASE_FILE and Id are not keys.
            if rest.starts_with(word) {
                continue;
            }
            let rest = rest
                .trim_start_matches(['\'', '"'])
                .trim_start_matches([' ', '\t']);
            let Some(rest) = rest.strip_prefix(['=', ':']) else {
                continue;
            };
            let line = rest
                .trim_start_matches([' ', '\t'])
                .lines()
                .next()
                .unwrap_or_default()
                .trim_end();
            let value = if let Some(quote @ ('\'' | '"' | '`')) = line.chars().next() {
                let Some(end) = line[1..].find(quote) else {
                    continue;
                };
                &line[1..1 + end]
            } else {
                // Only complete data tokens qualify. Expressions, paths and code punctuation do not.
                if !line
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "_+/=~-".contains(c))
                {
                    continue;
                }
                line
            };
            if assigned_value(value) {
                return true;
            }
        }
    }
    for prefix in [
        "sk_live_", "rk_live_", "xoxp-", "glpat-", "gho_", "ghu_", "ghs_", "ghr_", "npm_",
    ] {
        for (i, _) in text.match_indices(prefix) {
            if i > 0 && text[..i].ends_with(word) {
                continue;
            }
            let tail = &text[i + prefix.len()..];
            let end = tail
                .find(|c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-')
                .unwrap_or(tail.len());
            if assigned_value(&tail[..end]) {
                return true;
            }
        }
    }
    for (i, _) in lower.match_indices("bearer ") {
        if i > 0 && lower[..i].ends_with(word) {
            continue;
        }
        let rest = text[i + 7..].trim_start();
        let end = rest
            .find(|c: char| !c.is_ascii_alphanumeric() && !"-_.~+/=".contains(c))
            .unwrap_or(rest.len());
        if assigned_value(&rest[..end]) {
            return true;
        }
    }
    for (i, _) in text.match_indices("://") {
        let scheme = text[..i]
            .rsplit(|c: char| !c.is_ascii_alphanumeric() && !"+-.".contains(c))
            .next()
            .unwrap_or("");
        if !scheme.starts_with(|c: char| c.is_ascii_alphabetic()) {
            continue;
        }
        let authority = text[i + 3..]
            .split(|c: char| c.is_whitespace() || "/?#\"'<>".contains(c))
            .next()
            .unwrap_or("");
        if let Some((userinfo, host)) = authority.rsplit_once('@')
            && !host.is_empty()
            && let Some((_, password)) = userinfo.split_once(':')
        {
            // Decode percent escapes before measuring and recognizing placeholders;
            // preserve literal plus/ampersand rather than treating them as form syntax.
            let form = format!("p={}", password.replace('+', "%2B").replace('&', "%26"));
            let password = url::form_urlencoded::parse(form.as_bytes())
                .next()
                .expect("one value")
                .1;
            if password.chars().count() >= 8 && !placeholder(&password) {
                return true;
            }
        }
    }
    // Require decodable JSON header/claims, not merely three dotted identifiers.
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    text.split(|c: char| !c.is_ascii_alphanumeric() && !"-_.".contains(c))
        .any(|token| {
            let mut parts = token.split('.');
            let (Some(header), Some(claims), Some(signature)) =
                (parts.next(), parts.next(), parts.next())
            else {
                return false;
            };
            if parts.next().is_some() || signature.len() < 16 {
                return false;
            }
            let json = |part: &str| {
                URL_SAFE_NO_PAD
                    .decode(part)
                    .ok()
                    .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            };
            json(header).is_some_and(|v| v["alg"].is_string())
                && json(claims).is_some_and(|v| v.is_object())
                && URL_SAFE_NO_PAD.decode(signature).is_ok()
        })
}

// Long-term (AKIA) and temporary (ASIA) access key IDs: four letters and 16
// uppercase letters or digits, standing alone.
fn aws_access_key(text: &str) -> bool {
    let b = text.as_bytes();
    let word = |i: usize| b.get(i).is_some_and(u8::is_ascii_alphanumeric);
    b.windows(20).enumerate().any(|(i, w)| {
        (w.starts_with(b"AKIA") || w.starts_with(b"ASIA"))
            && w[4..]
                .iter()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
            && (i == 0 || !word(i - 1))
            && !word(i + 20)
    })
}

// `password: "value"` anywhere, including JSON and object literals. An empty
// string is a placeholder.
fn quoted_password(lower: &str) -> bool {
    lower.match_indices("password").any(|(i, key)| {
        let rest = lower[i + key.len()..].trim_start_matches(['"', '\'']);
        let Some(rest) = rest.trim_start().strip_prefix(':') else {
            return false;
        };
        let mut chars = rest.trim_start().chars();
        matches!(chars.next(), Some(q @ ('"' | '\'' | '`')) if chars.next().is_some_and(|c| c != q))
    })
}

// A YAML or properties line such as `db_password: value`. Type annotations
// (`password: String,`, `password: str`), placeholders (`${VAR}`) and prose
// with spaces are left alone.
fn password_line(line: &str) -> bool {
    const TYPES: [&str; 14] = [
        "str",
        "string",
        "bool",
        "boolean",
        "int",
        "integer",
        "number",
        "bytes",
        "any",
        "unknown",
        "none",
        "null",
        "object",
        "secretstr",
    ];
    let line = line.trim_start();
    let line = line.strip_prefix("- ").unwrap_or(line);
    let end = line
        .find(|c: char| !(c.is_ascii_alphanumeric() || "_.-".contains(c)))
        .unwrap_or(line.len());
    let key = &line[..end];
    let Some(value) = line[end..].trim_start().strip_prefix(':') else {
        return false;
    };
    let value = value.trim();
    (key.ends_with("password") || key.ends_with("passwd"))
        && value.starts_with(|c: char| c.is_ascii_alphanumeric())
        && !value.contains(|c: char| c.is_whitespace() || "<>()[]{}&|,;".contains(c))
        && !TYPES.contains(&value)
}

pub(crate) fn check_edit(text: &str, max_bytes: usize) -> Result<()> {
    ensure!(
        !text.trim().is_empty()
            && text.len() <= max_bytes
            && !text.contains('\0')
            && !text
                .lines()
                .any(|l| ["<<<<<<<", "|||||||", "=======", ">>>>>>>"]
                    .iter()
                    .any(|s| l.trim_start().starts_with(s))),
        "Invalid file or unresolved conflict markers"
    );
    check_text(text)
}

pub(crate) fn checked_path(root: &Path, relative: &Path) -> Result<std::path::PathBuf> {
    let mut path = root.to_owned();
    for component in relative.components() {
        ensure!(
            matches!(component, Component::Normal(_)),
            "Select a project-relative path"
        );
        path.push(component);
        ensure!(
            !path.symlink_metadata()?.is_symlink(),
            "Links in context paths are forbidden"
        );
    }
    Ok(path)
}

pub(crate) fn skill_name(name: &str) -> bool {
    crate::label(name) && name.is_ascii() && !name.contains(' ')
}

pub(crate) fn read_skill(root: &Path, skill: &str, budget: &mut usize) -> Result<String> {
    ensure!(skill_name(skill), "Invalid skill name");
    let relative = Path::new(".agents/skills").join(skill).join("SKILL.md");
    let file =
        checked_path(root, &relative).with_context(|| format!("Cannot load skill {skill}"))?;
    let text = read_text(&file, budget)?;
    ensure!(!text.trim().is_empty(), "Empty skill {skill}");
    Ok(text)
}

pub(super) fn load(
    project: &Path,
    permission: &str,
    scope: &str,
    skills: &[String],
) -> Result<String> {
    ensure!(
        matches!(permission, "prompt" | "read" | "propose" | "edit"),
        "Unsupported permission"
    );
    ensure!(
        permission != "prompt" || scope.is_empty(),
        "Prompt-only agents cannot read a scope"
    );
    let root = project.canonicalize()?;
    ensure!(root.is_dir(), "Choose a project folder");
    let mut skill_text = BTreeMap::new();
    let mut budget = SKILL_BYTES;
    for skill in skills {
        skill_text.insert(skill, read_skill(&root, skill, &mut budget)?);
    }

    let mut files = BTreeMap::new();
    if !scope.is_empty() {
        let relative = Path::new(scope);
        ensure!(
            relative.iter().all(|c| c.to_str().is_some_and(eligible)),
            "Disallowed scope"
        );
        let mut pending = vec![checked_path(&root, relative)?];
        let mut remaining = SOURCE_BYTES;
        let mut visited = 0;
        while let Some(path) = pending.pop() {
            let meta = path.symlink_metadata()?;
            if meta.is_dir() {
                for entry in fs::read_dir(&path)? {
                    visited += 1;
                    ensure!(
                        visited <= 256,
                        "Choose a smaller scope (up to 256 directory entries)"
                    );
                    let entry = entry?;
                    if !entry.file_name().to_str().is_some_and(eligible) {
                        continue;
                    }
                    let kind = entry.file_type()?;
                    if kind.is_dir() || kind.is_file() && source_file(&entry.path()) {
                        pending.push(entry.path());
                    }
                }
            } else if meta.is_file() && source_file(&path) {
                ensure!(
                    files.len() < MAX_FILES,
                    "Choose a scope with at most {MAX_FILES} text files"
                );
                let name = path.strip_prefix(&root)?.to_owned();
                files.insert(name, read_text(&path, &mut remaining)?);
            }
        }
        ensure!(!files.is_empty(), "Scope has no supported source files");
    }
    Ok(serde_json::json!({"skills":skill_text,"source":files}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;

    #[test]
    fn never_follow_links_or_select_sensitive_files() {
        let src = tempfile::tempdir().unwrap();
        let root = src.path();
        fs::create_dir(root.join("lib")).unwrap();
        fs::write(root.join("lib/ok.rs"), "fn foo() {}").unwrap();
        fs::write(root.join("lib/credentials.json"), "do not send").unwrap();
        fs::write(root.join("lib/.env"), "do not send").unwrap();
        fs::write(root.join("lib/password.txt"), "do not send").unwrap();
        fs::write(root.join("lib/x.rs"), "-----BEGIN PRIVATE KEY-----").unwrap();
        symlink(root.join("lib"), root.join("other")).unwrap();
        symlink(root.join("lib/password.txt"), root.join("lib/link.rs")).unwrap();
        for name in [
            "../escape",
            "/etc/passwd",
            ".",
            "other/ok.rs",
            "lib/credentials.json",
            "lib/.env",
            "lib/password.txt",
            "lib/link.rs",
            "lib/x.rs",
        ] {
            assert!(load(root, "read", name, &[]).is_err(), "{name}");
        }
        fs::remove_file(root.join("lib/x.rs")).unwrap();
        let context = load(root, "read", "lib", &[]).unwrap();
        assert!(context.contains("fn foo() {}"));
        assert!(!context.contains("do not send"));
        assert!(load(root, "prompt", "lib", &[]).is_err());
    }

    #[test]
    fn skills_require_exact_bounded_names() {
        let src = tempfile::tempdir().unwrap();
        let root = src.path();
        let skill = root.join(".agents/skills/review");
        fs::create_dir_all(&skill).unwrap();
        fs::write(skill.join("SKILL.md"), "Read thoroughly").unwrap();
        assert!(
            load(root, "prompt", "", &["review".into()])
                .unwrap()
                .contains("Read thoroughly")
        );
        assert!(load(root, "read", "", &["../review".into()]).is_err());
        assert!(load(root, "read", "", &["absent".into()]).is_err());
    }

    #[test]
    fn screen_aws_keys_and_colon_style_passwords() {
        let id = format!("AKIA{}", "X7".repeat(8));
        let temporary = format!("ASIA{}", "Q".repeat(16));
        for text in [
            format!("key = \"{id}\""),
            format!("{temporary}\n"),
            "aws_secret_access_key = abc".into(),
            "AWS_SECRET_ACCESS_KEY: abc".into(),
            "password: hunter2".into(),
            "  - db_password: s3cr3t".into(),
            "Passwd: abc".into(),
            r#"{"password": "abc"}"#.into(),
            "login(password: 'abc')".into(),
            "user:\n  password: abc==\n".into(),
        ] {
            assert!(check_text(&text).is_err(), "{text}");
        }
        for text in [
            format!("x{id}"),
            format!("{id}9"),
            "AKIA-not-a-key".into(),
            "os.environ[\"AWS_SECRET_ACCESS_KEY\"]".into(),
            "    password: String,".into(),
            "password: str".into(),
            "password: Optional[str] = None".into(),
            "password: ${DB_PASSWORD}".into(),
            "Password: enter your account password".into(),
            r#"{"password": ""}"#.into(),
            "let password: String".into(),
            "password?: string;".into(),
        ] {
            assert!(check_text(&text).is_ok(), "{text}");
        }
    }

    #[test]
    fn fail_closed_on_oversize_instead_of_silently_truncating_files() {
        let src = tempfile::tempdir().unwrap();
        fs::write(src.path().join("test.rs"), "a".repeat(128 * 1024)).unwrap();
        assert!(load(src.path(), "propose", "test.rs", &[]).is_err());
    }
}

#[cfg(test)]
mod sec1_tests {
    use super::*;

    fn value() -> String {
        ["Abcdef012345", "6789QwertyUiop", "9876543210"].concat()
    }
    #[test]
    fn sec1_ordinary_source_control() {
        for text in [
            "client_secret",
            "apiKey: string",
            "client_secret: String",
            "apiKey: ''",
            "apiKey: process.env.X",
            "client_secret: ${VAR}",
            "postgres://localhost/db",
            "Mention user:password@host in prose",
            "SECRET_KEY = ''",
            "SECRET_KEY = os.environ[\"SECRET_KEY\"]",
            "SECRET_KEY = env(\"SECRET_KEY\")",
            "client_secret: \"YOUR_CLIENT_SECRET\"",
            "apiKey: \"<your-api-key>\"",
            "Authorization: Bearer ${TOKEN}",
            "Bearer token authentication is required",
            "postgres://postgres:postgres@localhost:5432/app",
            "postgres://user:password@localhost/db",
            "postgres://user:RAW_SECRET@example.invalid/db",
            "postgres://user:%24%7BTOKEN%7D@localhost/db",
            "postgres://user:%70%61%73%73@localhost/db",
            "https://example.com/a:b@c",
            "sk_live_...",
            "ghostly_thing",
            "xoxp-",
        ] {
            assert!(check_text(text).is_ok(), "ordinary source rejected: {text}");
        }
    }
    macro_rules! credential_case {
        ($name:ident, $sample:expr) => {
            #[test]
            fn $name() {
                assert!(
                    check_text(&$sample).is_err(),
                    "credential format passed the screen"
                );
            }
        };
    }
    credential_case!(
        sec1_django,
        format!("{} = '{}'", ["SECRET", "_KEY"].concat(), value())
    );
    credential_case!(sec1_stripe_sk, ["sk_", "live_", &value()].concat());
    credential_case!(sec1_stripe_rk, ["rk_", "live_", &value()].concat());
    credential_case!(
        sec1_database_url,
        ["postgres://", "alice:", &value(), "@example.invalid/db"].concat()
    );
    credential_case!(
        sec1_client_secret,
        format!("{}: '{}'", ["client", "_secret"].concat(), value())
    );
    credential_case!(sec1_slack_user, ["xox", "p-", &value()].concat());
    credential_case!(sec1_gitlab, ["gl", "pat-", &value()].concat());
    credential_case!(sec1_github_oauth, ["gh", "o_", &value()].concat());
    credential_case!(sec1_github_user, ["gh", "u_", &value()].concat());
    credential_case!(sec1_github_server, ["gh", "s_", &value()].concat());
    credential_case!(sec1_github_refresh, ["gh", "r_", &value()].concat());
    credential_case!(sec1_npm, ["np", "m_", &value()].concat());
    credential_case!(sec1_jwt, {
        use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
        [
            URL_SAFE_NO_PAD.encode(r#"{"alg":"HS256","typ":"JWT"}"#),
            URL_SAFE_NO_PAD.encode(r#"{"sub":"fixture","iat":1234567890}"#),
            URL_SAFE_NO_PAD.encode(value()),
        ]
        .join(".")
    });
    credential_case!(
        sec1_api_key,
        format!("{}: '{}'", ["api", "Key"].concat(), value())
    );
    credential_case!(
        sec1_bearer,
        ["const header = 'Bear", "er ", &value(), "';"].concat()
    );
}

#[cfg(test)]
mod sec1_value_tests {
    use super::*;
    #[test]
    fn assigned_values_require_sixteen_characters_letters_and_digits() {
        let value = ["Ab12", "Cd34", "Ef56", "Gh78"].concat();
        for key in ["SECRET_KEY", "client_secret", "apiKey"] {
            assert!(check_text(&format!("{key}: '{}'", &value[..15])).is_ok());
            assert!(check_text(&format!("{key}: '{}'", "a".repeat(20))).is_ok());
            assert!(check_text(&format!("{key}: '{}'", "1".repeat(20))).is_ok());
            assert!(check_text(&format!("{key}: '{value}'")).is_err());
        }
    }
    #[test]
    fn url_password_length_is_measured_after_percent_decoding() {
        for (password, refused) in [
            ("abcdefg", false),
            ("abcdefgh", true),
            ("%61%62%63%64", false),
            ("%61%62%63%64%65%66%67%68", true),
        ] {
            assert_eq!(
                check_text(&format!("postgres://fixture:{password}@example.invalid/db")).is_err(),
                refused
            );
        }
    }
}

#[cfg(test)]
mod sec1_review_tests {
    use super::*;
    fn value() -> String {
        ["Ab12", "Cd34", "Ef56", "Gh78"].concat()
    }
    #[test]
    fn prefixed_and_additional_credential_names_are_screened() {
        for key in [
            "STRIPE_SECRET_KEY",
            "DJANGO_SECRET_KEY",
            "googleApiKey",
            "GOOGLE_CLIENT_SECRET",
            "api_key",
            "api-key",
            "access_token",
            "auth_token",
            "private_key",
        ] {
            for key in [
                key.to_owned(),
                key.to_ascii_lowercase(),
                key.to_ascii_uppercase(),
            ] {
                assert!(
                    check_text(&format!("{key}: '{}'", value())).is_err(),
                    "{key}"
                );
            }
        }
    }
    #[test]
    fn unquoted_credentials_are_screened_only_for_one_token_to_line_end() {
        for key in [
            "client_secret",
            "secret_key",
            "auth_token",
            "private_key",
            "api_key",
            "api-key",
            "access_token",
        ] {
            for separator in ["=", ": "] {
                assert!(
                    check_text(&format!("{key}{separator}{}", value())).is_err(),
                    "{key}"
                );
                assert!(check_text(&format!("{key}{separator}{}_+/=~-", value())).is_err());
                for suffix in [",", ";", ".", "]", ")", "}", " trailing prose"] {
                    let text = format!("{key}{separator}{}{suffix}", value());
                    let legacy = (key == "api_key" || key == "access_token") && separator == "="
                        || key == "api-key" && separator == ": ";
                    assert_eq!(check_text(&text).is_err(), legacy, "{key} and {suffix}");
                }
            }
        }
    }
    #[test]
    fn credential_references_and_paths_are_ordinary_source() {
        for text in [
            "secretKeyRef: my-app-2-credentials",
            "api_key: str",
            "accessToken: session.accessToken",
            "apiKeyId: 'abc'",
            "private_key: ./certs/dev-key-2024.pem",
            "SECRET_KEY_BASE_FILE = \"/run/secrets/key_base_01\"",
        ] {
            assert!(check_text(text).is_ok(), "{text}");
        }
    }
    #[test]
    fn authorization_bearer_header_is_strict_except_for_placeholders() {
        for value in ["synthetic", "!", "a.b", "a b", "a", "0"] {
            let text = ["Authorization: Bear", "er ", value].concat();
            assert!(check_text(&text).is_err());
        }
        for value in ["", "${TOKEN}", "<your-token>", "YOUR_TOKEN"] {
            let text = ["Authorization: Bear", "er ", value].concat();
            assert!(check_text(&text).is_ok());
        }
        assert!(check_text("Bearer token authentication is required").is_ok());
    }
}

#[cfg(test)]
mod sec1_final_review_tests {
    use super::*;
    #[test]
    fn all_head_needles_still_refuse_short_values() {
        for needle in [
            "private key-----",
            "api_key=",
            "password=",
            "authorization: bearer ",
            "sk-proj-",
            "sk-ant-",
            "github_pat_",
            "ghp_",
            "xoxb-",
            "api_key =",
            "api-key:",
            "password =",
            "access_token=",
            "aws_secret_access_key=",
            "aws_secret_access_key =",
            "aws_secret_access_key:",
            "aiza",
        ] {
            assert!(
                check_text(&format!("{needle}hunter2")).is_err(),
                "lost HEAD needle {needle:?}"
            );
        }
        // Legacy rules remain strict even on expressions that resemble source code.
        assert!(check_text("api_key = get_api_key_from_vault2()").is_err());
    }
    #[test]
    fn bearer_header_uses_only_the_first_token() {
        assert!(check_text("curl -H 'Authorization: Bearer hunter2' https://example.com").is_err());
        assert!(check_text("curl -H 'Authorization: Bearer ${TOKEN}' https://example.com").is_ok());
    }
    #[test]
    fn camel_case_credentials_are_screened_but_references_pass() {
        let value = ["Ab12", "Cd34", "Ef56", "Gh78"].concat();
        for key in [
            "clientSecret",
            "secretKey",
            "accessToken",
            "authToken",
            "privateKey",
        ] {
            assert!(check_text(&format!("{key}: '{value}'")).is_err(), "{key}");
        }
        for text in [
            "accessToken: session.accessToken",
            "secretKeyRef: my-app-2-credentials",
        ] {
            assert!(check_text(text).is_ok(), "{text}");
        }
    }
}
