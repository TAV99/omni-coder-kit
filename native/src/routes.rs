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
    positions: Mutex<HashMap<String, usize>>,
    exhausted: Mutex<HashSet<String>>,
}

impl Routes {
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
                invoke(&routed, prompt)
            };
            active(cancel)?;
            let outcome = match &result {
                Ok(_) => "response",
                Err(e) => failure(&e.to_string()),
            };
            let event = json!({"role":a.role,"provider":provider,"model":model,"index":index,
                "outcome":outcome,"skipped":skipped,"elapsed_ms":start.elapsed().as_millis()});
            emit(phase, &a.name, "cli_observation", &event.to_string());
            active(cancel)?;
            // Publish a quota observation before any sibling can record a skip.
            if outcome == "quota" {
                self.exhausted.lock().unwrap().insert(provider.into());
            }
            if !retryable(outcome) || index >= a.fallback_clis.len() || a.role == "worker" {
                return result;
            }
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
    positions: HashMap<String, usize>,
    last: HashMap<String, String>,
    exhausted: HashSet<String>,
    providers: HashMap<String, ProviderActivity>,
}

impl RouteReplay {
    pub fn record(&mut self, team: &[Agent], agent: &str, kind: &str, message: &str) -> Result<()> {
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
            out[&a.role] = json!({"name":a.name,"provider":provider,"model":model,"connection":a.connection,
                "switches":i,"remaining":a.fallback_clis.len()-i,"last_outcome":self.last.get(&a.name)});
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
                },
                FallbackCli {
                    provider: "claude".into(),
                    model: "last".into(),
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
