//! CLI sign-in checks and model catalog scans. Both run the CLI in the
//! provider sandbox through its owner with fixed arguments, run no model
//! turn and keep only parsed fields.
use super::catalog::{self, CliState, ModelRow, Outcome};
use super::{capture_observed, guard, installed, owner_code};
use anyhow::{Result, bail};
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    os::unix::process::CommandExt,
    process::{Command, Stdio},
    sync::{atomic::AtomicBool, mpsc},
    thread,
    time::{Duration, Instant},
};

const STATUS_TIMEOUT: Duration = Duration::from_secs(10);
const SCAN_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_SCAN_BYTES: usize = 1024 * 1024;
const MAX_MODEL_PAGES: usize = 20;
const LIST_MODELS_REQUEST: &str = "omni-list-models";
/// The owner's exit code for a status command that exited 1. `main` exits 1
/// when the owner itself fails, which must never read as "signed out".
pub(super) const SIGNED_OUT: i32 = 81;
pub(super) const OTHER_EXIT: i32 = 82;

pub(super) fn status_args(provider: &str) -> Result<&'static [&'static str]> {
    Ok(match provider {
        "codex" => &["login", "status"],
        "claude" => &["auth", "status"],
        "agy" => &["login", "--status"],
        _ => bail!("Unknown provider"),
    })
}

/// Catalog scans that run no model turn (SPEC-UI-MODELS §3, as built in
/// `lib/squad/runtimes`). The Claude alias fallback `-p /model` is not used
/// because it runs a turn.
pub(super) fn models_args(provider: &str) -> Result<&'static [&'static str]> {
    Ok(match provider {
        "codex" => &[
            "-c",
            "approval_policy=never",
            "-c",
            "features.plugins=false",
            "-s",
            "read-only",
            "-a",
            "never",
            "app-server",
        ],
        "claude" => &[
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--strict-mcp-config",
            "--settings",
            r#"{"disableAllHooks":true}"#,
            "--no-session-persistence",
        ],
        "agy" => &["models"],
        _ => bail!("Unknown provider"),
    })
}

pub(crate) fn sign_in_command(provider: &str) -> &'static [&'static str] {
    match provider {
        "codex" => &["codex", "login"],
        "claude" => &["claude", "auth", "login"],
        "agy" => &["agy", "login"],
        _ => &[],
    }
}

/// Owner side: a status command's own exit code, kept apart from owner failures.
pub(super) fn status_code(code: i32) -> i32 {
    match code {
        0 => 0,
        1 => SIGNED_OUT,
        _ => OTHER_EXIT,
    }
}

/// Core side: the status command's exit code as the CLI reported it.
fn cli_exit(owner: i32) -> Option<i32> {
    Some(match owner {
        0 => 0,
        SIGNED_OUT => 1,
        _ => 2,
    })
}

#[derive(Clone, Debug, Serialize, serde::Deserialize)]
pub(crate) struct CliStatusRow {
    pub provider: String,
    pub state: CliState,
    pub version: String,
    pub worker_pin_eligible: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub editor_issue: Option<String>,
    pub reason: String,
    pub sign_in_command: Vec<String>,
}

fn sign_in(provider: &str) -> (CliState, &'static str) {
    let Ok((cmd, owner)) = guard::command(provider, "", "", "status") else {
        return (CliState::Unknown, "start_failed");
    };
    match capture_observed(
        cmd,
        "",
        &AtomicBool::new(false),
        STATUS_TIMEOUT,
        None,
        Some(owner),
    ) {
        Ok((status, stdout, stderr)) => catalog::sign_in_state(
            provider,
            &Outcome {
                stdout: &String::from_utf8_lossy(&stdout),
                stderr: &String::from_utf8_lossy(&stderr),
                exit: cli_exit(owner_code(status)),
                timed_out: false,
            },
        ),
        Err(e) if e.to_string() == "Provider timed out" => (CliState::Unknown, "timeout"),
        Err(_) => (CliState::Unknown, "unrecognized_output"),
    }
}

pub(crate) fn check_one(provider: &str) -> CliStatusRow {
    let mut row = CliStatusRow {
        provider: provider.into(),
        state: CliState::NotInstalled,
        version: String::new(),
        worker_pin_eligible: false,
        executable: None,
        editor_issue: None,
        reason: String::new(),
        sign_in_command: sign_in_command(provider)
            .iter()
            .map(|s| (*s).into())
            .collect(),
    };
    if !installed(provider) {
        return row;
    }
    let info = super::probe_one(provider);
    row.executable = super::binary(provider)
        .ok()
        .and_then(|p| p.into_os_string().into_string().ok())
        .filter(|s| !s.chars().any(char::is_control) && s.len() <= 1024);
    row.editor_issue = super::editor_issue(provider, &info.version).map(str::to_owned);
    row.version = info.version;
    row.worker_pin_eligible = info.worker_pin_eligible;
    let (state, reason) = sign_in(provider);
    row.state = state;
    row.reason = reason.into();
    row
}

