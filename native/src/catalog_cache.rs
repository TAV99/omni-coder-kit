//! The last CLI check and each CLI's model catalog, kept in Core's data
//! directory. Only parsed fields are stored, never raw CLI output.
use crate::provider::catalog::ModelRow;
use anyhow::{Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};

const DAY: i64 = 24 * 60 * 60;
const MAX_FILE: u64 = 1024 * 1024;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Catalog {
    pub provider: String,
    pub source: String,
    pub cli_version: String,
    pub scanned_at: i64,
    pub models: Vec<ModelRow>,
}

fn root() -> Result<PathBuf> {
    Ok(crate::client::home()?.join("catalog"))
}

fn needs_scan(cached: Option<&Catalog>, version: &str, now: i64, refresh: bool) -> bool {
    refresh || cached.is_none_or(|c| c.cli_version != version || now - c.scanned_at >= DAY)
}

fn write_private(dir: &Path, name: &str, bytes: &[u8]) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let mut tmp = tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o600))
        .tempfile_in(dir)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(dir.join(name))?;
    Ok(())
}

fn read_private<T: for<'de> Deserialize<'de>>(path: &Path) -> Option<T> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.len() > MAX_FILE {
        return None;
    }
    serde_json::from_slice(&fs::read(path).ok()?).ok()
}

fn store_in(dir: &Path, catalog: &Catalog) -> Result<()> {
    write_private(
        dir,
        &format!("{}.json", catalog.provider),
        &serde_json::to_vec(catalog)?,
    )
}

fn lookup_in(dir: &Path, provider: &str) -> Option<Catalog> {
    read_private::<Catalog>(&dir.join(format!("{provider}.json")))
        .filter(|c| c.provider == provider)
}

/// The cached catalog of one CLI, without scanning. Validation reads this.
pub(crate) fn lookup(provider: &str) -> Option<Catalog> {
    lookup_in(&root().ok()?, provider)
}

fn check_choice(
    agent: &str,
    provider: &str,
    model: &str,
    effort: &str,
    lookup: &impl Fn(&str) -> Option<Catalog>,
) -> Result<()> {
    if model.is_empty() {
        // The CLI default model's effort levels are unknown.
        ensure!(
            effort.is_empty(),
            "Unsupported effort for {agent}: default {effort}"
        );
        return Ok(());
    }
    let catalog = lookup(provider);
    let row = catalog
        .as_ref()
        .and_then(|c| c.models.iter().find(|m| m.id == model));
    let Some(row) = row else {
        bail!("Unknown model for {agent}: {provider} {model}")
    };
    ensure!(
        effort.is_empty() || row.efforts.iter().any(|e| e == effort),
        "Unsupported effort for {agent}: {model} {effort}"
    );
    Ok(())
}

/// Every CLI agent's model and effort, and those of its fallback CLIs, must
/// be the CLI default or come from that CLI's catalog.
fn check_team_with(team: &[crate::Agent], lookup: impl Fn(&str) -> Option<Catalog>) -> Result<()> {
    for a in team.iter().filter(|a| a.connection == "cli") {
        check_choice(&a.name, &a.provider, &a.model, &a.effort, &lookup)?;
        for cli in &a.fallback_clis {
            check_choice(&a.name, &cli.provider, &cli.model, &cli.effort, &lookup)?;
        }
    }
    Ok(())
}

/// The discovery Lead's CLI, model and effort against the cached catalog.
pub(crate) fn check_lead(provider: &str, model: &str, effort: &str) -> Result<()> {
    check_choice("Lead", provider, model, effort, &lookup)
}

/// The team check against the cached catalogs. It never scans.
pub(crate) fn check_team(team: &[crate::Agent]) -> Result<()> {
    check_team_with(team, lookup)
}

/// Which catalog to keep after a scan, and a fixed error code (empty on success).
fn merge(cached: Option<Catalog>, scanned: Result<Catalog>) -> (Option<Catalog>, &'static str) {
    match scanned {
        Ok(fresh) if !fresh.models.is_empty() => (Some(fresh), ""),
        Ok(_) => (cached, "empty_catalog"),
        Err(e) => (
            cached,
            match e.to_string().as_str() {
                "Provider timed out" => "timeout",
                "Provider exceeded output limit" => "output_limit",
                _ => "scan_failed",
            },
        ),
    }
}

