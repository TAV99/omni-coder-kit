pub(crate) mod catalog;
mod check;
mod guard;
use crate::{Agent, ProviderInfo};
use anyhow::{Context, Result, bail, ensure};
pub(crate) use check::{CliStatusRow, check_one, cli_status, scan_models};
pub use guard::provider_owner;
use serde_json::{Value, json};
use std::{
    env,
    io::{Read, Write},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

const MAX_OUTPUT: u64 = 2 * 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(180);

fn binary(provider: &str) -> Result<PathBuf> {
    ensure!(
        matches!(provider, "codex" | "claude" | "agy"),
        "Unknown provider"
    );
    let home = PathBuf::from(env::var_os("HOME").context("No home directory")?);
    let mut dirs = vec![
        home.join(".local/bin"),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
    ];
    dirs.extend(
        env::split_paths(&env::var_os("PATH").unwrap_or_default()).filter(|p| p.is_absolute()),
    );
    // Finder does not normally inherit the user's shell or nvm configuration.
    if let Ok(versions) = std::fs::read_dir(home.join(".nvm/versions/node")) {
        let mut bins: Vec<_> = versions.flatten().map(|v| v.path().join("bin")).collect();
        bins.sort();
        dirs.extend(bins.into_iter().rev());
    }
    dirs.into_iter()
        .map(|p| p.join(provider))
        .find(|p| p.is_file())
        .with_context(|| format!("{provider} CLI not found"))?
        .canonicalize()
        .map_err(Into::into)
}

pub(crate) fn installed(provider: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    binary(provider)
        .ok()
        .and_then(|p| p.metadata().ok())
        .is_some_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

pub(crate) fn probe_version(provider: &str, cancel: &AtomicBool) -> Result<String> {
    let (cmd, owner) = guard::command(provider, "", "", "probe")?;
    execute_observed(cmd, "", cancel, Duration::from_secs(4), None, Some(owner))
}

fn display_version(text: &str) -> Result<(String, bool)> {
    let full = text.trim();
    let first = full.lines().next().context("No CLI version returned")?;
    crate::context::check_text(first)?;
    ensure!(
        !first.chars().any(char::is_control),
        "Unexpected CLI version output"
    );
    let eligible = full == first && crate::worker::providers::valid_pin(full);
    Ok((first.chars().take(64).collect(), eligible))
}

// I5B reproduced the Claude failure only for isolated editors. The AGY
// minimum is an editor compatibility policy, not a sign-in verdict.
pub(crate) fn editor_issue(provider: &str, version: &str) -> Option<&'static str> {
    match provider {
        "claude" if matches!(version, "2.1.347" | "2.1.347 (Claude Code)") => Some(
            "Claude Code 2.1.347 failed isolated editing. Update and check again (2.1.353 passed).",
        ),
        "agy" => {
            let text = version.split_whitespace().find(|s| {
                s.trim_start_matches('v')
                    .starts_with(|c: char| c.is_ascii_digit())
            })?;
            let mut parts = text.trim_start_matches('v').split(['.', '-', '+']);
            let mut part = || parts.next()?.parse::<u32>().ok();
            ((part()?, part()?, part()?) < (1, 5, 1))
                .then_some("Isolated editing requires Antigravity CLI 1.5.1 or newer.")
        }
        _ => None,
    }
}

#[test]
fn version_policy_is_scoped_to_known_editor_incompatibilities() {
    for (cli, version, blocked) in [
        ("agy", "agy v1.5.0", true),
        ("agy", "1.5.1", false),
        ("agy", "1.10.0", false),
        ("claude", "2.1.347 (Claude Code)", true),
        ("claude", "2.1.353", false),
        ("codex", "2.1.347", false),
        ("agy", "offline 1.0", false),
    ] {
        assert_eq!(editor_issue(cli, version).is_some(), blocked);
    }
}

pub(crate) fn probe_one(provider: &str) -> ProviderInfo {
    let result =
        probe_version(provider, &AtomicBool::new(false)).and_then(|text| display_version(&text));
    let (version, available, worker_pin_eligible, detail) = match result {
        Ok((version, eligible)) => (
            version,
            true,
            eligible,
            "CLI detected. Login and quota unchecked.".into(),
        ),
        Err(err) => (String::new(), false, false, err.to_string()),
    };
    let issue = editor_issue(provider, &version);
    ProviderInfo {
        provider: provider.into(),
        version,
        available,
        worker_pin_eligible: worker_pin_eligible && issue.is_none(),
        detail: issue.map(str::to_owned).unwrap_or(detail),
    }
}

pub fn probe() -> Vec<ProviderInfo> {
    thread::scope(|scope| {
        let workers = crate::worker::providers::CLIS
            .map(|provider| (provider, scope.spawn(move || probe_one(provider))));
        workers
            .into_iter()
            .map(|(provider, worker)| {
                worker.join().unwrap_or_else(|_| ProviderInfo {
                    provider: provider.into(),
                    version: String::new(),
                    available: false,
                    worker_pin_eligible: false,
                    detail: "Version probe interrupted".into(),
                })
            })
            .collect()
    })
}

pub fn invoke(agent: &Agent, prompt: &str, cancelled: &AtomicBool) -> Result<String> {
    invoke_observed(agent, prompt, cancelled, None)
}
type Bytes<'a> = dyn Fn(&[u8]) + Sync + 'a;
pub(crate) fn invoke_worker(
    agent: &Agent,
    prompt: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
) -> Result<String> {
    ensure!(agent.connection == "cli", "Worker tools require a CLI");
    invoke_timed(agent, prompt, cancelled, None, Some(timeout))
}

pub(crate) fn invoke_observed(
    agent: &Agent,
    prompt: &str,
    cancelled: &AtomicBool,
    preview: Option<&Bytes<'_>>,
) -> Result<String> {
    invoke_timed(agent, prompt, cancelled, preview, None)
}

/// Discovery has separate arguments and capture limits; run chat keeps its mode.
pub(crate) fn invoke_discovery(
    agent: &Agent,
    prompt: &str,
    cancel: &AtomicBool,
    preview: &Bytes<'_>,
    chat: bool,
) -> Result<String> {
    ensure!(agent.connection == "cli", "Discovery requires CLI");
    ensure!(!cancel.load(Ordering::Acquire), "Turn cancelled");
    ensure!(
        !prompt.trim().is_empty() && prompt.len() <= crate::memory::CEILING,
        "Prompt is empty or exceeds 256 KiB"
    );
    let (cmd, owner) = guard::command(&agent.provider, &agent.model, &agent.effort, "discovery")?;
    let (status, stdout, stderr) = capture_observed_mode(
        cmd,
        &cli_input(&agent.provider, prompt),
        cancel,
        TIMEOUT,
        Some(preview),
        Some(owner),
        Some(&agent.provider),
    )?;
    let output = discovery_output(status, &stdout, &stderr, &agent.provider)?;
    let text = parse_discovery_reply(&agent.provider, &output, stdout.len())?;
    ensure!(
        chat || text.len() <= 128 * 1024,
        "Provider response exceeds 128 KiB"
    );
    Ok(text)
}

fn parse_discovery_reply(provider: &str, output: &str, stdout_bytes: usize) -> Result<String> {
    if provider == "claude" {
        // Do not discard tool evidence with partial messages, even if the final
        // result claims success. This restriction is discovery-only.
        for frame in output
            .lines()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        {
            ensure!(
                !(frame["type"] == "assistant"
                    && frame["message"]["content"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|v| v["type"] == "tool_use"))),
                "Claude attempted a discovery tool"
            );
        }
        let result = last_result(output).context("Incomplete CLI response")?;
        if result["is_error"] != false {
            // Preserve legacy classification when no recognized numeric status
            // exists (for example an expired sign-in or quota text).
            let message = parse_reply("claude", &result.to_string(), false)
                .err()
                .map(|e| e.to_string())
                .unwrap_or_else(|| "Claude failed the turn".into());
            return Err(CliExit::reported(&result, stdout_bytes, &message).into());
        }
        let text = parse_reply("claude", &result.to_string(), false)?;
        ensure!(
            !text.trim().is_empty() && text.len() <= 2 * 1024 * 1024,
            "Provider response empty or exceeds 2 MiB"
        );
        Ok(text)
    } else {
        let text = parse_reply(provider, output, false)?;
        ensure!(
            !text.trim().is_empty() && text.len() <= 2 * 1024 * 1024,
            "Provider response empty or exceeds 2 MiB"
        );
        Ok(text)
    }
}