/// Install and sign-in state of every CLI, checked in parallel.
pub(crate) fn cli_status() -> Vec<CliStatusRow> {
    thread::scope(|scope| {
        let workers = crate::worker::providers::CLIS
            .map(|provider| (provider, scope.spawn(move || check_one(provider))));
        workers
            .into_iter()
            .map(|(provider, worker)| {
                worker.join().unwrap_or_else(|_| CliStatusRow {
                    provider: provider.into(),
                    state: CliState::Unknown,
                    version: String::new(),
                    worker_pin_eligible: false,
                    executable: None,
                    editor_issue: None,
                    reason: "interrupted".into(),
                    sign_in_command: vec![],
                })
            })
            .collect()
    })
}

/// A bounded NDJSON exchange with one owned process. `step` sees `None`
/// first, then every JSON line; it queues lines to send and returns the
/// result when done. The owner lease is dropped at the end, so the owner
/// kills the provider's process group whatever happened.
pub(super) fn exchange_lines<T>(
    mut cmd: Command,
    owner: Option<std::io::PipeWriter>,
    timeout: Duration,
    max_bytes: usize,
    mut step: impl FnMut(Option<&Value>, &mut Vec<Value>) -> Result<Option<T>>,
) -> Result<T> {
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()?;
    let mut stdin = child.stdin.take();
    let stdout = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel::<Result<Vec<u8>, &'static str>>();
    let reader = thread::spawn(move || {
        let mut lines = BufReader::new(stdout);
        let mut used = 0usize;
        loop {
            let mut line = vec![];
            let room = (max_bytes - used) as u64 + 1;
            match (&mut lines).take(room).read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    used += n;
                    if used > max_bytes {
                        let _ = tx.send(Err("Provider exceeded output limit"));
                        return;
                    }
                    if tx.send(Ok(line)).is_err() {
                        return;
                    }
                }
            }
        }
    });
    let deadline = Instant::now() + timeout;
    let mut out = vec![];
    let mut state = step(None, &mut out);
    let result = loop {
        for line in out.drain(..) {
            let written = stdin.as_mut().map(|pipe| {
                pipe.write_all(format!("{line}\n").as_bytes())
                    .and_then(|()| pipe.flush())
            });
            if !matches!(written, Some(Ok(()))) {
                state = Err(anyhow::anyhow!("Provider ended before answering"));
            }
        }
        match state {
            Ok(Some(value)) => break Ok(value),
            Err(error) => break Err(error),
            Ok(None) => {}
        }
        let left = deadline.saturating_duration_since(Instant::now());
        state = match rx.recv_timeout(left) {
            Ok(Ok(line)) => match serde_json::from_slice::<Value>(&line) {
                Ok(record) => step(Some(&record), &mut out),
                Err(_) => Ok(None),
            },
            Ok(Err(message)) => break Err(anyhow::anyhow!(message)),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                break Err(anyhow::anyhow!("Provider timed out"));
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                break Err(anyhow::anyhow!("Provider ended before answering"));
            }
        };
    };
    drop(stdin.take());
    if let Some(pipe) = owner {
        // The owner terminates the provider's group and removes its scratch.
        drop(pipe);
    } else {
        // SAFETY: process_group(0) gave the child a fresh group with its PID,
        // and the child is not reaped yet, so the PID cannot be reused here.
        unsafe {
            libc::kill(-(child.id() as i32), libc::SIGKILL);
        }
    }
    let _ = child.wait();
    let _ = reader.join();
    result
}

/// The `codex app-server` JSON-RPC exchange: initialize, then page through `model/list`.
#[derive(Default)]
struct CodexScan {
    next_id: u64,
    pending: Option<(u64, bool)>,
    pages: usize,
    rows: Vec<ModelRow>,
}

impl CodexScan {
    fn request(&mut self, out: &mut Vec<Value>, method: &str, params: Value, init: bool) {
        self.next_id += 1;
        out.push(json!({"method": method, "id": self.next_id, "params": params}));
        self.pending = Some((self.next_id, init));
    }

    fn list(&mut self, out: &mut Vec<Value>, cursor: Option<String>) {
        let mut params = json!({"limit": 100, "includeHidden": true});
        if let Some(cursor) = cursor {
            params["cursor"] = json!(cursor);
        }
        self.request(out, "model/list", params, false);
    }