fn reply(provider: &str, catalog: Option<&Catalog>, error: &str) -> Value {
    match catalog {
        Some(c) => json!({"provider": provider, "source": c.source, "cli_version": c.cli_version,
            "scanned_at": c.scanned_at, "models": c.models, "error": error}),
        None => json!({"provider": provider, "source": "none", "cli_version": "",
            "scanned_at": null, "models": [], "error": error}),
    }
}

/// `v1.models`: the cached catalog, rescanned when asked, when the CLI
/// version changed or after a day.
pub(crate) fn models(provider: &str, refresh: bool) -> Result<Value> {
    ensure!(
        crate::worker::providers::CLIS.contains(&provider),
        "Unknown provider"
    );
    let dir = root()?;
    let cached = lookup_in(&dir, provider);
    if !crate::provider::installed(provider) {
        return Ok(reply(provider, cached.as_ref(), "not_installed"));
    }
    let version = crate::provider::probe_one(provider).version;
    let now = crate::quota::now();
    if !needs_scan(cached.as_ref(), &version, now, refresh) {
        return Ok(reply(provider, cached.as_ref(), ""));
    }
    let scanned = crate::provider::scan_models(provider).map(|(source, models)| Catalog {
        provider: provider.into(),
        source: source.into(),
        cli_version: version,
        scanned_at: now,
        models,
    });
    let fresh = scanned.as_ref().is_ok_and(|c| !c.models.is_empty());
    let (kept, error) = merge(cached, scanned);
    if fresh && let Some(catalog) = &kept {
        store_in(&dir, catalog)?;
    }
    Ok(reply(provider, kept.as_ref(), error))
}

#[derive(Serialize, Deserialize)]
struct Checked {
    checked_at: i64,
    rows: Vec<crate::provider::CliStatusRow>,
}

