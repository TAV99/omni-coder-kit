//! Run-local CLI routing. Only the provider and model can change. A model
//! verdict or a failed policy check is never a reason to ask another reviewer.
use crate::{
    Agent,
    engine::{Emit, Invoke, active},
};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    sync::{Mutex, atomic::AtomicBool},
    time::Instant,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FallbackCli {
    pub provider: String,
    #[serde(default)]
    pub model: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub effort: String,
}

fn target(a: &Agent, index: usize) -> Result<(&str, &str)> {
    if index == 0 {
        return Ok((&a.provider, &a.model));
    }
    let cli = a
        .fallback_clis
        .get(index - 1)
        .context("Unapproved CLI route")?;
    Ok((&cli.provider, &cli.model))
}

pub(crate) fn failure(error: &str) -> &'static str {
    if crate::provider::quota_error(error) {
        return "quota";
    }
    if error.ends_with("CLI not found") {
        return "missing_cli";
    }
    if error.starts_with("Provider exited with ") || error.ends_with("failed the turn") {
        return "provider_error";
    }
    match error {
        "Provider timed out" => "timeout",
        "Check CLI sign-in" => "auth_required",
        "CLI rejected the request. Check model availability" => "model_unavailable",
        "Incomplete CLI response" | "Missing CLI response" | "Missing provider response text" => {
            "incomplete"
        }
        _ => "refused",
    }
}

/// Attach redacted process facts to a failed observation. Provider text is never copied.
fn exit_evidence<T>(event: &mut Value, result: &Result<T>) {
    if let Some(exit) = result
        .as_ref()
        .err()
        .and_then(|e| e.downcast_ref::<crate::provider::CliExit>())
    {
        event["exit"] = exit.evidence();
    }
}

fn retryable(outcome: &str) -> bool {
    matches!(
        outcome,
        "quota"
            | "timeout"
            | "auth_required"
            | "missing_cli"
            | "model_unavailable"
            | "provider_error"
            | "incomplete"
    )
}

#[derive(Default)]
pub(crate) struct Routes {
    pub budget: crate::run_budget::Budget,
    pub quota: std::sync::Arc<crate::quota::Quota>,
    positions: Mutex<HashMap<String, usize>>,
    exhausted: Mutex<HashSet<String>>,
}

impl Routes {
    pub fn clear_exhausted(&self, p: &str) {
        self.exhausted.lock().unwrap().remove(p);
    }
    pub fn mark_exhausted(&self, p: &str) {
        self.exhausted.lock().unwrap().insert(p.into());
    }
    pub fn exhausted(&self) -> HashSet<String> {
        self.exhausted.lock().unwrap().clone()
    }