    fn step(
        &mut self,
        record: Option<&Value>,
        out: &mut Vec<Value>,
    ) -> Result<Option<Vec<ModelRow>>> {
        let Some(record) = record else {
            let client =
                json!({"clientInfo": {"name": "omni", "title": "omni", "version": "0.0.0"}});
            self.request(out, "initialize", client, true);
            return Ok(None);
        };
        let Some((id, init)) = self.pending else {
            return Ok(None);
        };
        if record.get("id").and_then(Value::as_u64) != Some(id) {
            return Ok(None);
        }
        if record.get("error").is_some() {
            bail!(if init {
                "codex initialize failed"
            } else {
                "codex model/list failed"
            });
        }
        if init {
            out.push(json!({"method": "initialized"}));
            self.list(out, None);
            return Ok(None);
        }
        let (rows, cursor) = catalog::codex_page(record.get("result").unwrap_or(&Value::Null))?;
        for row in rows {
            if !self.rows.iter().any(|r| r.id == row.id) {
                self.rows.push(row);
            }
        }
        self.pages += 1;
        match cursor {
            Some(cursor) if self.pages < MAX_MODEL_PAGES => {
                self.list(out, Some(cursor));
                Ok(None)
            }
            _ => Ok(Some(std::mem::take(&mut self.rows))),
        }
    }
}

/// Claude Code's model picker: one `list_models` control request, no user message.
fn claude_step(record: Option<&Value>, out: &mut Vec<Value>) -> Result<Option<Vec<ModelRow>>> {
    let Some(record) = record else {
        out.push(
            json!({"type": "control_request", "request_id": LIST_MODELS_REQUEST,
            "request": {"subtype": "list_models"}}),
        );
        return Ok(None);
    };
    let response = &record["response"];
    if record["type"] != "control_response" || response["request_id"] != LIST_MODELS_REQUEST {
        return Ok(None);
    }
    if response["subtype"] != "success" {
        bail!("claude list_models is not supported by this CLI");
    }
    catalog::claude_list(&response["response"]).map(Some)
}

