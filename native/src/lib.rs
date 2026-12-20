//! Shared contracts for the native service and local clients.
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
mod extensions;
mod memory;
mod routes;
mod run_budget;
mod usage;
pub use routes::FallbackCli;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Agent {
    pub name: String,
    pub role: String,
    pub provider: String,
    #[serde(default)]
    pub model: String,
    /// Reasoning effort for this CLI model; empty means the CLI default.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub effort: String,
    pub connection: String,
    pub permission: String,
    #[serde(default)]
    pub instructions: String,
    #[serde(default)]
    pub scope: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub edit_files: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub create_files: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shared_files: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fallback_workers: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fallback_clis: Vec<FallbackCli>,
    #[serde(default)]
    pub skills: Vec<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub skill_pins: std::collections::BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ProviderInfo {
    pub provider: String,
    pub version: String,
    pub available: bool,
    /// The complete version result fits the worker policy without truncation.
    #[serde(default)]
    pub worker_pin_eligible: bool,
    pub detail: String,
}

pub fn default_team() -> Vec<Agent> {
    [
        ("Lead", "lead", "codex"),
        ("Backend", "worker", "claude"),
        ("Frontend", "worker", "agy"),
        ("Review", "reviewer", "codex"),
    ]
    .into_iter()
    .map(|(name, role, provider)| Agent {
        name: name.into(),
        role: role.into(),
        provider: provider.into(),
        model: String::new(),
        effort: String::new(),
        connection: "cli".into(),
        permission: "prompt".into(),
        instructions: String::new(),
        scope: String::new(),
        edit_files: vec![],
        create_files: vec![],
        shared_files: vec![],
        fallback_workers: vec![],
        fallback_clis: vec![],
        skills: vec![],
        skill_pins: Default::default(),
    })
    .collect()
}

pub fn label(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 80
        && s == s.trim()
        && s.chars().all(|c| c.is_alphanumeric() || " _-".contains(c))
}

/// Adds `effort` to a reply only when one was chosen, so replies without one keep their earlier shape.
pub(crate) fn with_effort(mut v: serde_json::Value, effort: &str) -> serde_json::Value {
    if !effort.is_empty() {
        v["effort"] = serde_json::json!(effort);
    }
    v
}

fn valid_model(model: &str) -> bool {
    model.len() <= 120
        && !model.starts_with('-')
        && model
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "-_.:[]".contains(c))
}

pub fn validate_team(team: &[Agent]) -> Result<()> {
    validate_recorded_team(team)?;
    for a in team {
        let mut names = HashSet::new();
        ensure!(
            a.skills
                .iter()
                .all(|s| names.insert(s.to_ascii_lowercase())),
            "Duplicate skills for {}",
            a.name
        );
    }
    Ok(())
}

// P0 and P1 allowed repeated skills. Keep their review evidence readable.
fn validate_recorded_team(team: &[Agent]) -> Result<()> {
    ensure!(
        (3..=6).contains(&team.len()),
        "Expected a Lead, 1–4 workers and a reviewer"
    );
    let mut names = HashSet::new();
    for a in team {
        for value in [&a.name, &a.instructions, &a.model, &a.scope] {
            context::check_text(value)?;
        }
        for skill in &a.skills {
            context::check_text(skill)?;
        }
        ensure!(
            label(&a.name)
                && a.name.to_lowercase() != "core"
                && names.insert(a.name.to_lowercase()),
            "Invalid or duplicate agent name"
        );
        ensure!(
            matches!(a.role.as_str(), "lead" | "worker" | "reviewer"),
            "Unsupported role"
        );
        ensure!(
            matches!(a.provider.as_str(), "codex" | "agy" | "claude"),
            "Unknown provider"
        );
        ensure!(
            matches!(a.connection.as_str(), "cli" | "api"),
            "Unsupported connection"
        );
        ensure!(
            a.connection != "api" || !a.model.is_empty(),
            "API requires an explicit model"
        );
        ensure!(valid_model(&a.model), "Invalid model identifier");
        ensure!(
            provider::catalog::valid_effort(&a.effort),
            "Invalid effort for {}",
            a.name
        );
        let mut providers = HashSet::from([a.provider.as_str()]);
        for cli in &a.fallback_clis {
            context::check_text(&cli.model)?;
            ensure!(
                team.iter().all(|member| member.connection == "cli")
                    && matches!(a.role.as_str(), "lead" | "reviewer")
                    && matches!(cli.provider.as_str(), "codex" | "claude" | "agy")
                    && providers.insert(&cli.provider)
                    && valid_model(&cli.model)
                    && provider::catalog::valid_effort(&cli.effort),
                "Role fallbacks require distinct CLI providers and valid models for a Lead or reviewer"
            );
        }
        ensure!(
            matches!(a.permission.as_str(), "read" | "prompt")
                || matches!(a.permission.as_str(), "propose" | "edit") && a.role == "worker",
            "Unsupported permission for role"
        );
        ensure!(
            a.scope.is_empty()
                || a.permission != "prompt"
                    && a.scope.len() <= 512
                    && !a.scope.contains(['\\', ':'])
                    && !a.scope.chars().any(char::is_control)
                    && a.scope
                        .trim_end_matches('/')
                        .split('/')
                        .all(|s| !s.is_empty() && !s.starts_with('.')),
            "Expected a relative project scope with read permission"
        );
        ensure!(
            a.skills.len() <= context::MAX_SKILLS
                && a.skills.iter().all(|s| context::skill_name(s)),
            "Invalid skills"
        );
        if !a.skill_pins.is_empty() {
            let valid_digest = |s: &String| {
                s.len() == 64
                    && s.bytes()
                        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            };
            ensure!(
                a.skill_pins.len() == a.skills.len()
                    && a.skills
                        .iter()
                        .all(|s| a.skill_pins.get(s).is_some_and(valid_digest)),
                "Skill pins must cover all selected skills with lowercase SHA-256 digests"
            );
        }
        ensure!(
            a.instructions.len() <= 4096 && !a.instructions.contains('\0'),
            "Invalid instructions"
        );
    }
    for role in ["lead", "reviewer"] {
        ensure!(
            team.iter().filter(|a| a.role == role).count() == 1,
            "Exactly one {role} required"
        );
    }
    for owner in team {
        let mut seen = HashSet::new();
        for name in &owner.fallback_workers {
            ensure!(
                owner.role == "worker"
                    && owner.connection == "cli"
                    && seen.insert(name)
                    && team.iter().any(|a| a.name == *name
                        && a.name != owner.name
                        && a.role == "worker"
                        && a.connection == "cli"
                        && a.permission == owner.permission),
                "Fallbacks must be distinct CLI workers with matching permission"
            );
        }
    }
    workspace::validate_editors(team)
}
pub mod client;
mod context;
mod conversation;
mod engine;
mod provider;
#[doc(hidden)]
pub use provider::provider_owner;
pub mod service;
mod store;

pub mod integration;
mod worker;
pub use worker::worker_preview;
mod workspace;

fn private_scratch() -> std::io::Result<tempfile::TempDir> {
    use std::os::unix::fs::PermissionsExt;
    tempfile::Builder::new()
        .prefix("omni-")
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir()
}

mod build;
#[cfg(target_os = "macos")]
mod dylibs;

mod graph;
mod interaction;

mod questions;

mod stream;

mod steering;

mod catalog_cache;
mod gateway;
mod quota;
mod strict_json;
mod tools;
