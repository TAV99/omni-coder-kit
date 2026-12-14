//! Use the signed-in GitHub CLI from a private directory. No repository config,
// model credentials, caller-provided access tokens or browser prompts.
use super::*;
use crate::provider::capture_process;
use std::{env, process::Command, sync::atomic::AtomicBool, time::Duration};

pub(super) struct Local;

fn command(tool: Tool, dir: &Path, home: &Path) -> Result<Command> {
    ensure!(home.is_absolute(), "Expected an absolute home directory");
    let bin = [
        home.join(".local/bin"),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
        "/usr/bin".into(),
    ]
    .into_iter()
    .find(|path| path.is_absolute() && path.join("gh").is_file())
    .context("GitHub CLI not installed")?;
    let mut cmd = Command::new(match tool {
        Tool::Git => PathBuf::from("/usr/bin/git"),
        Tool::Gh => bin.join("gh"),
    });
    cmd.current_dir(dir)
        .env_clear()
        .env("HOME", home)
        .env(
            "PATH",
            env::join_paths([bin, PathBuf::from("/usr/bin"), PathBuf::from("/bin")])?,
        )
        .env("GH_HOST", "github.com")
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .env("GH_NO_EXTENSION_UPDATE_NOTIFIER", "1")
        .env("GH_PAGER", "cat")
        .env("GH_BROWSER", "/usr/bin/false")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_ALLOW_PROTOCOL", "https")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env(
            "GIT_CEILING_DIRECTORIES",
            dir.parent().context("Missing scratch parent")?,
        );
    if tool == Tool::Git {
        cmd.args([
            "-c",
            "credential.helper=!gh auth git-credential",
            "-c",
            "http.followRedirects=false",
        ]);
    }
    Ok(cmd)
}

impl Cli for Local {
    fn run(&self, tool: Tool, args: &[&str], input: &str) -> Result<String> {
        let scratch = crate::private_scratch()?;
        let home = PathBuf::from(env::var_os("HOME").context("Missing HOME")?);
        let mut cmd = command(tool, scratch.path(), &home)?;
        cmd.args(args);
        let (status, out, _) =
            capture_process(cmd, input, &AtomicBool::new(false), Duration::from_secs(25)).map_err(
                |_| anyhow::anyhow!("GitHub CLI or Git transport unavailable or timed out"),
            )?;
        ensure!(
            status.success(),
            "GitHub CLI or Git failed. Check CLI sign-in, repository and permissions"
        );
        String::from_utf8(out).context("Invalid GitHub response encoding")
    }
}

#[cfg(test)]
#[test]
fn isolated_cli_accepts_stdin_and_disables_interactive_helpers() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let bin = home.join(".local/bin");
    fs::create_dir_all(&bin).unwrap();
    let gh = bin.join("gh");
    fs::write(
        &gh,
        r#"#!/bin/sh
set -eu
test "$GH_HOST" = github.com
test "$GH_PROMPT_DISABLED" = 1
test "$GH_BROWSER" = /usr/bin/false
test "$GIT_ALLOW_PROTOCOL" = https
test "$GIT_CONFIG_GLOBAL" = /dev/null
test "$GIT_TERMINAL_PROMPT" = 0
test "$#" = 2
test "$1" = --body-file
test "$2" = -
cat
"#,
    )
    .unwrap();
    fs::set_permissions(&gh, fs::Permissions::from_mode(0o700)).unwrap();
    let scratch = crate::private_scratch().unwrap();
    let mut cmd = command(Tool::Gh, scratch.path(), &home).unwrap();
    cmd.args(["--body-file", "-"]);
    let (status, out, _) = capture_process(
        cmd,
        "reviewed\ntext",
        &AtomicBool::new(false),
        Duration::from_secs(3),
    )
    .unwrap();
    assert!(status.success());
    assert_eq!(out, b"reviewed\ntext");
    let git = command(Tool::Git, scratch.path(), &home).unwrap();
    assert!(
        git.get_args()
            .any(|s| s == "credential.helper=!gh auth git-credential")
    );
}