    pub fn invoke(
        &self,
        a: &Agent,
        prompt: &str,
        phase: &str,
        emit: &Emit<'_>,
        cancel: &AtomicBool,
        invoke: &Invoke<'_>,
    ) -> Result<String> {
        self.invoke_mode(a, prompt, (phase, false), emit, cancel, invoke)
    }
    pub fn invoke_required(
        &self,
        a: &Agent,
        prompt: &str,
        phase: &str,
        emit: &Emit<'_>,
        cancel: &AtomicBool,
        invoke: &Invoke<'_>,
    ) -> Result<String> {
        self.invoke_mode(a, prompt, (phase, true), emit, cancel, invoke)
    }
    fn invoke_mode(
        &self,
        a: &Agent,
        prompt: &str,
        mode: (&str, bool),
        emit: &Emit<'_>,
        cancel: &AtomicBool,
        invoke: &Invoke<'_>,
    ) -> Result<String> {
        let (phase, required) = mode;
        if a.connection != "cli" {
            return invoke(a, prompt);
        }
        let mut index = *self.positions.lock().unwrap().get(&a.name).unwrap_or(&0);
        loop {
            active(cancel)?;
            let (provider, model) = target(a, index)?;
            let skipped = self.exhausted.lock().unwrap().contains(provider);
            let start = Instant::now();
            let result = if skipped {
                Err(anyhow::anyhow!(
                    "CLI usage limit reached earlier in this run"
                ))
            } else if index == 0 {
                invoke(a, prompt)
            } else {
                let mut routed = a.clone();
                routed.provider = provider.into();
                routed.model = model.into();
                routed.effort = a.fallback_clis[index - 1].effort.clone();
                invoke(&routed, prompt)
            };
            active(cancel)?;
            if result
                .as_ref()
                .is_err_and(|e| crate::run_budget::code(&e.to_string()).is_some())
            {
                return result;
            }
            let outcome = match &result {
                Ok(_) => "response",
                Err(e) => failure(&e.to_string()),
            };
            let mut event = json!({"role":a.role,"provider":provider,"model":model,"index":index,
                "outcome":outcome,"skipped":skipped,"elapsed_ms":start.elapsed().as_millis()});
            exit_evidence(&mut event, &result);
            emit(phase, &a.name, "cli_observation", &event.to_string());
            active(cancel)?;
            // Publish a quota observation before any sibling can record a skip.
            if outcome == "quota" && !skipped {
                let obs = result
                    .as_ref()
                    .err()
                    .and_then(|e| e.downcast_ref::<crate::quota::Observation>())
                    .cloned()
                    .unwrap_or(crate::quota::Observation {
                        provider: provider.into(),
                        observed_at: crate::quota::now(),
                        reset_at: None,
                    });
                if obs.provider == provider {
                    emit(phase,"Core","quota_observed",&json!({"provider":provider,"role":a.role,"task_id":null,"observed_at":obs.observed_at,"reset_at":obs.reset_at}).to_string());
                    self.quota.observe(obs);
                }
            }
            if outcome == "quota" {
                self.exhausted.lock().unwrap().insert(provider.into());
            }
            if !retryable(outcome) || index >= a.fallback_clis.len() || a.role == "worker" {
                if required
                    && a.role != "worker"
                    && outcome == "quota"
                    && let Some(ticket) = self.quota.claim(
                        provider,
                        (&a.role, None),
                        phase,
                        emit,
                        cancel,
                        &self.budget,
                    )?
                {
                    self.exhausted.lock().unwrap().remove(provider);
                    let mut routed = a.clone();
                    routed.provider = provider.into();
                    routed.model = model.into();
                    let start = Instant::now();
                    let retry = invoke(&routed, prompt);
                    active(cancel)?;
                    let success = retry.is_ok();
                    let retry_outcome = retry
                        .as_ref()
                        .err()
                        .map_or("response", |e| failure(&e.to_string()));
                    let mut event = json!({"role":a.role,"provider":provider,"model":model,"index":index,"outcome":retry_outcome,"skipped":false,"elapsed_ms":start.elapsed().as_millis()});
                    exit_evidence(&mut event, &retry);
                    emit(phase, &a.name, "cli_observation", &event.to_string());
                    if !success {
                        self.exhausted.lock().unwrap().insert(provider.into());
                    }
                    self.quota.finish(ticket, success, phase, emit);
                    return retry;
                }
                return result;
            }
            self.budget.retry(1, "role_fallback", phase, emit)?;
            index += 1;
            let (next, next_model) = target(a, index)?;
            let change = json!({"role":a.role,"from_provider":provider,"provider":next,"model":next_model,
                "index":index,"reason":outcome,"remaining":a.fallback_clis.len()-index});
            emit(phase, &a.name, "role_switched", &change.to_string());
            active(cancel)?;
            self.positions.lock().unwrap().insert(a.name.clone(), index);
        }
    }
}

#[derive(Default)]
struct ProviderActivity {
    observations: u64,
    auth: Option<&'static str>,
    last_outcome: Option<String>,
    last_model: Option<String>,
    requested_models: BTreeSet<String>,
}

// Validate recorded route transitions against the submitted team. Never use a
// replacement preset to reconstruct an old job or an integration decision.
#[derive(Default)]
pub(crate) struct RouteReplay {
    quota_limit: u64,
    quota_waits: HashMap<String, Value>,
    seen_waits: HashSet<String>,
    quota_claimed: HashSet<String>,
    positions: HashMap<String, usize>,
    last: HashMap<String, String>,
    exhausted: HashSet<String>,
    providers: HashMap<String, ProviderActivity>,
}

