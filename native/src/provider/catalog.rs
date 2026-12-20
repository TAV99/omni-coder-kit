//! Sign-in states and model catalogs read from each CLI's own output.
//! Pure parsing: no process, no file. Raw output never leaves this module;
//! callers keep only the parsed state, a fixed reason code and screened rows.
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// agy's effort levels (verified on agy 1.4.12, `lib/squad/runtimes/agy-effort.js`).
pub(crate) const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
const MAX_LABEL: usize = 80;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum CliState {
    NotInstalled,
    SignedOut,
    Ready,
    Unknown,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ModelRow {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub resolved_model: String,
    #[serde(default)]
    pub efforts: Vec<String>,
    #[serde(default)]
    pub default_effort: String,
}

/// What one bounded status command produced.
pub(crate) struct Outcome<'a> {
    pub stdout: &'a str,
    pub stderr: &'a str,
    pub exit: Option<i32>,
    pub timed_out: bool,
}

/// `""` is the CLI default; otherwise a short lowercase word.
pub(crate) fn valid_effort(effort: &str) -> bool {
    effort.len() <= 16 && effort.chars().all(|c| c.is_ascii_lowercase())
}

/// The sign-in state and a fixed reason code (empty when the state is clear).
pub(crate) fn sign_in_state(provider: &str, o: &Outcome) -> (CliState, &'static str) {
    if o.timed_out {
        return (CliState::Unknown, "timeout");
    }
    if o.stderr.to_ascii_lowercase().contains("keyring is locked") {
        return (CliState::Unknown, "keyring_locked");
    }
    let state = match provider {
        "codex" => {
            let text = format!("{}\n{}", o.stdout, o.stderr).to_ascii_lowercase();
            if text.contains("not logged in") {
                Some(CliState::SignedOut)
            } else if text.contains("logged in") {
                Some(CliState::Ready)
            } else {
                None
            }
        }
        "claude" => serde_json::from_str::<Value>(o.stdout.trim())
            .ok()
            .and_then(|v| v.get("loggedIn").and_then(Value::as_bool))
            .map(|yes| {
                if yes {
                    CliState::Ready
                } else {
                    CliState::SignedOut
                }
            }),
        "agy" => match o.exit {
            Some(0) => Some(CliState::Ready),
            Some(1) => Some(CliState::SignedOut),
            _ => None,
        },
        _ => None,
    };
    state.map_or((CliState::Unknown, "unrecognized_output"), |s| (s, ""))
}

