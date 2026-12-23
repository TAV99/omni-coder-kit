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
    ensure!(review_fits(text), "MCP review exceeds the display limit");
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

fn review_fits(text: &str) -> bool {
    text.len() <= 4096 && display_lines(text) <= 24
}

fn display_lines(text: &str) -> usize {
    text.split('\n')
        .map(|line| {
            let cells: usize = line
                .chars()
                .map(|c| {
                    if matches!(c as u32, 0x01c4..=0x01cc | 0x01f1..=0x01f3 | 0x0478..=0x0479) {
                        8
                    } else if matches!(c as u32, 0x1100..=0x115f | 0x2329..=0x232a | 0x2e80..=0xa4cf |
                0xac00..=0xd7a3 | 0xf900..=0xfaff | 0xfe10..=0xfe19 | 0xfe30..=0xfe6f |
                0xff01..=0xff60 | 0xffe0..=0xffe6 | 0x1f000..=0x1faff | 0x20000..=0x3fffd)
                    {
                        2
                    } else if c.is_ascii()
                        || matches!(c as u32,
                        0x00a0..=0x024f | 0x0300..=0x036f | 0x0370..=0x052f |
                        0x1e00..=0x1eff | 0x2000..=0x2027)
                    {
                        1
                    } else {
                        8
                    }
                })
                .sum();
            cells.max(1).div_ceil(40)
        })
        .sum()
}

#[cfg(test)]
mod sec1_tests {
    use super::*;

    #[test]
    fn sec1_dialog_boundary() {
        assert!(review_fits(&"x".repeat(40 * 24)));
        assert!(!review_fits(&"x".repeat(40 * 24 + 1)));
    }
    #[test]
    fn sec1_dialog_short_lines() {
        assert!(review_fits(&vec!["x"; 24].join("\n")));
        assert!(!review_fits(&vec!["x"; 25].join("\n")));
    }
    #[test]
    fn sec1_dialog_wrap_measurement() {
        assert_eq!(display_lines(&"x".repeat(81)), 3);
    }
    #[test]
    fn sec1_dialog_unmeasured_scripts_use_eight_cells() {
        for c in ['\u{1242b}', '\u{fdfd}', '\u{0e01}'] {
            assert_eq!(display_lines(&c.to_string().repeat(6)), 2);
            assert!(!review_fits(&c.to_string().repeat(121)));
        }
    }
    #[test]
    fn sec1_dialog_combining_marks_and_vietnamese_use_one_cell() {
        assert_eq!(display_lines(&"\u{0301}".repeat(41)), 2);
        let text = "Tiếng Việt: kiểm tra quyền truy cập.";
        assert_eq!(display_lines(text), text.chars().count().div_ceil(40));
        assert!(review_fits(text));
    }
    #[test]
    fn sec1_dialog_digraphs_use_eight_cells() {
        for range in [0x01c4..=0x01cc, 0x01f1..=0x01f3, 0x0478..=0x0479] {
            for code in range {
                let text = char::from_u32(code).unwrap().to_string();
                assert_eq!(display_lines(&text.repeat(6)), 2, "U+{code:04X}");
                assert!(!review_fits(&text.repeat(121)), "U+{code:04X}");
            }
        }
    }
    #[test]
    fn sec1_dialog_wide_measurement() {
        for c in ["界", "😀", "Ａ"] {
            assert_eq!(display_lines(&c.repeat(21)), 2, "{c}");
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod sec1_fixture;