fn discovery_output(
    status: std::process::ExitStatus,
    stdout: &[u8],
    stderr: &[u8],
    provider: &str,
) -> Result<String> {
    process_output(status, stdout, stderr, provider == "claude").map_err(|error| {
        if error.downcast_ref::<CliExit>().is_some() {
            error
        } else {
            // Quota observations contain only fixed messages. Attach redacted
            // process facts without copying the conversation into the error.
            CliExit::from_process(
                status,
                stdout,
                stderr,
                error.to_string(),
                provider == "claude",
            )
            .into()
        }
    })
}

fn last_result(text: &str) -> Option<Value> {
    text.lines()
        .rev()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .find(|v| v["type"] == "result")
}

fn invoke_timed(
    agent: &Agent,
    prompt: &str,
    cancelled: &AtomicBool,
    preview: Option<&Bytes<'_>>,
    worker_timeout: Option<Duration>,
) -> Result<String> {
    ensure!(!cancelled.load(Ordering::Acquire), "Turn cancelled");
    ensure!(
        !prompt.trim().is_empty() && prompt.len() <= crate::memory::CEILING,
        "Prompt is empty or exceeds 256 KiB"
    );
    let provider = agent.provider.as_str();
    let model = &agent.model;
    ensure!(crate::valid_model(model), "Invalid model ID");
    let effort = &agent.effort;
    let text = match agent.connection.as_str() {
        "cli" => {
            let mode = if preview.is_some() { "stream" } else { "turn" };
            let (cmd, owner) = guard::command(provider, model, effort, mode)?;
            let input = cli_input(provider, prompt);
            let output = execute_observed(
                cmd,
                &input,
                cancelled,
                worker_timeout.unwrap_or(TIMEOUT),
                preview,
                Some(owner),
            )?;
            let output = if preview.is_some() && provider == "claude" {
                output
                    .lines()
                    .filter_map(|line| serde_json::from_str::<Value>(line).ok())
                    .rfind(|v| v["type"] == "result")
                    .map(|v| v.to_string())
                    .unwrap_or(output)
            } else {
                output
            };
            parse_reply(provider, &output, worker_timeout.is_some())?
        }
        "api" => {
            let name = match provider {
                "codex" => "OPENAI_API_KEY",
                "claude" => "ANTHROPIC_API_KEY",
                "agy" => "GEMINI_API_KEY",
                _ => bail!("Unknown API provider"),
            };
            let key = env::var(name)
                .with_context(|| format!("Set {name} in the Core environment to use this API"))?;
            let (mut cmd, config) = api_request(provider, model, prompt, &key)?;
            let scratch = crate::private_scratch()?;
            cmd.current_dir(scratch.path());
            let reply = execute(cmd, &config, cancelled, TIMEOUT)?;
            let (body, status) = reply
                .rsplit_once('\n')
                .context("API returned no HTTP status")?;
            match status {
                "200" => api_reply(provider, &serde_json::from_str(body)?)?,
                "401" | "403" => {
                    bail!("API authentication failed. Check credentials and permissions")
                }
                "429" => bail!("API rate limit or quota reached"),
                "400" | "404" => bail!("API rejected the request. Check the model ID"),
                _ => bail!("API request failed"),
            }
        }
        _ => bail!("Unknown connection type"),
    };
    ensure!(
        !text.trim().is_empty() && text.len() <= 128 * 1024,
        "Provider response empty or exceeds 128 KiB"
    );
    Ok(text)
}

