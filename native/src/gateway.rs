//! Project-scoped MCP gateway. Credentials never cross into worker processes.
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
};

mod registry;
mod transport;

#[derive(Clone, Serialize, Deserialize, Default)]
pub(super) struct Server {
    pub id: String,
    pub name: String,
    pub origin: String,
    pub command: Option<PathBuf>,
    pub args: Vec<String>,
    pub url: Option<String>,
    pub env: Vec<String>,
    pub headers: Vec<String>,
    pub pin: String,
    pub enabled: bool,
    pub tools: Vec<Tool>,
    pub roles: Vec<String>,
    pub grants: Vec<Grant>,
}

#[derive(Clone, Serialize, Deserialize, Default)]
pub(super) struct Tool {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
    pub read_only: bool,
}

#[derive(Clone, Serialize, Deserialize, Default)]
pub(super) struct Grant {
    pub role: String,
    pub operation: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Configure {
    project: PathBuf,
    action: String,
    id: Option<String>,
    pin: Option<String>,
    role: Option<String>,
    operation: Option<String>,
    enabled: Option<bool>,
    key: Option<String>,
    value: Option<String>,
    limit: Option<usize>,
}

use crate::engine::active;
use std::{process::Command, sync::Mutex, time::Duration};
mod session;

pub(crate) use session::{Run, exchange};

static CONFIG: Mutex<()> = Mutex::new(());
static DIALOG: Mutex<()> = Mutex::new(());

fn confirm(text: &str, cancel: &AtomicBool) -> Result<()> {
    let _guard = DIALOG
        .try_lock()
        .map_err(|_| anyhow::anyhow!("Another MCP confirmation is pending"))?;
    ensure!(
        text.len() <= 4096 && text.lines().count() <= 32,
        "MCP review exceeds the display limit"
    );
    let mut cmd = Command::new("/usr/bin/osascript");
    cmd.env_clear()
        .env("PATH", "/usr/bin:/bin")
        .current_dir("/")
        .args(["-l", "JavaScript", "-e", include_str!("gateway/confirm.js")]);
    let (status, out, _) =
        crate::provider::capture_process(cmd, text, cancel, Duration::from_secs(95))?;
    ensure!(
        status.success() && out == b"approve\n",
        "MCP action declined"
    );
    active(cancel)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Query {
    project: PathBuf,
}

pub(crate) fn inventory(home: &Path, params: Value) -> Result<Value> {
    let query: Query = serde_json::from_value(params)?;
    registry::inventory(home, &query.project)
}

pub(crate) fn configure(home: &Path, params: Value) -> Result<Value> {
    // Never echo JSON decoding errors containing a credential supplied by the owner.
    let req: Configure =
        serde_json::from_value(params).map_err(|_| anyhow::anyhow!("Invalid MCP settings"))?;
    let _guard = CONFIG
        .try_lock()
        .map_err(|_| anyhow::anyhow!("MCP configuration is busy"))?;
    if matches!(req.action.as_str(), "refresh" | "secret" | "authorize")
        || matches!(req.action.as_str(), "role" | "grant" | "enable") && req.enabled != Some(false)
        || req.action == "limit"
    {
        let review = if req.action == "limit" {
            format!(
                "Giới hạn số lần gọi MCP mỗi run · {}\n{}",
                req.limit.context("Missing limit")?,
                req.project.display()
            )
        } else {
            registry::review(home, &req)?
        };
        confirm(
            &crate::integration::visible(&review),
            &AtomicBool::new(false),
        )?;
    }
    registry::configure(home, req)?;
    Ok(json!({"ok":true}))
}