/// `v1.cli_status`: with `refresh` runs every CLI's check and keeps it;
/// without, returns the last check (none before the first one).
pub(crate) fn cli_status(refresh: bool) -> Result<Value> {
    let dir = crate::client::home()?;
    let path = dir.join("cli_status.json");
    let last = if refresh {
        let checked = Checked {
            checked_at: crate::quota::now(),
            rows: crate::provider::cli_status(),
        };
        write_private(&dir, "cli_status.json", &serde_json::to_vec(&checked)?)?;
        Some(checked)
    } else {
        read_private::<Checked>(&path)
    };
    Ok(match last {
        Some(c) => json!({"has_checked": true, "checked_at": c.checked_at, "rows": c.rows}),
        None => json!({"has_checked": false, "checked_at": null, "rows": []}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn catalog(version: &str, scanned_at: i64, ids: &[&str]) -> Catalog {
        Catalog {
            provider: "claude".into(),
            source: "list_models".into(),
            cli_version: version.into(),
            scanned_at,
            models: ids
                .iter()
                .map(|id| ModelRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    ..ModelRow::default()
                })
                .collect(),
        }
    }

    #[test]
    fn a_catalog_is_rescanned_on_request_version_change_or_age() {
        let fresh = catalog("2.1", 1_000, &["sonnet"]);
        assert!(!needs_scan(Some(&fresh), "2.1", 1_000 + DAY - 1, false));
        assert!(needs_scan(Some(&fresh), "2.1", 1_000, true));
        assert!(needs_scan(Some(&fresh), "2.2", 1_000, false));
        assert!(needs_scan(Some(&fresh), "2.1", 1_000 + DAY, false));
        assert!(needs_scan(None, "2.1", 1_000, false));
    }

    #[test]
    fn catalogs_are_private_files_that_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("catalog");
        store_in(&root, &catalog("2.1", 5, &["opus", "sonnet"])).unwrap();
        assert_eq!(
            fs::metadata(&root).unwrap().permissions().mode() & 0o777,
            0o700
        );
        let file = root.join("claude.json");
        assert_eq!(
            fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let read = lookup_in(&root, "claude").unwrap();
        assert_eq!(read.models.len(), 2);
        assert_eq!(read.cli_version, "2.1");
        assert!(lookup_in(&root, "codex").is_none());
        fs::write(&file, "{broken").unwrap();
        assert!(
            lookup_in(&root, "claude").is_none(),
            "an unreadable file is no catalog"
        );
    }

    fn listed(provider: &str) -> Option<Catalog> {
        let mut c = catalog("1", 0, &[]);
        c.provider = provider.into();
        c.models = match provider {
            "claude" => vec![
                ModelRow {
                    id: "opus".into(),
                    label: "Opus".into(),
                    efforts: vec!["low".into(), "high".into()],
                    ..ModelRow::default()
                },
                ModelRow {
                    id: "sonnet".into(),
                    label: "Sonnet".into(),
                    ..ModelRow::default()
                },
            ],
            "codex" => vec![ModelRow {
                id: "gpt-6.1-sol".into(),
                label: "Sol".into(),
                efforts: vec!["high".into()],
                ..ModelRow::default()
            }],
            _ => return None,
        };
        Some(c)
    }

    fn team() -> Vec<crate::Agent> {
        let mut team = crate::default_team();
        team[1].provider = "claude".into();
        team
    }

    #[test]
    fn team_models_and_efforts_must_come_from_the_catalog() {
        let check = |team: &[crate::Agent]| check_team_with(team, listed);
        let mut t = team();
        assert!(check(&t).is_ok(), "the CLI default is always allowed");
        t[1].model = "opus".into();
        t[1].effort = "high".into();
        assert!(check(&t).is_ok());
        t[1].effort = "max".into();
        assert_eq!(
            check(&t).unwrap_err().to_string(),
            "Unsupported effort for Backend: opus max"
        );
        t[1].model = "sonnet".into();
        t[1].effort = "low".into();
        assert!(
            check(&t).is_err(),
            "a model without effort levels takes no effort"
        );
        t[1].effort.clear();
        assert!(check(&t).is_ok());
        t[1].model = "haiku".into();
        assert_eq!(
            check(&t).unwrap_err().to_string(),
            "Unknown model for Backend: claude haiku"
        );
        let mut t = team();
        t[1].effort = "high".into();
        assert!(check(&t).is_err(), "the CLI default model takes no effort");
        let mut t = team();
        t[2].model = "gemini-3.1-pro".into();
        assert_eq!(
            check(&t).unwrap_err().to_string(),
            "Unknown model for Frontend: agy gemini-3.1-pro",
            "a CLI with no catalog allows only its default"
        );
    }

    #[test]
    fn fallback_clis_are_checked_against_their_own_catalog() {
        let mut t = team();
        t[0].fallback_clis = vec![crate::FallbackCli {
            provider: "claude".into(),
            model: "opus".into(),
            effort: "low".into(),
        }];
        assert!(check_team_with(&t, listed).is_ok());
        t[0].fallback_clis[0].model = "gpt-6.1-sol".into();
        assert_eq!(
            check_team_with(&t, listed).unwrap_err().to_string(),
            "Unknown model for Lead: claude gpt-6.1-sol"
        );
    }

    #[test]
    fn api_agents_keep_their_explicit_model_rule() {
        let mut t = team();
        t[1].connection = "api".into();
        t[1].model = "any-api-model".into();
        assert!(check_team_with(&t, listed).is_ok());
    }

    #[test]
    fn effort_is_optional_on_the_wire() {
        let agent: crate::Agent = serde_json::from_value(json!({"name":"Lead","role":"lead",
            "provider":"codex","connection":"cli","permission":"prompt"}))
        .unwrap();
        assert_eq!(agent.effort, "");
        assert!(
            serde_json::to_value(&agent)
                .unwrap()
                .get("effort")
                .is_none()
        );
        let fallback: crate::FallbackCli =
            serde_json::from_value(json!({"provider":"agy"})).unwrap();
        assert_eq!(fallback.effort, "");
        let mut bad = crate::default_team();
        bad[0].effort = "High!".into();
        assert!(crate::validate_team(&bad).is_err());
    }

    #[test]
    fn a_failed_or_empty_scan_keeps_the_last_good_catalog() {
        let good = catalog("2.1", 5, &["sonnet"]);
        let (kept, error) = merge(
            Some(good.clone()),
            Err(anyhow::anyhow!("Provider timed out")),
        );
        assert_eq!(kept.unwrap().models, good.models);
        assert_eq!(error, "timeout");
        let (kept, error) = merge(Some(good.clone()), Ok(catalog("2.2", 9, &[])));
        assert_eq!(kept.unwrap().cli_version, "2.1");
        assert_eq!(error, "empty_catalog");
        let (kept, error) = merge(Some(good), Ok(catalog("2.2", 9, &["opus"])));
        assert_eq!(kept.unwrap().models[0].id, "opus");
        assert_eq!(error, "");
        let (none, error) = merge(None, Err(anyhow::anyhow!("secret text from a CLI")));
        assert!(none.is_none());
        assert_eq!(
            error, "scan_failed",
            "an unknown error never echoes its text"
        );
    }
}
