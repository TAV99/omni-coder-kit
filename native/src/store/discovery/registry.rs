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

struct History<'team> {
    events: Vec<(String, Value, i64)>,
    installed: HashSet<&'team str>,
    now: i64,
}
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

impl History<'_> {
    fn target<'a>(&'a self, provider: &'a str, model: &'a str) -> Target<'a> {
        let installed = self.installed.contains(provider);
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
        for (kind, v, at) in &self.events {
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
            .is_some_and(|at| at > self.now)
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
    fn observations<'a>(&self, thread: i64, team: &'a [Agent]) -> Result<History<'a>> {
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
        // A single preview must not split identical profiles across a quota reset
        // or observe different installations for the same CLI.
        let mut installed: HashSet<_> = team
            .iter()
            .flat_map(|agent| {
                std::iter::once(agent.provider.as_str())
                    .chain(agent.fallback_clis.iter().map(|cli| cli.provider.as_str()))
            })
            .collect();
        installed.retain(|provider| crate::provider::installed(provider));
        Ok(History {
            events,
            installed,
            now: crate::quota::now(),
        })
    }

    pub(crate) fn provider_registry(&self, q: Query) -> Result<Value> {
        let t = self.discovery_thread(q.thread)?;
        let team = self.team(&q.preset)?;
        validate_team(&team)?;
        ensure!(
            team.iter().all(|a| a.connection == "cli"),
            "Expected CLI-only preset"
        );
        let h = self.observations(t.id, &team)?;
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
        let h = self.observations(t.id, &pool.team)?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn availability_is_scoped_to_one_read_and_keeps_unknowns() {
        let mut history = History {
            events: vec![],
            installed: HashSet::from(["codex"]),
            now: 100,
        };
        let absent = history.target("agy", "");
        assert!(!absent.installed);
        assert_eq!(absent.blocked, Some("missing_cli"));
        assert_eq!(absent.auth_evidence, "unknown");
        assert!(absent.quota.is_none());
        let default_model = history.target("codex", "");
        assert_eq!(default_model.model, "");
        assert_eq!(default_model.blocked, None);
        assert_eq!(default_model.last_at, None);

        history.events.push((
            "quota_observed".into(),
            json!({"provider":"codex","observed_at":95,"reset_at":101}),
            95,
        ));
        assert_eq!(
            history.target("codex", "").blocked,
            Some("quota_until_reset")
        );
        history.now = 101;
        let reset = history.target("codex", "");
        assert!(reset.quota.is_some());
        assert_eq!(reset.blocked, None);
        assert_eq!(reset.auth_evidence, "unknown");
    }

    #[test]
    fn m_reset_expires_the_block_without_inventing_a_provider_response() {
        let mut history = History {
            events: vec![(
                "quota_observed".into(),
                json!({"provider":"codex","observed_at":80,"reset_at":120}),
                80,
            )],
            installed: HashSet::from(["codex"]),
            now: 119,
        };
        assert_eq!(
            history.target("codex", "m").blocked,
            Some("quota_until_reset")
        );
        history.now = 120;
        let target = history.target("codex", "m");
        assert_eq!(target.blocked, None);
        assert_eq!(target.auth_evidence, "unknown");
        assert_eq!(target.responses, 0);
        assert!(target.quota.is_some());
    }

    #[test]
    fn auth_and_quota_are_provider_wide_but_model_rejections_are_local() {
        let event = |model: &str, outcome: &str, skipped: bool| {
            (
                "cli_observation".into(),
                json!({"provider":"codex","model":model,"outcome":outcome,
                "skipped":skipped,"elapsed_ms":7}),
                90,
            )
        };
        // Most recent first, as returned by the bounded journal query.
        let mut history = History {
            events: vec![
                event("other", "response", true),
                event("first", "auth_required", false),
                event("second", "model_unavailable", false),
                (
                    "quota_observed".into(),
                    json!({"provider":"codex","observed_at":80,"reset_at":120}),
                    80,
                ),
            ],
            installed: HashSet::from(["codex"]),
            now: 100,
        };
        let blocked = history.target("codex", "other");
        assert_eq!(blocked.blocked, Some("auth_required"));
        assert_eq!(blocked.responses, 0);
        assert!(blocked.quota.is_some());
        history.events.insert(0, event("other", "response", false));
        let target = history.target("codex", "other");
        assert_eq!(target.blocked, None);
        assert!(target.quota.is_none());
        assert_eq!((target.responses, target.elapsed_ms), (1, 7));
        assert_eq!(
            history.target("codex", "second").blocked,
            Some("model_unavailable")
        );
        assert_eq!(history.target("codex", "first").blocked, None);
    }
}