// Keep CLI credentials in their normal stores. Permit only the provider's own
// state and this disposable working directory for writes. No shell or MCP
// subprocess can be launched by a tool call. Unsupported platforms fail closed.
#[cfg(target_os = "macos")]
fn sandbox(exe: &Path, provider: &str, scratch: &Path) -> Result<Command> {
    let home = PathBuf::from(env::var_os("HOME").context("No home directory")?).canonicalize()?;
    let config = home.join(match provider {
        "codex" => ".codex",
        "claude" => ".claude",
        "agy" => ".gemini",
        _ => bail!("Unknown provider"),
    });
    let scratch = scratch.canonicalize()?;
    let metadata = match provider {
        "claude" => home.join(".claude.json"),
        "agy" => home.join("Library/Application Support/Antigravity/credential-user-scope"),
        _ => config.clone(),
    };
    let mut cmd = Command::new("/usr/bin/sandbox-exec");
    cmd.env_clear()
        .env("HOME", &home)
        .env("TMPDIR", &scratch)
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("LANG", "en_US.UTF-8")
        .current_dir(&scratch);
    if provider == "claude" {
        // Claude otherwise uses a shared /tmp/claude-UID even with TMPDIR set.
        cmd.env("CLAUDE_CODE_TMPDIR", &scratch)
            .env("CLAUDE_TMPDIR", &scratch);
    }
    if let Some(user) = env::var_os("USER") {
        cmd.env("USER", user);
    }
    for (name, path) in [
        ("EXE", exe),
        ("HOME", &home),
        ("METADATA", &metadata),
        ("CONFIG", &config),
        ("SCRATCH", &scratch),
    ] {
        cmd.arg("-D").arg(format!(
            "{name}={}",
            path.to_str().context("Non-UTF-8 provider path")?
        ));
    }
    let mut profile = String::from(
        r#"(version 1)
        (allow default)
        (deny process-exec)
        (allow process-exec (literal (param "EXE")))
        (deny file-read-data (subpath "/Users") (subpath (param "HOME"))
            (subpath "/Volumes") (subpath "/private/tmp") (subpath "/private/var/folders"))
        (deny file-write* (subpath "/"))
        (allow file-read-data (literal (param "EXE")) (literal (param "METADATA")))
        (allow file-read-data file-write* (subpath (param "CONFIG"))
            (subpath (param "SCRATCH")) (literal "/dev/null"))"#,
    );
    // These two native clients resolve their signed-in session through macOS
    // Keychain. Keep the exception limited to the system helper and login DB.
    if matches!(provider, "agy" | "claude") {
        profile.push_str(r#"
        (allow process-exec (literal "/usr/bin/security"))
        (allow file-read-data (literal (string-append (param "HOME") "/Library/Keychains/login.keychain-db")))"#);
    }
    cmd.arg("-p").arg(profile).arg(exe);
    Ok(cmd)
}

#[cfg(not(target_os = "macos"))]
fn sandbox(_: &Path, _: &str, _: &Path) -> Result<Command> {
    bail!("Provider sandbox unavailable on this platform")
}

#[cfg(test)]
fn cli_request(
    cmd: &mut Command,
    provider: &str,
    model: &str,
    prompt: &str,
    cwd: &Path,
) -> Result<String> {
    cli_request_mode(cmd, provider, model, "", cwd, false)?;
    Ok(cli_input(provider, prompt))
}
fn cli_request_mode(
    cmd: &mut Command,
    provider: &str,
    model: &str,
    effort: &str,
    cwd: &Path,
    preview: bool,
) -> Result<()> {
    ensure!(catalog::valid_effort(effort), "Invalid effort");
    match provider {
        "codex" => {
            cmd.args([
                "exec",
                "--json",
                "--skip-git-repo-check",
                "--ephemeral",
                "--ignore-user-config",
                "--sandbox",
                "read-only",
                "-c",
                "web_search=\"disabled\"",
            ]);
            for feature in [
                "shell_tool",
                "unified_exec",
                "apps",
                "plugins",
                "hooks",
                "multi_agent",
            ] {
                cmd.args(["--disable", feature]);
            }
        }
        "claude" => {
            cmd.args([
                "--print",
                "--output-format",
                if preview { "stream-json" } else { "json" },
                "--restricted",
                "--safe-mode",
                "--tools",
                "",
                "--strict-mcp-config",
                "--permission-prompts",
                "none",
                "--no-session-persistence",
            ]);
        }
        "agy" => {
            cmd.args(["--new-project","--disable-slash-commands","--input-format","stream-json",
                "--output-format","stream-json","--print-timeout","165s","--settings",
                r#"{"toolPermission":"strict","allowNonWorkspaceAccess":false,"permissions":{"deny":["command(*)","read_file(*)","write_file(*)","read_url(*)","execute_url(*)","mcp(*)"]}}"#,
                "--add-dir"]).arg(cwd);
        }
        _ => bail!("Unknown CLI provider"),
    };
    if preview && provider == "claude" {
        cmd.args(["--verbose", "--include-partial-messages"]);
    }
    if !model.is_empty() {
        cmd.args(["--model", model]);
    }
    if !effort.is_empty() {
        match provider {
            "codex" => {
                cmd.arg("-c")
                    .arg(format!("model_reasoning_effort=\"{effort}\""));
            }
            // A level suffix in an agy model id already fixes the effort.
            "agy" if catalog::agy_efforts(model).0.len() == 1 => {}
            _ => {
                cmd.args(["--effort", effort]);
            }
        }
    }
    if provider == "codex" {
        cmd.arg("-");
    }
    Ok(())
}

fn cli_discovery_request_mode(
    cmd: &mut Command,
    provider: &str,
    model: &str,
    effort: &str,
    cwd: &Path,
) -> Result<()> {
    cli_request_mode(cmd, provider, model, effort, cwd, true)?;
    if provider == "claude" {
        cmd.args(["--settings", r#"{"showThinkingSummaries":true}"#]);
    }
    Ok(())
}

pub(crate) fn cli_input(provider: &str, prompt: &str) -> String {
    if provider == "agy" {
        format!("{}\n", json!({"event":"user","message":{"content":prompt}}))
    } else {
        prompt.into()
    }
}

pub(crate) fn quota_error(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    [
        "resource_exhausted",
        "usage_limit_reached",
        "insufficient_quota",
        "quota exceeded",
        "quota reached",
        "usage limit",
        "rate limit",
        "rate_limit_error",
        "5-hour limit",
        "weekly limit",
        "hit your limit",
        "out of extra usage",
    ]
    .iter()
    .any(|term| lower.contains(term))
}

/// Claude reports an expired or revoked sign-in as an API error in its JSON result,
/// even while `claude auth status` still says it is logged in.
pub(crate) fn sign_in_rejected(v: &Value) -> bool {
    v["api_error_status"] == 401
        || v["result"]
            .as_str()
            .is_some_and(|r| r.to_ascii_lowercase().contains("failed to authenticate"))
}

#[cfg(test)]
pub(crate) fn cli_reply(provider: &str, text: &str) -> Result<String> {
    parse_reply(provider, text, false)
}
fn parse_reply(provider: &str, text: &str, worker: bool) -> Result<String> {
    let denied = crate::worker::providers::DENIED;
    let decode = |s: &str| -> Result<Value> {
        if worker {
            crate::strict_json::parse(s.as_bytes()).map_err(|_| anyhow::anyhow!(denied))
        } else {
            Ok(serde_json::from_str(s)?)
        }
    };
    if let Some(obs) = crate::quota::classify(provider, text, crate::quota::now()) {
        return Err(obs.into());
    }
    if provider == "claude" {
        let v = decode(text)?;
        if v["is_error"] == true && sign_in_rejected(&v) {
            bail!("Check CLI sign-in")
        }
        if v["is_error"] == true && v["result"].as_str().is_some_and(quota_error) {
            bail!("Claude CLI usage limit reached. Check the account reset time")
        }
        if v["is_error"] != false {
            return Err(CliExit::reported(&v, text.len(), "Claude failed the turn").into());
        }
        return value_text(&v["result"]);
    }
    let mut reply = None;
    let mut completed = false;
    for line in text.lines().filter(|l| !l.trim().is_empty()) {
        ensure!(!worker || !completed, denied);
        let record = decode(line)?;
        match provider {
            "codex" => match record["type"].as_str() {
                Some("turn.failed" | "error") => {
                    if quota_error(line) {
                        bail!("Codex CLI usage limit reached")
                    }
                    bail!("Codex failed the turn")
                }
                Some("turn.completed") => completed = true,
                Some("item.completed" | "item.started") => {
                    let item = &record["item"];
                    match item["type"].as_str() {
                        Some("agent_message") if record["type"] == "item.completed" => {
                            ensure!(!worker || reply.is_none(), denied);
                            reply = Some(value_text(&item["text"])?)
                        }
                        Some("reasoning" | "agent_message") => {}
                        _ if worker => bail!(denied),
                        _ => bail!("Codex emitted an unexpected tool or item"),
                    }
                }
                _ => {}
            },
            "agy" => {
                ensure!(
                    record["step_update"]["step_type"] != "tool",
                    if worker {
                        denied
                    } else {
                        "AGY attempted a tool"
                    }
                );
                if record["event"] == "result" {
                    let v = &record["result"];
                    if v["status"] != "SUCCESS" && quota_error(line) {
                        bail!("AGY CLI usage limit reached")
                    }
                    ensure!(
                        !completed && v["status"] == "SUCCESS",
                        "AGY failed the turn"
                    );
                    reply = Some(value_text(&v["response"])?);
                    completed = true;
                }
            }
            _ => bail!("Unknown CLI provider"),
        }
    }
    ensure!(completed, "Incomplete CLI response");
    reply.context("Missing CLI response")
}

fn value_text(value: &Value) -> Result<String> {
    Ok(value
        .as_str()
        .context("Missing provider response text")?
        .to_owned())
}

// The key and JSON body travel on stdin, never in argv, logs, or a team preset.
// Curl's default config and ambient variables are disabled. No redirects or retries.
fn api_request(provider: &str, model: &str, prompt: &str, key: &str) -> Result<(Command, String)> {
    ensure!(
        !model.is_empty()
            && model.len() <= 120
            && model.as_bytes()[0].is_ascii_alphanumeric()
            && model
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.:".contains(c)),
        "Expected an API model ID"
    );
    ensure!(
        !key.is_empty()
            && key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)),
        "Invalid API credential"
    );
    let (url, auth, body) = match provider {
        "codex" => (
            "https://api.openai.com/v1/responses".into(),
            format!("Authorization: Bearer {key}"),
            json!({"model":model,"input":prompt,"max_output_tokens":8192,"store":false}),
        ),
        "claude" => (
            "https://api.anthropic.com/v1/messages".into(),
            format!("x-api-key: {key}"),
            json!({"model":model,"messages":[{"role":"user","content":prompt}],"max_tokens":8192}),
        ),
        "agy" => (
            format!(
                "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
            ),
            format!("x-goog-api-key: {key}"),
            json!({"contents":[{"parts":[{"text":prompt}]}],"generationConfig":{"maxOutputTokens":8192}}),
        ),
        _ => bail!("Unknown API provider"),
    };
    let mut cmd = Command::new("/usr/bin/curl");
    cmd.env_clear().args([
        "-q",
        "--silent",
        "--show-error",
        "--proto",
        "=https",
        "--connect-timeout",
        "15",
        "--write-out",
        "\n%{http_code}",
        "--header",
        "Content-Type: application/json",
        "--config",
        "-",
    ]);
    if provider == "claude" {
        cmd.args(["--header", "anthropic-version: 2023-06-01"]);
    }
    cmd.arg(url);
    let body = serde_json::to_string(&body.to_string())?;
    Ok((cmd, format!("header = \"{auth}\"\ndata-binary = {body}\n")))
}

fn api_reply(provider: &str, body: &Value) -> Result<String> {
    let text = match provider {
        "codex" if body["status"] == "completed" => body["output"]
            .as_array()
            .and_then(|items| items.iter().find(|v| v["type"] == "message"))
            .and_then(|message| message["content"].as_array())
            .and_then(|items| items.iter().find(|v| v["type"] == "output_text"))
            .map(|item| &item["text"]),
        "claude" if body["stop_reason"] == "end_turn" => body["content"]
            .as_array()
            .and_then(|items| items.iter().find(|v| v["type"] == "text"))
            .map(|item| &item["text"]),
        "agy" if body["candidates"][0]["finishReason"] == "STOP" => {
            body["candidates"][0]["content"]["parts"]
                .as_array()
                .and_then(|parts| {
                    parts
                        .iter()
                        .find(|v| v["thought"] != true && v["text"].is_string())
                })
                .map(|item| &item["text"])
        }
        _ => None,
    };
    value_text(text.context("Missing or incomplete API reply")?)
}

fn capture(stream: impl Read, overflow: Arc<AtomicBool>) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    stream.take(MAX_OUTPUT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_OUTPUT {
        overflow.store(true, Ordering::Release);
        bail!("Provider exceeded output limit");
    }
    Ok(bytes)
}

pub(crate) fn capture_process(
    cmd: Command,
    input: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
) -> Result<(std::process::ExitStatus, Vec<u8>, Vec<u8>)> {
    capture_observed(cmd, input, cancelled, timeout, None, None)
}
fn capture_observed(
    cmd: Command,
    input: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
    preview: Option<&Bytes<'_>>,
    owner: Option<std::io::PipeWriter>,
) -> Result<(std::process::ExitStatus, Vec<u8>, Vec<u8>)> {
    capture_observed_mode(cmd, input, cancelled, timeout, preview, owner, None)
}
#[allow(clippy::too_many_arguments)]
fn capture_observed_mode(
    mut cmd: Command,
    input: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
    preview: Option<&Bytes<'_>>,
    owner: Option<std::io::PipeWriter>,
    discovery: Option<&str>,
) -> Result<(std::process::ExitStatus, Vec<u8>, Vec<u8>)> {
    thread::scope(|scope| {
        ensure!(!cancelled.load(Ordering::Acquire), "Turn cancelled");
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .spawn()
            .context("Failed to start provider")?;
        let mut stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();
        let input = input.to_owned();
        let writer = scope.spawn(move || stdin.write_all(input.as_bytes()));
        let overflow = Arc::new(AtomicBool::new(false));
        let stdout_cap = overflow.clone();
        let stderr_cap = overflow.clone();
        let out = scope.spawn(move || match discovery {
            Some(provider) => capture_discovery(stdout, stdout_cap, preview, provider),
            None => capture_live(stdout, stdout_cap, preview),
        });
        let err = scope.spawn(move || capture(stderr, stderr_cap));
        let start = Instant::now();
        let result = loop {
            if cancelled.load(Ordering::Acquire) {
                break Err("Turn cancelled");
            }
            if start.elapsed() >= timeout {
                break Err("Provider timed out");
            }
            if overflow.load(Ordering::Acquire) {
                break Err("Provider exceeded output limit");
            }
            if writer.is_finished() && out.is_finished() && err.is_finished() {
                match child.try_wait() {
                    Ok(Some(status)) => break Ok(status),
                    Ok(None) => {}
                    Err(_) => break Err("Could not wait for provider"),
                }
            }
            thread::sleep(Duration::from_millis(20));
        };
        let status = result.map_err(|message| {
            if let Some(pipe) = owner {
                // Let the owner terminate its child group and remove scratch.
                drop(pipe);
            } else {
                // SAFETY: process_group(0) established a fresh group with this ID.
                // The child has not been reaped and cannot have its PID reused here.
                unsafe {
                    libc::kill(-(child.id() as i32), libc::SIGKILL);
                }
            }
            let _ = child.wait();
            anyhow::anyhow!(message)
        })?;
        let stdout = out
            .join()
            .map_err(|_| anyhow::anyhow!("Provider read failed"))??;
        let stderr = err
            .join()
            .map_err(|_| anyhow::anyhow!("Provider read failed"))??;
        let written = writer
            .join()
            .map_err(|_| anyhow::anyhow!("Process write failed"))?;
        if status.success() {
            written?;
        }
        Ok((status, stdout, stderr))
    })
}

fn capture_live(
    mut stream: impl Read,
    overflow: Arc<AtomicBool>,
    preview: Option<&Bytes<'_>>,
) -> Result<Vec<u8>> {
    let mut all = vec![];
    let mut buffer = [0u8; 4096];
    loop {
        let n = stream.read(&mut buffer)?;
        if n == 0 {
            return Ok(all);
        }
        all.extend_from_slice(&buffer[..n]);
        if all.len() as u64 > MAX_OUTPUT {
            overflow.store(true, Ordering::Release);
            bail!("Provider exceeded output limit");
        }
        if let Some(callback) = preview {
            callback(&buffer[..n]);
        }
    }
}

/// Redacted facts about a failed CLI call for run evidence. It never holds
/// provider output: only the exit status or signal, a fixed stderr category,
/// byte counts and a numeric API status that the CLI reported as JSON.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct CliExit {
    code: Option<i32>,
    signal: Option<i32>,
    stderr: &'static str,
    stderr_bytes: usize,
    stdout_bytes: usize,
    api_status: Option<u64>,
    message: String,
}

