//! Project inventory only. No extension command, hook or tool is executed.
use crate::{
    Agent, context, validate_team,
    workspace::{Files, hash},
};
use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

const LIMIT: usize = 256;
const CONFIG_BYTES: usize = 128 * 1024;
pub(crate) type Manifest = BTreeMap<String, Files>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    project: PathBuf,
    team: Option<Vec<Agent>>,
}

// Hash the exact prompt inputs. Reopening files here could bless different bytes.
pub(crate) fn verify_inputs(team: &[Agent], inputs: &HashMap<&str, String>) -> Result<Manifest> {
    let mut resolved = Manifest::new();
    let mut seen = BTreeMap::new();
    for a in team.iter().filter(|a| !a.skills.is_empty()) {
        let input: Value = serde_json::from_str(&inputs[a.name.as_str()])?;
        let mut pins = Files::new();
        for name in &a.skills {
            let digest = hash(
                input["skills"][name]
                    .as_str()
                    .context("Missing skill input")?,
            );
            ensure!(
                seen.insert(name, digest.clone())
                    .is_none_or(|old| old == digest),
                "Skill {name} changed during preparation"
            );
            ensure!(
                a.skill_pins.is_empty() || a.skill_pins.get(name) == Some(&digest),
                "{} skill pin mismatch for {name}",
                a.name
            );
            pins.insert(name.clone(), digest);
        }
        resolved.insert(a.name.clone(), pins);
    }
    Ok(resolved)
}

fn missing(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<std::io::Error>()
        .is_some_and(|e| e.kind() == ErrorKind::NotFound)
}

fn names(root: &Path) -> Result<BTreeSet<String>> {
    let dir = context::checked_path(root, Path::new(".agents/skills"))?;
    let mut names = BTreeSet::new();
    for (index, entry) in fs::read_dir(dir)?.enumerate() {
        ensure!(index < LIMIT, "Skill inventory too large");
        let name = entry?.file_name();
        if let Some(id) = name
            .to_str()
            .filter(|s| context::skill_name(s) && context::check_text(s).is_ok())
        {
            names.insert(id.to_owned());
        }
    }
    Ok(names)
}

fn config(root: &Path, file: &str, key: &str) -> Result<BTreeMap<String, Value>> {
    let path = context::checked_path(root, Path::new(file))?;
    let mut budget = CONFIG_BYTES;
    let raw = context::read_text(&path, &mut budget)?;
    let config: Value = serde_json::from_str(&raw)?;
    ensure!(config.is_object(), "Invalid extension config");
    let mut entries = BTreeMap::new();
    if let Some(value) = config.get(key) {
        let items = value.as_object().context("Invalid config section")?;
        ensure!(items.len() <= LIMIT, "Extension inventory too large");
        for (name, item) in items {
            ensure!(
                !name.is_empty()
                    && name.len() <= 120
                    && name
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_.@".contains(&b)),
                "Invalid extension identifier"
            );
            context::check_text(name)?;
            let metadata = if key == "enabledPlugins" {
                json!({"configured":item.as_bool().context("Invalid plugin flag")?,"enabled":false})
            } else {
                ensure!(item.is_object(), "Invalid MCP declaration");
                json!({"access":"unsupported"})
            };
            entries.insert(name.clone(), metadata);
        }
    }
    Ok(entries)
}

fn source<T: Default>(result: Result<T>) -> (&'static str, T) {
    match result {
        Ok(items) => ("ok", items),
        Err(e) if missing(&e) => ("absent", T::default()),
        Err(_) => ("blocked", T::default()),
    }
}

pub(crate) fn inspect(q: Query) -> Result<Value> {
    let root = &q.project;
    ensure!(
        root.is_absolute() && root.is_dir() && root.canonicalize()?.as_os_str() == root.as_os_str(),
        "Use a canonical absolute project directory"
    );
    if let Some(team) = &q.team {
        validate_team(team)?;
    }
    let team = q.team.as_deref().unwrap_or_default();
    let (skill_status, mut ids) = source(names(root));
    ids.extend(team.iter().flat_map(|a| a.skills.iter().cloned()));
    let mut skills = BTreeMap::new();
    for id in ids {
        let mut budget = context::SKILL_BYTES;
        let meta = match context::read_skill(root, &id, &mut budget) {
            Ok(text) => json!({"status":"available","bytes":text.len(),"sha256":hash(text)}),
            Err(e) if missing(&e) => json!({"status":"missing"}),
            Err(_) => json!({"status":"blocked"}),
        };
        skills.insert(id, meta);
    }
    let mut agents = BTreeMap::new();
    for a in team {
        let mut pins = Files::new();
        let mut bytes = 0;
        let mut issues = BTreeSet::new();
        for id in &a.skills {
            let meta = &skills[id];
            if let Some(digest) = meta["sha256"].as_str() {
                pins.insert(id.clone(), digest.to_owned());
                bytes += meta["bytes"].as_u64().unwrap_or_default();
                if a.skill_pins.get(id).is_some_and(|pin| pin != digest) {
                    issues.insert("pin_mismatch");
                }
            } else {
                issues.insert("unavailable");
            }
        }
        if bytes > context::SKILL_BYTES as u64 {
            issues.insert("over_budget");
        }
        agents.insert(
            &a.name,
            crate::with_effort(
                json!({
                    "provider":a.provider, "model":a.model, "role":a.role,
                    "fallback_workers":a.fallback_workers, "fallback_clis":a.fallback_clis,
                    "skills":a.skills, "skill_pins":pins, "bytes":bytes,
                    "ready":issues.is_empty(), "issues":issues,
                }),
                &a.effort,
            ),
        );
    }
    let (mcp_status, mcp) = source(config(root, ".mcp.json", "mcpServers"));
    let (plugin_status, plugins) = source(config(root, ".claude/settings.json", "enabledPlugins"));
    Ok(json!({
        "project":root, "skills":skills, "agents":agents, "mcp":mcp, "plugins":plugins,
        "sources":{"skills":skill_status,"mcp":mcp_status,"plugins":plugin_status},
        "policy":{
            "skill_bytes":context::SKILL_BYTES, "max_skills":context::MAX_SKILLS,
            "mcp":"unsupported", "plugins":"unsupported"
        }
    }))
}
