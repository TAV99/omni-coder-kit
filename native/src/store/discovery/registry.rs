//! Passive CLI inventory and deterministic, review-only profile selection.
use super::*;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    thread: i64,
    preset: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Rule {
    specialty: String,
    prefer: Vec<String>,
    #[serde(default)]
    paths: Vec<String>,
}

struct History(Vec<(String, Value, i64)>);
#[derive(Serialize)]
struct Target<'a> {
    provider: &'a str,
    model: &'a str,
    installed: bool,
    auth_evidence: &'a str,
    auth_at: Option<i64>,
    quota: Option<crate::quota::Observation>,
    responses: u64,
    failures: u64,
    elapsed_ms: u64,
    last_outcome: Option<&'a str>,
    last_at: Option<i64>,
    lead_preview: bool,
    blocked: Option<&'static str>,
}

impl History {
    fn target<'a>(&'a self, provider: &'a str, model: &'a str) -> Target<'a> {
        let installed = crate::provider::installed(provider);
        let mut t = Target {
            provider,
            model,
            installed,
            auth_evidence: "unknown",
            auth_at: None,
            quota: None,
            responses: 0,
            failures: 0,
            elapsed_ms: 0,
            last_outcome: None,
            last_at: None,
            lead_preview: provider == "claude",
            blocked: None,
        };
        let mut quota_seen = false;
        for (kind, v, at) in &self.0 {
            if v["provider"] != provider || v["skipped"] == true {
                continue;
            }
            if kind == "quota_observed" {
                if !quota_seen {
                    t.quota = serde_json::from_value(v.clone()).ok();
                    quota_seen = true;
                }
                continue;
            }
            let Some(outcome) = v["outcome"].as_str() else {
                continue;
            };
            if outcome == "response" {
                quota_seen = true;
            }
            if t.auth_at.is_none() && matches!(outcome, "response" | "auth_required") {
                t.auth_at = Some(*at);
                t.auth_evidence = outcome;
            }
            if v["model"] != model {
                continue;
            }
            if t.last_at.is_none() {
                t.last_at = Some(*at);
                t.last_outcome = Some(outcome);
            }
            if outcome == "response" {
                t.responses += 1;
            } else {
                t.failures += 1;
            }
            t.elapsed_ms = t
                .elapsed_ms
                .saturating_add(v["elapsed_ms"].as_u64().unwrap_or(0));
        }
        t.blocked = if !installed {
            Some("missing_cli")
        } else if t.auth_evidence == "auth_required" {
            Some("auth_required")
        } else if t
            .quota
            .as_ref()
            .and_then(|q| q.reset_at)
            .is_some_and(|at| at > crate::quota::now())
        {
            Some("quota_until_reset")
        } else if t.last_outcome == Some("model_unavailable") {
            Some("model_unavailable")
        } else {
            None
        };
        t
    }
}

impl Store {
    fn observations(&self, thread: i64) -> Result<History> {
        let mut stmt=self.0.prepare("SELECT e.kind,e.message,e.at FROM events e JOIN thread_runs t ON t.run=e.run_id
            WHERE t.thread=?1 AND e.kind IN ('cli_observation','quota_observed') ORDER BY e.seq DESC LIMIT 512")?;
        let mut rows = stmt.query([thread])?;
        let mut events = vec![];
        while let Some(r) = rows.next()? {
            events.push((
                r.get(0)?,
                serde_json::from_str(&r.get::<_, String>(1)?)?,
                r.get(2)?,
            ));
        }
        Ok(History(events))
    }

    pub(crate) fn provider_registry(&self, q: Query) -> Result<Value> {
        let t = self.discovery_thread(q.thread)?;
        let team = self.team(&q.preset)?;
        validate_team(&team)?;
        ensure!(
            team.iter().all(|a| a.connection == "cli"),
            "Expected CLI-only preset"
        );
        let h = self.observations(t.id)?;
        let profiles=team.iter().map(|a|json!({
            "name":a.name,"role":a.role,"permission":a.permission,"scope":a.scope,
            "edit":a.edit_files,"create":a.create_files,"shared":a.shared_files,
            "primary":h.target(&a.provider,&a.model),
            "fallback_workers":a.fallback_workers,
            "fallback_clis":a.fallback_clis.iter().map(|f|h.target(&f.provider,&f.model)).collect::<Vec<_>>()
        })).collect::<Vec<_>>();
        Ok(
            json!({"thread":t.id,"preset":q.preset,"profiles":profiles,"sample_limit":512,
            "provider_tools":false,"structured_output":"core_validated","local_tools":"lead_opt_in",
            "lead_matches":team.iter().any(|a|a.role=="lead" && a.provider==t.provider && a.model==t.model)}),
        )
    }

    pub(super) fn route(&self, t: &Thread, pool: &Pool, rules: Vec<Rule>) -> Result<Choice> {
        ensure!((1..=12).contains(&rules.len()), "Expected 1–12 specialties");
        let h = self.observations(t.id)?;
        let mut workers = vec![];
        let mut reasons = vec![];
        let mut labels = HashSet::new();
        for r in rules {
            text(&r.specialty)?;
            ensure!(
                r.specialty.len() <= 80
                    && !r.specialty.chars().any(char::is_control)
                    && labels.insert(r.specialty.clone()),
                "Invalid or duplicate specialty"
            );
            ensure!(
                !r.prefer.is_empty() && r.prefer.len() <= pool.team.len() && r.paths.len() <= 12,
                "Invalid route size"
            );
            let mut selected = None;
            let mut seen = HashSet::new();
            let mut notes = vec![];
            for name in &r.prefer {
                ensure!(seen.insert(name), "Duplicate candidate");
                let a = pool
                    .team
                    .iter()
                    .find(|a| a.role == "worker" && &a.name == name)
                    .context("Unknown worker profile")?;
                if selected.is_some() {
                    continue;
                }
                let why = if !r
                    .paths
                    .iter()
                    .all(|p| a.permission == "edit" && workspace::targets(a).any(|s| s == p))
                {
                    Some("outside grant")
                } else {
                    h.target(&a.provider, &a.model).blocked
                };
                if let Some(why) = why {
                    notes.push(format!("{name} ({why})"));
                } else {
                    selected = Some(name.clone());
                }
            }
            let name = selected.context("No eligible worker for specialty")?;
            notes.push(format!("selected {name}"));
            reasons.push(format!("{} → {}", r.specialty, notes.join(", ")));
            if !workers.contains(&name) {
                workers.push(name);
            }
        }
        Ok(Choice {
            workers,
            reason: reasons.join("\n"),
        })
    }
}