impl CliExit {
    fn from_process(
        status: std::process::ExitStatus,
        stdout: &[u8],
        stderr: &[u8],
        message: String,
        stream: bool,
    ) -> Self {
        use std::os::unix::process::ExitStatusExt;
        Self {
            code: status.code(),
            signal: status.signal(),
            stderr: stderr_class(stderr),
            stderr_bytes: stderr.len(),
            stdout_bytes: stdout.len(),
            api_status: if stream {
                std::str::from_utf8(stdout).ok().and_then(last_result)
            } else {
                serde_json::from_slice::<Value>(stdout).ok()
            }
            .and_then(|v| api_status(&v)),
            message,
        }
    }

    fn reported(reply: &Value, stdout_bytes: usize, message: &str) -> Self {
        Self {
            code: Some(0),
            signal: None,
            stderr: "unread",
            stderr_bytes: 0,
            stdout_bytes,
            api_status: api_status(reply),
            message: message.into(),
        }
    }

    pub(crate) fn evidence(&self) -> Value {
        json!({"code":self.code,"signal":self.signal,"stderr":self.stderr,
            "stderr_bytes":self.stderr_bytes,"stdout_bytes":self.stdout_bytes,"api_status":self.api_status})
    }
}

impl std::fmt::Display for CliExit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for CliExit {}