impl RouteReplay {
    pub fn record(&mut self, team: &[Agent], agent: &str, kind: &str, message: &str) -> Result<()> {
        if matches!(
            kind,
            "quota_policy_changed"
                | "quota_observed"
                | "quota_wait_started"
                | "quota_retry_claimed"
                | "quota_wait_ended"
        ) {
            let v: Value = serde_json::from_str(message)?;
            if kind == "quota_policy_changed" {
                ensure!(agent == "Human", "Invalid quota policy author");
                self.quota_limit = v["max_wait_seconds"]
                    .as_u64()
                    .filter(|s| *s <= 86400)
                    .context("Invalid quota policy")?;
                return Ok(());
            }
            ensure!(agent == "Core", "Invalid quota event author");
            let p = v["provider"].as_str().context("Missing provider")?;
            ensure!(
                team.iter()
                    .any(|a| a.provider == p || a.fallback_clis.iter().any(|r| r.provider == p)),
                "Unknown quota provider"
            );
            match kind {
                "quota_wait_started" => {
                    ensure!(
                        self.quota_limit > 0 && v["reset_at"].as_i64().is_some(),
                        "Unapproved quota wait"
                    );
                    let id = v["wait_id"].as_str().context("Missing wait")?;
                    ensure!(
                        self.exhausted.contains(p)
                            && !self.quota_claimed.contains(p)
                            && !self.quota_waits.values().any(|wait| wait["provider"] == p)
                            && !id.is_empty()
                            && self.seen_waits.insert(id.into()),
                        "Invalid or duplicate quota wait"
                    );
                    self.quota_waits.insert(id.into(), v);
                }
                "quota_retry_claimed" => {
                    let id = v["wait_id"].as_str().context("Missing wait")?;
                    // The live quota manager allows one retry per provider across all roles.
                    ensure!(
                        self.quota_waits.get(id) == Some(&v)
                            && self.exhausted.contains(p)
                            && self.quota_claimed.insert(p.into()),
                        "Invalid quota retry claim"
                    );
                    self.exhausted.remove(p);
                }
                "quota_wait_ended" => {
                    let id = v["wait_id"].as_str().context("Missing wait")?;
                    ensure!(
                        self.quota_waits
                            .get(id)
                            .is_some_and(|wait| wait["provider"] == p)
                            && match v["state"].as_str() {
                                // A pause or policy change may abort before or after the claim.
                                Some("aborted") => true,
                                Some("resumed" | "failed") => self.quota_claimed.contains(p),
                                _ => false,
                            },
                        "Invalid quota wait completion"
                    );
                    self.quota_waits.remove(id);
                    if matches!(v["state"].as_str(), Some("failed" | "aborted")) {
                        self.exhausted.insert(p.into());
                    }
                }
                _ => {}
            }
            return Ok(());
        }
        if !matches!(kind, "cli_observation" | "role_switched") {
            return Ok(());
        }
        let a = team
            .iter()
            .find(|a| a.name == agent && a.connection == "cli")
            .context("Unknown CLI actor")?;
        let v: Value = serde_json::from_str(message)?;
        ensure!(v["role"] == a.role, "CLI role changed");
        let index = *self.positions.get(agent).unwrap_or(&0);
        let (provider, model) = target(a, index)?;
        if kind == "role_switched" {
            let (next, next_model) = target(a, index + 1)?;
            let reason = self
                .last
                .remove(agent)
                .context("Missing failed CLI attempt")?;
            ensure!(
                a.role != "worker"
                    && retryable(&reason)
                    && v["reason"] == reason
                    && v["index"] == index + 1
                    && v["from_provider"] == provider
                    && v["provider"] == next
                    && v["model"] == next_model
                    && v["remaining"] == a.fallback_clis.len() - index - 1,
                "Invalid role switch"
            );
            self.positions.insert(agent.into(), index + 1);
            return Ok(());
        }
        let outcome = v["outcome"].as_str().context("Missing CLI outcome")?;
        let skipped = v["skipped"]
            .as_bool()
            .context("Missing CLI dispatch state")?;
        ensure!(
            v["provider"] == provider
                && v["model"] == model
                && v["index"] == index
                && (retryable(outcome) || matches!(outcome, "refused" | "response"))
                && (!skipped || (outcome == "quota" && self.exhausted.contains(provider))),
            "Invalid CLI observation"
        );
        self.last.insert(agent.into(), outcome.into());
        if skipped {
            return Ok(());
        }
        let info = self.providers.entry(provider.into()).or_default();
        info.observations += 1;
        info.last_outcome = Some(outcome.into());
        info.last_model = Some(model.into());
        if !model.is_empty() {
            info.requested_models.insert(model.into());
        }
        match outcome {
            "quota" => {
                self.exhausted.insert(provider.into());
            }
            "auth_required" => info.auth = Some("sign_in_required"),
            "response" => info.auth = Some("response_observed"),
            _ => {}
        }
        Ok(())
    }

    pub fn roles(&self, team: &[Agent]) -> Result<Value> {
        let mut out = json!({});
        for a in team.iter().filter(|a| a.role != "worker") {
            let i = *self.positions.get(&a.name).unwrap_or(&0);
            let (provider, model) = target(a, i)?;
            let effort = if i == 0 {
                &a.effort
            } else {
                &a.fallback_clis[i - 1].effort
            };
            out[&a.role] = json!({"name":a.name,"provider":provider,"model":model,"connection":a.connection,
                "switches":i,"remaining":a.fallback_clis.len()-i,"last_outcome":self.last.get(&a.name)});
            out[&a.role] = crate::with_effort(out[&a.role].take(), effort);
        }
        Ok(out)
    }