fn text(v: Option<&Value>) -> Option<&str> {
    v.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// Keeps a row only when its id is a valid model id and nothing in it looks
/// like a credential. A label that is unsafe to show falls back to the id.
fn screened(mut row: ModelRow) -> Option<ModelRow> {
    if !crate::valid_model(&row.id) || row.id.is_empty() {
        return None;
    }
    for value in [&row.id, &row.label, &row.resolved_model] {
        crate::context::check_text(value).ok()?;
    }
    if row.label.is_empty() || row.label.chars().any(char::is_control) {
        row.label = row.id.clone();
    }
    row.label = row.label.chars().take(MAX_LABEL).collect();
    if !crate::valid_model(&row.resolved_model) {
        row.resolved_model.clear();
    }
    row.efforts.retain(|e| !e.is_empty() && valid_effort(e));
    if !valid_effort(&row.default_effort) || !row.efforts.contains(&row.default_effort) {
        row.default_effort.clear();
    }
    Some(row)
}

fn push(rows: &mut Vec<ModelRow>, row: ModelRow) {
    if let Some(row) = screened(row)
        && !rows.iter().any(|r| r.id == row.id)
    {
        rows.push(row);
    }
}

/// One `model/list` result from `codex app-server`: visible rows and the next cursor.
pub(crate) fn codex_page(result: &Value) -> Result<(Vec<ModelRow>, Option<String>)> {
    let data = result
        .get("data")
        .and_then(Value::as_array)
        .context("model/list returned no data array")?;
    let mut rows = Vec::new();
    for row in data {
        if row.get("hidden").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let Some(id) = text(row.get("model")).or_else(|| text(row.get("id"))) else {
            continue;
        };
        let efforts = row
            .get("supportedReasoningEfforts")
            .and_then(Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(|e| text(e.get("reasoningEffort")).or_else(|| e.as_str()))
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default();
        push(
            &mut rows,
            ModelRow {
                id: id.into(),
                label: text(row.get("displayName")).unwrap_or(id).into(),
                is_default: row.get("isDefault").and_then(Value::as_bool) == Some(true),
                resolved_model: String::new(),
                efforts,
                default_effort: text(row.get("defaultReasoningEffort")).unwrap_or("").into(),
            },
        );
    }
    Ok((rows, text(result.get("nextCursor")).map(str::to_owned)))
}

/// The `list_models` control response from Claude Code. `default` is not a
/// model: it names which row a session without `--model` runs.
pub(crate) fn claude_list(response: &Value) -> Result<Vec<ModelRow>> {
    let list = response
        .get("models")
        .and_then(Value::as_array)
        .context("list_models returned no models")?;
    let default_runs = list
        .iter()
        .find(|r| text(r.get("value")) == Some("default"))
        .and_then(|r| text(r.get("resolvedModel")));
    let mut rows = Vec::new();
    for row in list {
        let Some(id) = text(row.get("value")) else {
            continue;
        };
        if id == "default" || row.get("disabled").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let resolved = text(row.get("resolvedModel")).unwrap_or("");
        let efforts = if row.get("supportsEffort").and_then(Value::as_bool) == Some(true) {
            row.get("supportedEffortLevels")
                .and_then(Value::as_array)
                .map(|l| {
                    l.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_owned)
                        .collect()
                })
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        push(
            &mut rows,
            ModelRow {
                id: id.into(),
                label: text(row.get("displayName")).unwrap_or(id).into(),
                is_default: !resolved.is_empty() && default_runs == Some(resolved),
                resolved_model: resolved.into(),
                efforts,
                default_effort: String::new(),
            },
        );
    }
    Ok(rows)
}

/// agy's effort rules: a level suffix fixes the effort, Claude models via agy
/// take none, and other models accept every level with no known default.
pub(crate) fn agy_efforts(id: &str) -> (Vec<String>, String) {
    if let Some(level) = EFFORTS.iter().find(|e| id.ends_with(&format!("-{e}"))) {
        return (vec![(*level).into()], (*level).into());
    }
    if id.to_ascii_lowercase().starts_with("claude-") {
        return (Vec::new(), String::new());
    }
    (EFFORTS.map(String::from).to_vec(), String::new())
}

fn agy_row(id: &str, label: &str) -> ModelRow {
    let (efforts, default_effort) = agy_efforts(id);
    ModelRow {
        id: id.into(),
        label: if label.is_empty() { id } else { label }.into(),
        efforts,
        default_effort,
        ..ModelRow::default()
    }
}

/// `agy models`: JSON when the CLI prints it, else one model per line.
pub(crate) fn agy_list(stdout: &str) -> Vec<ModelRow> {
    let trimmed = stdout.trim();
    let mut rows = Vec::new();
    if let Ok(parsed) = serde_json::from_str::<Value>(trimmed) {
        let list = parsed
            .as_array()
            .or_else(|| parsed.get("models").and_then(Value::as_array))
            .or_else(|| parsed.get("data").and_then(Value::as_array));
        for m in list.into_iter().flatten() {
            let id = m.as_str().map(str::trim).or_else(|| {
                text(m.get("id"))
                    .or_else(|| text(m.get("name")))
                    .or_else(|| text(m.get("model")))
            });
            let Some(id) = id else { continue };
            let label = text(m.get("display_name"))
                .or_else(|| text(m.get("label")))
                .or_else(|| text(m.get("name")))
                .unwrap_or("");
            push(&mut rows, agy_row(id, label));
        }
        return rows;
    }
    for line in trimmed.lines().map(str::trim) {
        if line.is_empty()
            || line
                .to_ascii_lowercase()
                .starts_with("fetching available models")
        {
            continue;
        }
        let (id, label) = match line.split_once('\t') {
            Some((id, rest)) => (id.trim(), rest.trim()),
            None => line
                .split_once(char::is_whitespace)
                .map_or((line, ""), |(a, b)| (a, b.trim())),
        };
        push(&mut rows, agy_row(id, label));
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn out(stdout: &str, stderr: &str, exit: Option<i32>) -> Outcome<'static> {
        Outcome {
            stdout: Box::leak(stdout.to_owned().into_boxed_str()),
            stderr: Box::leak(stderr.to_owned().into_boxed_str()),
            exit,
            timed_out: false,
        }
    }

    #[test]
    fn codex_sign_in_reads_login_status_text() {
        let ready = out("Logged in using ChatGPT\n", "", Some(0));
        assert_eq!(sign_in_state("codex", &ready), (CliState::Ready, ""));
        let signed_out = out("", "Not logged in\n", Some(1));
        assert_eq!(
            sign_in_state("codex", &signed_out),
            (CliState::SignedOut, "")
        );
    }

    #[test]
    fn claude_sign_in_reads_the_logged_in_field() {
        let ready = out(r#"{"loggedIn":true,"authMethod":"claude.ai"}"#, "", Some(0));
        assert_eq!(sign_in_state("claude", &ready), (CliState::Ready, ""));
        let signed_out = out(r#"{"loggedIn":false}"#, "", Some(1));
        assert_eq!(
            sign_in_state("claude", &signed_out),
            (CliState::SignedOut, "")
        );
    }

    #[test]
    fn agy_sign_in_reads_the_exit_code() {
        assert_eq!(
            sign_in_state("agy", &out("", "", Some(0))),
            (CliState::Ready, "")
        );
        assert_eq!(
            sign_in_state("agy", &out("", "", Some(1))),
            (CliState::SignedOut, "")
        );
        assert_eq!(
            sign_in_state("agy", &out("", "", Some(2))),
            (CliState::Unknown, "unrecognized_output")
        );
    }

    #[test]
    fn unclear_sign_in_is_unknown_with_a_fixed_reason() {
        let mut hung = out("", "", None);
        hung.timed_out = true;
        for provider in ["codex", "claude", "agy"] {
            assert_eq!(
                sign_in_state(provider, &hung),
                (CliState::Unknown, "timeout")
            );
        }
        let locked = out("", "error: secret keyring is locked\n", Some(1));
        assert_eq!(
            sign_in_state("agy", &locked),
            (CliState::Unknown, "keyring_locked")
        );
        assert_eq!(
            sign_in_state("codex", &locked),
            (CliState::Unknown, "keyring_locked")
        );
        let garbage = out("{not json", "", Some(0));
        assert_eq!(
            sign_in_state("claude", &garbage),
            (CliState::Unknown, "unrecognized_output")
        );
        assert_eq!(
            sign_in_state("codex", &out("", "", Some(0))),
            (CliState::Unknown, "unrecognized_output")
        );
    }

    #[test]
    fn codex_page_drops_hidden_rows_and_keeps_efforts() {
        let page = json!({
            "data": [
                {"model": "gpt-6.1-sol", "displayName": "GPT-6.1 Sol", "isDefault": true,
                 "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "high"}],
                 "defaultReasoningEffort": "high"},
                {"id": "gpt-6-mini", "supportedReasoningEfforts": []},
                {"model": "secret-preview", "hidden": true},
                {"model": "-bad"}
            ],
            "nextCursor": "page-2"
        });
        let (rows, cursor) = codex_page(&page).unwrap();
        assert_eq!(cursor.as_deref(), Some("page-2"));
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].id, "gpt-6.1-sol");
        assert_eq!(rows[0].label, "GPT-6.1 Sol");
        assert!(rows[0].is_default);
        assert_eq!(rows[0].efforts, ["low", "high"]);
        assert_eq!(rows[0].default_effort, "high");
        assert_eq!(rows[1].label, "gpt-6-mini");
        assert!(rows[1].efforts.is_empty());
        let (_, last) = codex_page(&json!({"data": [], "nextCursor": null})).unwrap();
        assert_eq!(last, None);
        assert!(codex_page(&json!({"items": []})).is_err());
    }

    #[test]
    fn claude_list_keeps_aliases_resolution_and_default() {
        let response = json!({"models": [
            {"value": "default", "resolvedModel": "claude-opus-5-5"},
            {"value": "opus", "displayName": "Opus", "resolvedModel": "claude-opus-5-5",
             "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]},
            {"value": "sonnet", "resolvedModel": "claude-sonnet-5-5", "supportsEffort": false,
             "supportedEffortLevels": ["low"]},
            {"value": "old", "disabled": true},
            {"value": "opus"}
        ]});
        let rows = claude_list(&response).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].id, "opus");
        assert_eq!(rows[0].resolved_model, "claude-opus-5-5");
        assert!(rows[0].is_default);
        assert_eq!(rows[0].efforts, ["low", "medium", "high"]);
        assert_eq!(rows[1].id, "sonnet");
        assert!(!rows[1].is_default);
        assert!(rows[1].efforts.is_empty());
        assert!(claude_list(&json!({"error": "unsupported"})).is_err());
    }

    #[test]
    fn agy_list_reads_json_or_text_and_derives_efforts() {
        let text = "Fetching available models...\n\
                    gemini-3.8-flash-high\tGemini 3.8 Flash (high)\n\
                    gemini-3.1-pro Gemini 3.1 Pro\n\
                    claude-sonnet-4-6\n";
        let rows = agy_list(text);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0].label, "Gemini 3.8 Flash (high)");
        assert_eq!(rows[0].efforts, ["high"]);
        assert_eq!(rows[0].default_effort, "high");
        assert_eq!(rows[1].label, "Gemini 3.1 Pro");
        assert_eq!(rows[1].efforts, EFFORTS);
        assert_eq!(rows[1].default_effort, "");
        assert!(rows[2].efforts.is_empty());
        let json_rows =
            agy_list(r#"{"models":[{"id":"gemini-3.1-pro","display_name":"Pro"},"gemini-x-low"]}"#);
        assert_eq!(json_rows.len(), 2);
        assert_eq!(json_rows[0].label, "Pro");
        assert_eq!(json_rows[1].efforts, ["low"]);
        assert!(agy_list("").is_empty());
    }

    #[test]
    fn rows_that_fail_screening_are_dropped() {
        let page = json!({"data": [
            {"model": "ok-model", "displayName": "line\nbreak"},
            {"model": "leak", "displayName": "sk-ant-abc"},
            {"model": "x".repeat(121)}
        ]});
        let (rows, _) = codex_page(&page).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(
            rows[0].label, "ok-model",
            "a label with a control character falls back to the id"
        );
    }

    #[test]
    fn effort_values_are_short_lowercase_words() {
        for ok in ["", "low", "xhigh", "max"] {
            assert!(valid_effort(ok), "{ok}");
        }
        for bad in ["High", "-x", "a b", "verylongeffortvalue", "1"] {
            assert!(!valid_effort(bad), "{bad}");
        }
    }
}