fn api_status(reply: &Value) -> Option<u64> {
    reply["api_error_status"]
        .as_u64()
        .filter(|s| (100..600).contains(s))
}

fn stderr_class(stderr: &[u8]) -> &'static str {
    if stderr.iter().all(u8::is_ascii_whitespace) {
        return "empty";
    }
    let text = String::from_utf8_lossy(stderr).to_ascii_lowercase();
    if ["not logged in", "/login", "authentication", "auth", "login"]
        .iter()
        .any(|w| text.contains(w))
    {
        "sign_in"
    } else if quota_error(&text) || text.contains("quota") || text.contains("rate limit") {
        "quota"
    } else if text.contains("eperm") || text.contains("operation not permitted") {
        "permission"
    } else if text.contains("model") {
        "model"
    } else if text.contains("timed out") || text.contains("timeout") {
        "timeout"
    } else {
        "other"
    }
}

/// The owner reports a signal-terminated provider as 128 plus the signal, as a shell does.
pub(crate) fn owner_code(status: std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    status
        .code()
        .unwrap_or_else(|| status.signal().map_or(1, |signal| 128 + signal))
}

fn execute(cmd: Command, input: &str, cancelled: &AtomicBool, timeout: Duration) -> Result<String> {
    execute_observed(cmd, input, cancelled, timeout, None, None)
}
fn execute_observed(
    cmd: Command,
    input: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
    preview: Option<&Bytes<'_>>,
    owner: Option<std::io::PipeWriter>,
) -> Result<String> {
    let (status, stdout, stderr) =
        capture_observed(cmd, input, cancelled, timeout, preview, owner)?;
    process_output(status, &stdout, &stderr, preview.is_some())
}
fn process_output(
    status: std::process::ExitStatus,
    stdout: &[u8],
    stderr: &[u8],
    stream: bool,
) -> Result<String> {
    // Only Claude stream records have type=result. Other protocols retain their
    // previous classification. Byte evidence still counts retained stdout.
    let result = if stream {
        std::str::from_utf8(stdout).ok().and_then(last_result)
    } else {
        None
    };
    let encoded = result.map(|v| v.to_string());
    let claude_frames = stream
        && std::str::from_utf8(stdout).ok().is_some_and(|s| {
            s.lines()
                .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                .any(|v| {
                    matches!(
                        v["type"].as_str(),
                        Some("stream_event" | "assistant" | "result")
                    )
                })
        });
    let diagnostic_stdout = encoded
        .as_deref()
        .map(str::as_bytes)
        .unwrap_or(if claude_frames { b"" } else { stdout });
    if !status.success() {
        if let Ok(text) = std::str::from_utf8(diagnostic_stdout) {
            for provider in ["codex", "claude", "agy"] {
                if let Some(obs) = crate::quota::classify(provider, text, crate::quota::now()) {
                    return Err(obs.into());
                }
            }
        }
        // Provider diagnostics may contain credentials or project text.
        // Claude reports sign-in errors as JSON on stdout with exit code 1.
        // Classify known diagnostics only. Never persist the provider payload.
        let diagnostic = String::from_utf8_lossy(stderr).to_ascii_lowercase();
        let output = String::from_utf8_lossy(diagnostic_stdout).to_ascii_lowercase();
        let message = if output.contains("not logged in")
            || output.contains("please run /login")
            || serde_json::from_slice::<Value>(diagnostic_stdout)
                .is_ok_and(|v| sign_in_rejected(&v))
            || diagnostic.contains("authentication required")
        {
            "Check CLI sign-in".to_owned()
        } else if quota_error(&diagnostic) || quota_error(&output) {
            "CLI usage limit reached. Check the account reset time".to_owned()
        } else if diagnostic.contains("eperm") || diagnostic.contains("operation not permitted") {
            "Provider filesystem access denied. Check sandbox and temporary directory".to_owned()
        } else if diagnostic.contains("quota") || diagnostic.contains("rate limit") {
            "Provider quota or rate limit reached".to_owned()
        } else if diagnostic.contains("model") {
            "CLI rejected the request. Check model availability".to_owned()
        } else if diagnostic.contains("auth")
            || diagnostic.contains("login")
            || diagnostic.contains("logged in")
        {
            "Check CLI sign-in".to_owned()
        } else {
            format!(
                "Provider exited with {status}. Check CLI installation, login, model and access"
            )
        };
        let mut exit = CliExit::from_process(status, stdout, stderr, message, claude_frames);
        if let Ok(v) = serde_json::from_slice::<Value>(diagnostic_stdout) {
            exit.api_status = api_status(&v);
        }
        return Err(exit.into());
    }
    String::from_utf8(stdout.to_vec()).map_err(|_| anyhow::anyhow!("Provider output was not UTF-8"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failed(script: &str) -> CliExit {
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", script]);
        let error = execute(cmd, "", &AtomicBool::new(false), Duration::from_secs(10)).unwrap_err();
        error
            .downcast_ref::<CliExit>()
            .cloned()
            .expect("typed CLI exit")
    }

    #[test]
    fn failed_cli_records_exit_facts_without_provider_text() {
        let exit = failed("printf 'token=abc123 secret project text' >&2; exit 3");
        assert_eq!(
            exit.to_string(),
            "Provider exited with exit status: 3. Check CLI installation, login, model and access"
        );
        let evidence = exit.evidence();
        assert_eq!(
            evidence,
            json!({"code":3,"signal":null,"stderr":"other","stderr_bytes":32,"stdout_bytes":0,"api_status":null})
        );
        assert!(
            !evidence.to_string().contains("abc123") && !evidence.to_string().contains("project")
        );
        assert_eq!(crate::routes::failure(&exit.to_string()), "provider_error");
    }

    #[test]
    fn failed_cli_keeps_existing_messages_and_classifies_stderr() {
        let model = failed("echo 'Unknown model: nope' >&2; exit 1");
        assert_eq!(
            model.to_string(),
            "CLI rejected the request. Check model availability"
        );
        assert_eq!(model.evidence()["stderr"], "model");
        let empty = failed("exit 2");
        assert_eq!(empty.evidence()["stderr"], "empty");
        let api =
            failed(r#"printf '{"is_error":true,"api_error_status":529,"result":"busy"}'; exit 1"#);
        assert_eq!(api.evidence()["api_status"], 529);
        assert_eq!(api.evidence()["stdout_bytes"], 56);
        let bogus = failed(r#"printf '{"api_error_status":"529"}'; exit 1"#);
        assert_eq!(bogus.evidence()["api_status"], Value::Null);
    }

    #[test]
    fn signal_termination_is_visible_through_the_owner() {
        use std::os::unix::process::ExitStatusExt;
        let killed = failed("kill -KILL $$");
        assert_eq!(
            (
                killed.evidence()["code"].clone(),
                killed.evidence()["signal"].clone()
            ),
            (Value::Null, json!(9))
        );
        assert_eq!(owner_code(std::process::ExitStatus::from_raw(9)), 137);
        assert_eq!(owner_code(std::process::ExitStatus::from_raw(3 << 8)), 3);
    }

    #[test]
    fn claude_reported_failure_keeps_only_the_numeric_api_status() {
        let error = parse_reply(
            "claude",
            r#"{"is_error":true,"api_error_status":500,"result":"private detail"}"#,
            false,
        )
        .unwrap_err();
        assert_eq!(error.to_string(), "Claude failed the turn");
        let exit = error.downcast_ref::<CliExit>().unwrap();
        assert_eq!(
            exit.evidence(),
            json!({"code":0,"signal":null,"stderr":"unread","stderr_bytes":0,"stdout_bytes":66,"api_status":500})
        );
    }

    #[test]
    fn worker_contract_only_complete_single_line_versions_are_eligible() {
        assert_eq!(
            display_version("  offline 1.0\r\n").unwrap(),
            ("offline 1.0".to_owned(), true)
        );
        assert_eq!(
            display_version("release\nsource=private").unwrap(),
            ("release".to_owned(), false)
        );
        assert!(!display_version(&"x".repeat(65)).unwrap().1);
        assert!(display_version(&"đ".repeat(32)).unwrap().1);
        assert!(!display_version(&"đ".repeat(33)).unwrap().1);
        for invalid in ["\n", "abc\0def", "api_key=private"] {
            assert!(display_version(invalid).is_err());
        }
    }

    #[test]
    fn worker_providers_refuse_ambiguous_or_native_operations() {
        let message = r#"{"type":"item.completed","item":{"type":"agent_message","text":"reply"}}"#;
        let end = r#"{"type":"turn.completed"}"#;
        for (provider, body) in [
            ("codex", format!("{message}\n{message}\n{end}")),
            ("codex", format!("{message}\n{end}\n{end}")),
            (
                "codex",
                format!(
                    "{{\"type\":\"item.started\",\"item\":{{\"type\":\"command_execution\"}}}}\n{message}\n{end}"
                ),
            ),
            (
                "claude",
                r#"{"is_error":false,"result":"a","result":"b"}"#.into(),
            ),
            ("agy", r#"{"step_update":{"step_type":"tool"}}"#.into()),
        ] {
            assert_eq!(
                parse_reply(provider, &body, true).unwrap_err().to_string(),
                crate::worker::providers::DENIED
            );
        }
    }

    #[test]
    fn classify_cli_json_errors_without_echoing_private_output() {
        let flag = AtomicBool::new(false);
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", r#"printf '%s' '{"is_error":true,"result":"Not logged in · Please run /login PRIVATE"}'; exit 1"#]);
        let message = execute(cmd, "", &flag, Duration::from_secs(2))
            .unwrap_err()
            .to_string();
        assert!(message.contains("sign-in"));
        assert!(!message.contains("PRIVATE"));
    }

    #[test]
    fn m_claude_auth_rejection_takes_precedence_over_quota_words() {
        let reply = r#"{"type":"result","is_error":true,"api_error_status":401,"result":"Sign in to check usage limits"}"#;
        let conflicting = r#"{"type":"result","is_error":true,"api_error_status":401,"error":{"type":"rate_limit_error","retry_after_seconds":5},"result":"PRIVATE"}"#;
        for body in [reply, conflicting] {
            let error = cli_reply("claude", body).unwrap_err();
            assert_eq!(crate::routes::failure(&error.to_string()), "auth_required");
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", &format!("printf '%s' '{body}'; exit 1")]);
            let error =
                execute(cmd, "", &AtomicBool::new(false), Duration::from_secs(2)).unwrap_err();
            assert_eq!(error.to_string(), "Check CLI sign-in");
        }
    }

    #[test]
    fn claude_revoked_sign_in_is_a_sign_in_error_without_echoing_output() {
        // Shape observed from Claude Code 2.1.322 with a revoked OAuth token (P15C live).
        let json = r#"{"type":"result","subtype":"success","is_error":true,"api_error_status":401,"result":"Failed to authenticate: OAuth token revoked. PRIVATE"}"#;
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", &format!("printf '%s' '{json}'; exit 1")]);
        let message = execute(cmd, "", &AtomicBool::new(false), Duration::from_secs(2))
            .unwrap_err()
            .to_string();
        assert_eq!(message, "Check CLI sign-in");
        assert_eq!(crate::routes::failure(&message), "auth_required");
        let message = cli_reply("claude", json).unwrap_err().to_string();
        assert_eq!(message, "Check CLI sign-in");
        let other = r#"{"is_error":true,"api_error_status":500,"result":"Overloaded PRIVATE"}"#;
        assert_eq!(
            cli_reply("claude", other).unwrap_err().to_string(),
            "Claude failed the turn"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_cli_login_keeps_temp_files_private_and_denies_other_files() {
        let scratch = tempfile::tempdir().unwrap();
        let dir = scratch.path().canonicalize().unwrap();
        let outside = tempfile::NamedTempFile::new().unwrap();
        for provider in ["claude", "agy", "codex"] {
            let mut cmd = sandbox(Path::new("/bin/cat"), provider, &dir).unwrap();
            if provider == "claude" {
                assert!(
                    cmd.get_envs()
                        .any(|(k, v)| k == "CLAUDE_CODE_TMPDIR" && v == Some(dir.as_os_str()))
                );
            }
            let profile = cmd
                .get_args()
                .map(|a| a.to_string_lossy())
                .collect::<Vec<_>>()
                .join(" ");
            assert_eq!(profile.contains("/usr/bin/security"), provider != "codex");
            assert_eq!(profile.contains("login.keychain-db"), provider != "codex");
            assert!(!profile.contains("/bin/sh"));
            cmd.arg(outside.path());
            assert!(execute(cmd, "", &AtomicBool::new(false), Duration::from_secs(2)).is_err());
        }
    }

    #[test]
    fn claude_subscription_limit_is_detected_without_leaking_the_reply() {
        let json = r#"{"is_error":true,"result":"You've hit your 5-hour limit · resets 1:30am (PRIVATE)"}"#;
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", "cat; exit 1"]);
        for error in [
            execute(cmd, json, &AtomicBool::new(false), Duration::from_secs(2)).unwrap_err(),
            cli_reply("claude", json).unwrap_err(),
        ] {
            assert!(error.to_string().contains("usage limit"));
            assert!(!error.to_string().contains("PRIVATE"));
        }
    }

    #[test]
    fn provider_outputs_require_terminal_success_and_no_tools() {
        let codex = r#"{"type":"item.completed","item":{"type":"agent_message","text":"ready"}}
{"type":"turn.completed"}"#;
        let agy = r#"{"event":"result","result":{"status":"SUCCESS","response":"ready"}}"#;
        assert_eq!(cli_reply("codex", codex).unwrap(), "ready");
        assert_eq!(cli_reply("agy", agy).unwrap(), "ready");
        assert_eq!(
            cli_reply("claude", r#"{"is_error":false,"result":"ready"}"#).unwrap(),
            "ready"
        );
        for (runtime, output) in [
            ("codex", codex.lines().next().unwrap()),
            (
                "agy",
                r#"{"event":"result","result":{"status":"ERROR","response":"ready"}}"#,
            ),
            ("claude", r#"{"is_error":true,"result":"ready"}"#),
            (
                "codex",
                &format!(
                    "{{\"type\":\"item.started\",\"item\":{{\"type\":\"command_execution\"}}}}\n{codex}"
                ),
            ),
            (
                "agy",
                &format!(
                    "{{\"event\":\"step_update\",\"step_update\":{{\"step_type\":\"tool\"}}}}\n{agy}"
                ),
            ),
        ] {
            assert!(cli_reply(runtime, output).is_err());
        }
    }

    #[test]
    fn api_selects_only_approved_hosts_and_rejects_partial_replies() {
        for (runtime, response) in [
            (
                "codex",
                json!({"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}),
            ),
            (
                "claude",
                json!({"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}),
            ),
            (
                "agy",
                json!({"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"done"}]}}]}),
            ),
        ] {
            assert_eq!(api_reply(runtime, &response).unwrap(), "done");
            assert!(api_reply(runtime, &json!({"error":"private"})).is_err());
            assert!(api_request(runtime, "", "goal", "fake").is_err());
            assert!(api_request(runtime, "../attack", "goal", "fake").is_err());
            assert!(api_request(runtime, "model", "goal", "bad\nheader").is_err());
            let (cmd, config) =
                api_request(runtime, "model", "goal\nurl = \"example\"", "secret_test").unwrap();
            assert!(!format!("{cmd:?}").contains("secret_test"));
            assert!(
                config
                    .lines()
                    .all(|line| line.starts_with("header") || line.starts_with("data-binary"))
            );
        }
        assert!(api_request("unknown", "model", "goal", "fake").is_err());
    }

    #[test]
    fn cancellation_timeout_and_output_cap_stop_subprocesses() {
        let flag = AtomicBool::new(false);
        let run = |script: &str, timeout, stop: &AtomicBool| {
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", script]);
            execute(cmd, "hello", stop, Duration::from_millis(timeout))
        };
        assert_eq!(run("cat", 1500, &flag).unwrap(), "hello");
        assert!(run("cat", 1500, &AtomicBool::new(true)).is_err());
        assert!(
            run("sleep 5", 80, &flag)
                .unwrap_err()
                .to_string()
                .contains("timed out")
        );
        assert!(
            run("head -c 3000000 /dev/zero; sleep 4", 1500, &flag)
                .unwrap_err()
                .to_string()
                .contains("limit")
        );
        let message = run("echo private-key >&2; exit 1", 1000, &flag)
            .unwrap_err()
            .to_string();
        assert!(!message.contains("private-key"));
        std::thread::scope(|s| {
            s.spawn(|| {
                std::thread::sleep(Duration::from_millis(50));
                flag.store(true, Ordering::Release);
            });
            assert!(
                run("sleep 5", 3000, &flag)
                    .unwrap_err()
                    .to_string()
                    .contains("cancel")
            );
        });
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_scope_excludes_sibling_files() {
        let scratch = tempfile::tempdir().unwrap();
        let outside = tempfile::NamedTempFile::new().unwrap();
        let flag = AtomicBool::new(false);
        let cat = || sandbox(Path::new("/bin/cat"), "codex", scratch.path()).unwrap();
        let mut command = cat();
        command.arg(outside.path());
        assert!(execute(command, "", &flag, Duration::from_secs(2)).is_err());
        assert_eq!(
            execute(cat(), "input", &flag, Duration::from_secs(2)).unwrap(),
            "input"
        );
    }

    #[test]
    fn effort_flags_follow_each_cli() {
        let args = |provider: &str, model: &str, effort: &str| {
            let mut cmd = Command::new(provider);
            cli_request_mode(&mut cmd, provider, model, effort, Path::new("/tmp"), false).unwrap();
            cmd.get_args()
                .map(|s| s.to_string_lossy().into_owned())
                .collect::<Vec<_>>()
        };
        let codex = args("codex", "gpt-6.1-sol", "high");
        assert!(
            codex
                .windows(2)
                .any(|w| w == ["-c", "model_reasoning_effort=\"high\""])
        );
        assert_eq!(codex.last().unwrap(), "-", "the prompt stays on stdin");
        assert!(
            args("claude", "opus", "low")
                .windows(2)
                .any(|w| w == ["--effort", "low"])
        );
        assert!(
            args("agy", "gemini-3.1-pro", "max")
                .windows(2)
                .any(|w| w == ["--effort", "max"])
        );
        let fixed = args("agy", "gemini-3.8-flash-high", "high");
        assert!(
            !fixed.iter().any(|a| a == "--effort"),
            "the id already fixes the level"
        );
        for provider in ["codex", "claude", "agy"] {
            let none = args(provider, "m", "");
            assert!(
                !none
                    .iter()
                    .any(|a| a == "--effort" || a.contains("reasoning_effort"))
            );
        }
    }

    #[test]
    fn cli_prompt_stays_on_stdin_and_never_sets_paid_credentials() {
        for provider in ["codex", "claude", "agy"] {
            let mut cmd = Command::new(provider);
            let stdin = cli_request(
                &mut cmd,
                provider,
                "chosen-model",
                "secret-input",
                Path::new("/tmp"),
            )
            .unwrap();
            assert!(stdin.contains("secret-input"));
            let args = cmd
                .get_args()
                .map(|s| s.to_string_lossy())
                .collect::<Vec<_>>();
            let flags = args.join(" ");
            match provider {
                "codex" => {
                    assert!(flags.contains("--ignore-user-config"));
                    assert!(flags.contains("--disable plugins"));
                    assert!(flags.contains("--disable apps"));
                }
                "claude" => {
                    assert!(flags.contains("--strict-mcp-config"));
                    assert!(flags.contains("--safe-mode"));
                    assert!(
                        args.windows(2)
                            .any(|w| w[0] == "--tools" && w[1].is_empty())
                    );
                }
                "agy" => assert!(flags.contains("mcp(*)")),
                _ => unreachable!(),
            }
            assert!(args.iter().any(|arg| arg == "chosen-model"));
            assert!(
                !args
                    .iter()
                    .any(|arg| arg.contains("secret-input") || arg.contains("skip-permissions"))
            );
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod supervision_tests {
    use super::*;
    use std::os::fd::AsRawFd;

    #[test]
    fn owner_loss_stops_the_entire_group_even_with_inherited_pipes() {
        let (read, write) = std::io::pipe().unwrap();
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "sleep 5 & echo ready; wait"])
            .stdout(Stdio::piped());
        let mut child = command.process_group(0).spawn().unwrap();
        let mut stdout = child.stdout.take().unwrap();
        let mut ready = [0; 6];
        stdout.read_exact(&mut ready).unwrap();
        let start = Instant::now();
        drop(write);
        let status = guard::supervise(&mut child, read.as_raw_fd()).unwrap();
        assert!(!status.success());
        assert_eq!(stdout.read(&mut ready).unwrap(), 0);
        assert!(start.elapsed() < Duration::from_secs(1));
    }
}

#[cfg(test)]
#[path = "provider/k3_tests.rs"]
mod k3_tests;

// Only discovery drops already-observed partial envelopes. Unknown/tool/result
// records are retained, so parse_reply still sees all authority-bearing frames.
fn capture_discovery(
    mut stream: impl Read,
    overflow: Arc<AtomicBool>,
    preview: Option<&Bytes<'_>>,
    provider: &str,
) -> Result<Vec<u8>> {
    let mut all = Vec::new();
    let mut line = Vec::new();
    let mut observed = 0usize;
    let mut buffer = [0u8; 4096];
    loop {
        let n = stream.read(&mut buffer)?;
        if n == 0 {
            if !line.is_empty() {
                if let Some(callback) = preview {
                    callback(b"\n");
                }
                if !discovery_discard(&line, provider) {
                    all.extend_from_slice(&line);
                }
            }
            if all.len() as u64 > MAX_OUTPUT {
                overflow.store(true, Ordering::Release);
                bail!("Provider exceeded output limit");
            }
            return Ok(all);
        }
        observed += n;
        if observed > 32 * 1024 * 1024 {
            overflow.store(true, Ordering::Release);
            bail!("Provider exceeded output limit");
        }
        if let Some(callback) = preview {
            callback(&buffer[..n]);
        }
        for part in buffer[..n].split_inclusive(|b| *b == b'\n') {
            line.extend_from_slice(part);
            if line.len() as u64 > MAX_OUTPUT {
                overflow.store(true, Ordering::Release);
                bail!("Provider exceeded output limit");
            }
            if part.last() == Some(&b'\n') {
                let discard = discovery_discard(&line, provider);
                if !discard {
                    all.extend_from_slice(&line);
                }
                line.clear();
                if all.len() as u64 > MAX_OUTPUT {
                    overflow.store(true, Ordering::Release);
                    bail!("Provider exceeded output limit");
                }
            }
        }
    }
}

fn discovery_discard(line: &[u8], provider: &str) -> bool {
    serde_json::from_slice::<Value>(line).ok().is_some_and(|v| {
        (provider == "claude" && v["type"] == "stream_event")
            || (provider == "agy"
                && v["event"] == "step_update"
                && v["step_update"]["state"] == "ACTIVE"
                && v["step_update"]["step_type"] == "agent_response")
    })
}