/// Scans one CLI's catalog: `(source, rows)`.
pub(crate) fn scan_models(provider: &str) -> Result<(&'static str, Vec<ModelRow>)> {
    let (cmd, owner) = guard::command(provider, "", "", "models")?;
    match provider {
        "codex" => {
            let mut scan = CodexScan::default();
            let rows = exchange_lines(cmd, Some(owner), SCAN_TIMEOUT, MAX_SCAN_BYTES, |r, o| {
                scan.step(r, o)
            })?;
            Ok(("app-server", rows))
        }
        "claude" => Ok((
            "list_models",
            exchange_lines(cmd, Some(owner), SCAN_TIMEOUT, MAX_SCAN_BYTES, claude_step)?,
        )),
        "agy" => {
            let (status, stdout, _) = capture_observed(
                cmd,
                "",
                &AtomicBool::new(false),
                SCAN_TIMEOUT,
                None,
                Some(owner),
            )?;
            if !status.success() {
                bail!("agy models failed");
            }
            if stdout.len() > MAX_SCAN_BYTES {
                bail!("Provider exceeded output limit");
            }
            Ok(("cli", catalog::agy_list(&String::from_utf8_lossy(&stdout))))
        }
        _ => bail!("Unknown provider"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_and_catalog_arguments_are_fixed_per_cli() {
        assert_eq!(status_args("codex").unwrap(), ["login", "status"]);
        assert_eq!(status_args("claude").unwrap(), ["auth", "status"]);
        assert_eq!(status_args("agy").unwrap(), ["login", "--status"]);
        assert_eq!(
            models_args("codex").unwrap(),
            [
                "-c",
                "approval_policy=never",
                "-c",
                "features.plugins=false",
                "-s",
                "read-only",
                "-a",
                "never",
                "app-server"
            ]
        );
        let claude = models_args("claude").unwrap();
        assert!(claude.starts_with(&[
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json"
        ]));
        assert!(
            !claude.contains(&"--model"),
            "a catalog scan never names a model"
        );
        assert_eq!(models_args("agy").unwrap(), ["models"]);
        assert!(status_args("other").is_err() && models_args("other").is_err());
    }

    #[test]
    fn sign_in_commands_are_fixed_per_cli() {
        assert_eq!(sign_in_command("codex"), ["codex", "login"]);
        assert_eq!(sign_in_command("claude"), ["claude", "auth", "login"]);
        assert_eq!(sign_in_command("agy"), ["agy", "login"]);
    }

    #[test]
    fn owner_status_codes_never_read_as_signed_out() {
        assert_eq!(status_code(0), 0);
        assert_eq!(status_code(1), SIGNED_OUT);
        assert_eq!(status_code(2), OTHER_EXIT);
        assert_eq!(cli_exit(0), Some(0));
        assert_eq!(cli_exit(SIGNED_OUT), Some(1));
        // An owner failure exits 1 through `main` and is not a CLI answer.
        assert_eq!(cli_exit(1), Some(2));
        assert_eq!(cli_exit(OTHER_EXIT), Some(2));
    }

    fn sh(script: &str) -> Command {
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", script]);
        cmd
    }

    #[test]
    fn line_exchange_answers_requests_until_done() {
        let echo = sh("while read line; do echo \"$line\"; done");
        let got = exchange_lines(
            echo,
            None,
            Duration::from_secs(5),
            1 << 20,
            |record, out| match record {
                None => {
                    out.push(json!({"n": 1}));
                    Ok(None)
                }
                Some(v) if v["n"] == 3 => Ok(Some("done")),
                Some(v) => {
                    out.push(json!({"n": v["n"].as_i64().unwrap() + 1}));
                    Ok(None)
                }
            },
        )
        .unwrap();
        assert_eq!(got, "done");
    }

    #[test]
    fn line_exchange_is_bounded_by_time_and_output() {
        let start = Instant::now();
        let silent = sh("sleep 30");
        let err = exchange_lines(silent, None, Duration::from_millis(300), 1 << 20, |_, _| {
            Ok(None::<()>)
        })
        .unwrap_err();
        assert_eq!(err.to_string(), "Provider timed out");
        assert!(start.elapsed() < Duration::from_secs(5));
        let noisy = sh("yes '{\"a\":1}'");
        let err = exchange_lines(noisy, None, Duration::from_secs(5), 4096, |_, _| {
            Ok(None::<()>)
        })
        .unwrap_err();
        assert_eq!(err.to_string(), "Provider exceeded output limit");
        let gone = sh("exit 0");
        let err = exchange_lines(gone, None, Duration::from_secs(5), 4096, |_, _| {
            Ok(None::<()>)
        })
        .unwrap_err();
        assert_eq!(err.to_string(), "Provider ended before answering");
    }

    #[test]
    fn codex_scan_pages_through_model_list() {
        let mut scan = CodexScan::default();
        let mut out = vec![];
        assert!(scan.step(None, &mut out).unwrap().is_none());
        assert_eq!(out[0]["method"], "initialize");
        let init = out[0]["id"].clone();
        out.clear();
        assert!(
            scan.step(Some(&json!({"id": init, "result": {}})), &mut out)
                .unwrap()
                .is_none()
        );
        assert_eq!(out[0]["method"], "initialized");
        assert_eq!(out[1]["method"], "model/list");
        assert_eq!(out[1]["params"]["includeHidden"], true);
        let first = out[1]["id"].clone();
        out.clear();
        let page = json!({"id": first, "result": {"data": [{"model": "a"}], "nextCursor": "c2"}});
        assert!(scan.step(Some(&page), &mut out).unwrap().is_none());
        assert_eq!(out[0]["params"]["cursor"], "c2");
        let second = out[0]["id"].clone();
        out.clear();
        // Unrelated notifications are ignored.
        assert!(
            scan.step(Some(&json!({"method": "note"})), &mut out)
                .unwrap()
                .is_none()
        );
        let last = json!({"id": second, "result": {"data": [{"model": "b"}, {"model": "a"}]}});
        let rows = scan.step(Some(&last), &mut out).unwrap().unwrap();
        assert_eq!(
            rows.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(),
            ["a", "b"]
        );
        let mut failing = CodexScan::default();
        failing.step(None, &mut out).unwrap();
        let id = out.last().unwrap()["id"].clone();
        assert!(
            failing
                .step(
                    Some(&json!({"id": id, "error": {"message": "x"}})),
                    &mut out
                )
                .is_err()
        );
    }

    #[test]
    fn claude_scan_sends_one_control_request_and_no_user_message() {
        let mut out = vec![];
        assert!(claude_step(None, &mut out).unwrap().is_none());
        assert_eq!(out.len(), 1);
        assert_eq!(out[0]["type"], "control_request");
        assert_eq!(out[0]["request"]["subtype"], "list_models");
        out.clear();
        assert!(
            claude_step(Some(&json!({"type": "system"})), &mut out)
                .unwrap()
                .is_none()
        );
        assert!(out.is_empty());
        let answer = json!({"type": "control_response", "response": {
            "request_id": LIST_MODELS_REQUEST, "subtype": "success",
            "response": {"models": [{"value": "sonnet"}]}}});
        assert_eq!(
            claude_step(Some(&answer), &mut out).unwrap().unwrap()[0].id,
            "sonnet"
        );
        let refused = json!({"type": "control_response", "response": {
            "request_id": LIST_MODELS_REQUEST, "subtype": "error"}});
        assert!(claude_step(Some(&refused), &mut out).is_err());
    }
}
