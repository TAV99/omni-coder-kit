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
            "aiza"
        ]
        .iter()
        .any(|needle| lower.contains(needle))
            && !aws_access_key(text)
            && !quoted_password(&lower)
            && !lower.lines().any(password_line),
        "Possible credential in input or output"
    );
    Ok(())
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