    pub fn provider(&self, name: &str) -> Value {
        let empty = ProviderActivity::default();
        let info = self.providers.get(name).unwrap_or(&empty);
        json!({
            "observations":info.observations,"auth":info.auth.unwrap_or("unknown"),
            "quota":if self.exhausted.contains(name){"exhausted"}else{"unknown"},
            "last_outcome":info.last_outcome,"last_model":info.last_model,
            "requested_models":info.requested_models
        })
    }

    pub fn verify_review(&mut self, team: &[Agent]) -> Result<()> {
        let reviewer = team
            .iter()
            .find(|a| a.role == "reviewer")
            .context("Missing reviewer")?;
        if !reviewer.fallback_clis.is_empty()
            && self.last.remove(&reviewer.name).as_deref() != Some("response")
        {
            bail!("Missing successful reviewer CLI response")
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;
    type Log = Mutex<Vec<(String, String, String)>>;
    fn team() -> Vec<Agent> {
        let mut t = crate::default_team();
        for i in [0, 3] {
            t[i].fallback_clis = vec![
                FallbackCli {
                    provider: "agy".into(),
                    model: "backup".into(),
                    effort: String::new(),
                },
                FallbackCli {
                    provider: "claude".into(),
                    model: "last".into(),
                    effort: String::new(),
                },
            ];
        }
        t
    }

    #[test]
    fn failover_is_ordered_sticky_and_preserves_role_and_input() {
        let team = team();
        let lead = &team[0];
        let calls = Mutex::new(vec![]);
        let events = Log::default();
        let routes = Routes::default();
        let invoke = |a: &Agent, p: &str| {
            let mut expected = lead.clone();
            expected.provider = a.provider.clone();
            expected.model = a.model.clone();
            assert_eq!(a, &expected);
            assert_eq!(p, "same prompt");
            calls
                .lock()
                .unwrap()
                .push((a.provider.clone(), a.model.clone()));
            match a.provider.as_str() {
                "codex" => bail!("Check CLI sign-in"),
                "agy" => bail!("Provider timed out"),
                _ => Ok("result".into()),
            }
        };
        for phase in ["plan", "fix"] {
            routes
                .invoke(
                    lead,
                    "same prompt",
                    phase,
                    &|_, a, k, m| events.lock().unwrap().push((a.into(), k.into(), m.into())),
                    &AtomicBool::new(false),
                    &invoke,
                )
                .unwrap();
        }
        assert_eq!(
            json!(calls.into_inner().unwrap()),
            json!([
                ["codex", ""],
                ["agy", "backup"],
                ["claude", "last"],
                ["claude", "last"]
            ])
        );
        let mut replay = RouteReplay::default();
        for (a, k, m) in events.into_inner().unwrap() {
            replay.record(&team, &a, &k, &m).unwrap();
        }
        let state = replay.roles(&team).unwrap();
        assert_eq!(state["lead"]["provider"], "claude");
        assert_eq!(state["reviewer"]["provider"], "codex");
        assert_eq!(replay.provider("codex")["auth"], "sign_in_required");
        assert!(replay.verify_review(&team).is_err());
    }

    #[test]
    fn cancellation_policy_failures_and_a_negative_verdict_never_shop_for_a_reviewer() {
        let team = team();
        let reviewer = &team[3];
        for scenario in ["cancel", "refused", "reject", "exhaust"] {
            let calls = Mutex::new(0);
            let cancel = AtomicBool::new(false);
            let result = Routes::default().invoke(
                reviewer,
                "review",
                "check",
                &|_, _, _, _| {},
                &cancel,
                &|_, _| {
                    *calls.lock().unwrap() += 1;
                    match scenario {
                        "cancel" => {
                            cancel.store(true, Ordering::SeqCst);
                            bail!("Provider timed out")
                        }
                        "refused" => bail!("Codex emitted an unexpected tool or item"),
                        "reject" => Ok(r#"{"verdict":"REJECT","notes":"failed"}"#.into()),
                        _ => bail!("CLI usage limit reached"),
                    }
                },
            );
            assert_eq!(result.is_ok(), scenario == "reject");
            assert_eq!(
                calls.into_inner().unwrap(),
                if scenario == "exhaust" { 3 } else { 1 }
            );
        }
    }

    #[test]
    fn m_exhausted_routes_stop_across_roles_without_repeating_calls() -> Result<()> {
        let team = team();
        let routes = Routes::default();
        let calls = Mutex::new(vec![]);
        let events = Log::default();
        for agent in [&team[0], &team[3], &team[0]] {
            let result = routes.invoke_required(
                agent,
                "input",
                "plan",
                &|_, a, k, m| events.lock().unwrap().push((a.into(), k.into(), m.into())),
                &AtomicBool::new(false),
                &|a, _| {
                    calls.lock().unwrap().push(a.provider.clone());
                    bail!("CLI usage limit reached")
                },
            );
            assert_eq!(failure(&result.unwrap_err().to_string()), "quota");
        }
        assert_eq!(calls.into_inner().unwrap(), ["codex", "agy", "claude"]);
        let mut replay = RouteReplay::default();
        for (a, k, m) in events.into_inner().unwrap() {
            replay.record(&team, &a, &k, &m)?;
        }
        for provider in ["codex", "agy", "claude"] {
            let activity = replay.provider(provider);
            assert_eq!(activity["quota"], "exhausted");
            assert_eq!(activity["observations"], 1);
        }
        for role in ["lead", "reviewer"] {
            assert_eq!(replay.roles(&team)?[role]["remaining"], 0);
        }
        assert!(replay.verify_review(&team).is_err());
        Ok(())
    }

    #[test]
    fn m_replay_binds_quota_waits_to_the_exhausted_provider_and_one_retry() -> Result<()> {
        let team = team();
        let mut replay = RouteReplay::default();
        replay.record(
            &team,
            "Human",
            "quota_policy_changed",
            r#"{"max_wait_seconds":30}"#,
        )?;
        for agent in [&team[0], &team[2]] {
            let obs = json!({"role":agent.role,"provider":agent.provider,"model":agent.model,
                "index":0,"skipped":false,"outcome":"quota"});
            replay.record(&team, &agent.name, "cli_observation", &obs.to_string())?;
        }
        let mut record =
            |kind: &str, event: &Value| replay.record(&team, "Core", kind, &event.to_string());
        let lead = json!({"wait_id":"w1","provider":"codex","role":"lead","task_id":null,
            "observed_at":100,"reset_at":120,"remaining_retries":1});
        let end =
            |id, p, state| json!({"wait_id":id,"provider":p,"state":state,"remaining_retries":0});
        record("quota_wait_started", &lead)?;
        for (key, value) in [
            ("provider", json!("agy")),
            ("role", json!("reviewer")),
            ("task_id", json!("b")),
            ("reset_at", json!(110)),
        ] {
            let mut forged = lead.clone();
            forged[key] = value;
            assert!(record("quota_retry_claimed", &forged).is_err(), "{key}");
        }
        assert!(record("quota_wait_ended", &end("w1", "agy", "failed")).is_err());
        assert!(record("quota_wait_ended", &end("w1", "codex", "resumed")).is_err());
        record("quota_retry_claimed", &lead)?;
        record("quota_wait_ended", &end("w1", "codex", "failed"))?;
        let mut second = lead.clone();
        second["wait_id"] = json!("w2");
        assert!(record("quota_wait_started", &second).is_err());
        let mut worker = json!({"wait_id":"w1","provider":"agy","role":"worker","task_id":"b",
            "observed_at":100,"reset_at":120,"remaining_retries":1});
        assert!(record("quota_wait_started", &worker).is_err());
        worker["wait_id"] = json!("w2");
        record("quota_wait_started", &worker)?;
        record("quota_wait_ended", &end("w2", "agy", "aborted"))?;
        worker["wait_id"] = json!("w3");
        record("quota_wait_started", &worker)?;
        record("quota_retry_claimed", &worker)?;
        record("quota_wait_ended", &end("w3", "agy", "resumed"))?;
        assert_eq!(replay.provider("codex")["quota"], "exhausted");
        assert_eq!(replay.provider("agy")["quota"], "unknown");
        Ok(())
    }

    #[test]
    fn replay_rejects_an_unapproved_or_unearned_switch() {
        let team = team();
        let mut replay = RouteReplay::default();
        let mut swap = json!({"role":"reviewer","from_provider":"codex","provider":"agy","model":"backup","index":1,"reason":"quota","remaining":1});
        assert!(
            replay
                .record(&team, "Review", "role_switched", &swap.to_string())
                .is_err()
        );
        let observation = json!({"role":"reviewer","provider":"codex","model":"","index":0,"skipped":false,"outcome":"quota"});
        replay
            .record(&team, "Review", "cli_observation", &observation.to_string())
            .unwrap();
        swap["model"] = json!("forged");
        assert!(
            replay
                .record(&team, "Review", "role_switched", &swap.to_string())
                .is_err()
        );
    }
}
