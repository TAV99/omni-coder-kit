//! Run-local opt-in waits. A typed provider error supplies the deadline.
use crate::engine::{Emit, active};
use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    sync::{Condvar, Mutex, atomic::AtomicBool},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
pub(crate) fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
        .min(i64::MAX as u64) as i64
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Observation {
    pub provider: String,
    pub observed_at: i64,
    pub reset_at: Option<i64>,
}
impl std::fmt::Display for Observation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "CLI usage limit reached")
    }
}
impl std::error::Error for Observation {}
pub(crate) fn classify(provider: &str, text: &str, at: i64) -> Option<Observation> {
    for line in text.lines() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let error = match provider {
            "codex" if v["type"] == "turn.failed" || v["type"] == "error" => &v["error"],
            // A rejected sign-in cannot be repaired by waiting for a quota reset.
            "claude"
                if v["type"] == "result"
                    && v["is_error"] == true
                    && !crate::provider::sign_in_rejected(&v) =>
            {
                &v["error"]
            }
            "agy" if v["event"] == "result" && v["result"]["status"] == "FAILED" => {
                &v["result"]["error"]
            }
            _ => continue,
        };
        let code = error["type"].as_str().or(error["code"].as_str());
        let expected = match provider {
            "codex" => "usage_limit_reached",
            "claude" => "rate_limit_error",
            _ => "RESOURCE_EXHAUSTED",
        };
        if code != Some(expected) {
            continue;
        }
        let reset = error["resets_at"].as_i64().or_else(|| {
            error["retry_after_seconds"]
                .as_i64()
                .filter(|d| *d > 0)
                .and_then(|d| at.checked_add(d))
        });
        return Some(Observation {
            provider: provider.into(),
            observed_at: at,
            reset_at: reset.filter(|t| *t > at && t.checked_sub(at).is_some_and(|d| d <= 86400)),
        });
    }
    None
}
#[derive(Debug, PartialEq)]
enum Check {
    Wait,
    Claim,
    Abort,
}
struct Window {
    reset: i64,
    minimum_delay: Duration,
    max_seconds: u64,
}
impl Window {
    fn check(&self, wall: i64, elapsed: Duration, paused: bool, policy: u64) -> Check {
        if policy == 0 || elapsed > Duration::from_secs(self.max_seconds.min(policy)) {
            Check::Abort
        } else if !paused && wall >= self.reset && elapsed >= self.minimum_delay {
            Check::Claim
        } else {
            Check::Wait
        }
    }
}
#[derive(Default)]
struct State {
    pub limit: u64,
    paused: bool,
    observations: BTreeMap<String, Observation>,
    used: HashSet<String>,
    inflight: HashSet<String>,
    counter: u64,
}
#[derive(Default)]
pub(crate) struct Quota {
    state: Mutex<State>,
    wake: Condvar,
}
pub(crate) struct Ticket {
    pub id: String,
    pub provider: String,
}
impl Quota {
    pub fn waiting(&self) -> bool {
        !self.state.lock().unwrap().inflight.is_empty()
    }
    pub fn policy(&self, limit: u64) {
        self.state.lock().unwrap().limit = limit;
        self.wake.notify_all();
    }
    pub fn pause(&self, paused: bool) {
        self.state.lock().unwrap().paused = paused;
        self.wake.notify_all();
    }
    pub fn observe(&self, observation: Observation) {
        self.state
            .lock()
            .unwrap()
            .observations
            .insert(observation.provider.clone(), observation);
    }
    pub fn claim(
        &self,
        provider: &str,
        target: (&str, Option<&str>),
        phase: &str,
        emit: &Emit<'_>,
        cancel: &AtomicBool,
        budget: &crate::run_budget::Budget,
    ) -> Result<Option<Ticket>> {
        let (role, task) = target;
        let (observation, limit, ticket) = {
            let mut s = self.state.lock().unwrap();
            let Some(obs) = s.observations.get(provider).cloned() else {
                return Ok(None);
            };
            let Some(reset) = obs.reset_at else {
                return Ok(None);
            };
            if s.limit == 0
                || reset <= now()
                || reset.saturating_sub(now()) as u64 > s.limit
                || s.used.contains(provider)
                || s.inflight.contains(provider)
            {
                return Ok(None);
            }
            s.counter += 1;
            let ticket = Ticket {
                id: format!("w{}", s.counter),
                provider: provider.into(),
            };
            s.inflight.insert(provider.into());
            (obs, s.limit, ticket)
        };
        // A wait is an automatic recovery decision. Reserve before publishing it,
        // outside the quota lock. A later cancellation never refunds the decision.
        if let Err(error) = budget.retry(1, "quota_retry", phase, emit) {
            self.state.lock().unwrap().inflight.remove(provider);
            return Err(error);
        }
        let reset = observation.reset_at.unwrap();
        let event = json!({"wait_id":ticket.id,"task_id":task,"role":role,"provider":provider,"observed_at":observation.observed_at,"reset_at":reset,"remaining_retries":1});
        let minimum_delay = Duration::from_secs(reset.saturating_sub(now()).max(0) as u64);
        let start = Instant::now();
        emit(phase, "Core", "quota_wait_started", &event.to_string());
        active(cancel)?;
        let window = Window {
            reset,
            minimum_delay,
            max_seconds: limit,
        };
        loop {
            if let Err(e) = active(cancel) {
                self.state.lock().unwrap().inflight.remove(provider);
                return Err(e);
            }
            let mut s = self.state.lock().unwrap();
            match window.check(now(), start.elapsed(), s.paused, s.limit) {
                Check::Abort => {
                    s.inflight.remove(provider);
                    drop(s);
                    let mut v = event.clone();
                    v["state"] = json!("aborted");
                    emit(phase, "Core", "quota_wait_ended", &v.to_string());
                    return Ok(None);
                }
                Check::Claim => {
                    s.used.insert(provider.into());
                    drop(s);
                    emit(phase, "Core", "quota_retry_claimed", &event.to_string());
                    active(cancel)?;
                    // A disabled policy or pause racing with persistence cannot start a call.
                    let mut s = self.state.lock().unwrap();
                    while s.paused && s.limit > 0 && start.elapsed() <= Duration::from_secs(limit) {
                        active(cancel)?;
                        s = self
                            .wake
                            .wait_timeout(s, Duration::from_millis(100))
                            .unwrap()
                            .0;
                    }
                    if s.limit == 0 || start.elapsed() > Duration::from_secs(limit.min(s.limit)) {
                        s.inflight.remove(provider);
                        drop(s);
                        let mut v = event.clone();
                        v["state"] = json!("aborted");
                        emit(phase, "Core", "quota_wait_ended", &v.to_string());
                        return Ok(None);
                    }
                    return Ok(Some(ticket));
                }
                Check::Wait => {
                    drop(
                        self.wake
                            .wait_timeout(s, Duration::from_millis(100))
                            .unwrap(),
                    );
                }
            }
        }
    }
    pub fn finish(&self, ticket: Ticket, success: bool, phase: &str, emit: &Emit<'_>) {
        self.state.lock().unwrap().inflight.remove(&ticket.provider);
        emit(phase,"Core","quota_wait_ended",&json!({"wait_id":ticket.id,"provider":ticket.provider,"state":if success{"resumed"}else{"failed"},"remaining_retries":0}).to_string());
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn p11_quota_classification() {
        let now = 1000;
        let overflow = json!({"type":"result","is_error":true,"error":{"type":"rate_limit_error","retry_after_seconds":i64::MAX}});
        assert_eq!(
            classify("claude", &overflow.to_string(), now)
                .unwrap()
                .reset_at,
            None
        );
        let past =
            json!({"type":"turn.failed","error":{"type":"usage_limit_reached","resets_at":999}});
        assert_eq!(
            classify("codex", &past.to_string(), now).unwrap().reset_at,
            None
        );
        let success = json!({"type":"item.completed","item":{"type":"agent_message","text":"quota exceeded; resets_at=1010"}});
        assert!(classify("codex", &success.to_string(), now).is_none());
        let v =
            json!({"type":"turn.failed","error":{"type":"usage_limit_reached","resets_at":1010}});
        assert_eq!(
            classify("codex", &v.to_string(), now).unwrap().reset_at,
            Some(1010)
        );
        let v = json!({"type":"result","is_error":true,"error":{"type":"rate_limit_error","retry_after_seconds":10}});
        assert_eq!(
            classify("claude", &v.to_string(), now).unwrap().reset_at,
            Some(1010)
        );
        assert!(
            classify(
                "claude",
                &json!({"is_error":false,"result":"usage limit reached in 5 hours"}).to_string(),
                now
            )
            .is_none()
        );
        assert!(
            classify(
                "codex",
                &json!({"type":"turn.failed","error":{"type":"auth_error","resets_at":1010}})
                    .to_string(),
                now
            )
            .is_none()
        );
        assert_eq!(classify("codex",&json!({"type":"turn.failed","error":{"type":"usage_limit_reached","resets_at":"tomorrow"}}).to_string(),now).unwrap().reset_at,None);
    }
    #[test]
    fn p11_quota_excludes_chat_and_claims_once() {
        use std::sync::Mutex;
        let routes = crate::routes::Routes::default();
        routes.quota.policy(5);
        let lead = crate::default_team().remove(0);
        let reset = now() + 2;
        let events = Mutex::new(Vec::<String>::new());
        let calls = Mutex::new(Vec::<i64>::new());
        let emit = |_: &str, _: &str, kind: &str, _: &str| events.lock().unwrap().push(kind.into());
        let invoke = |_: &crate::Agent, _: &str| -> anyhow::Result<String> {
            calls.lock().unwrap().push(now());
            Err(Observation {
                provider: "codex".into(),
                observed_at: now(),
                reset_at: Some(reset),
            }
            .into())
        };
        let cancel = AtomicBool::new(false);
        assert!(
            routes
                .invoke(&lead, "chat", "plan", &emit, &cancel, &invoke)
                .is_err()
        );
        assert!(
            !events
                .lock()
                .unwrap()
                .iter()
                .any(|s| s == "quota_wait_started")
        );
        // The required turn is skipped against the exhausted route, then
        // makes exactly one real probe at or after the verified reset.
        assert!(
            routes
                .invoke_required(&lead, "plan", "plan", &emit, &cancel, &invoke)
                .is_err()
        );
        assert!(
            routes
                .invoke_required(&lead, "plan", "plan", &emit, &cancel, &invoke)
                .is_err()
        );
        let calls = calls.into_inner().unwrap();
        assert_eq!(calls.len(), 2);
        assert!(calls[0] < reset && calls[1] >= reset);
        assert_eq!(
            events
                .into_inner()
                .unwrap()
                .iter()
                .filter(|s| s.as_str() == "quota_retry_claimed")
                .count(),
            1
        );
    }
    #[test]
    fn p11_quota_coalesces_concurrent_waiters() {
        let q = Quota::default();
        q.policy(5);
        q.observe(Observation {
            provider: "codex".into(),
            observed_at: now(),
            reset_at: Some(now() + 2),
        });
        let cancel = AtomicBool::new(false);
        let claims = std::sync::atomic::AtomicUsize::new(0);
        let emit = |_: &str, _: &str, kind: &str, _: &str| {
            if kind == "quota_retry_claimed" {
                claims.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            }
        };
        let outcomes = std::thread::scope(|scope| {
            let a = scope.spawn(|| {
                q.claim(
                    "codex",
                    ("lead", None),
                    "plan",
                    &emit,
                    &cancel,
                    &Default::default(),
                )
                .unwrap()
                .is_some()
            });
            let b = scope.spawn(|| {
                q.claim(
                    "codex",
                    ("reviewer", None),
                    "check",
                    &emit,
                    &cancel,
                    &Default::default(),
                )
                .unwrap()
                .is_some()
            });
            [a.join().unwrap(), b.join().unwrap()]
        });
        assert_eq!(outcomes.iter().filter(|v| **v).count(), 1);
        assert_eq!(claims.load(std::sync::atomic::Ordering::SeqCst), 1);
    }
    #[test]
    fn p11_quota_clock() {
        let w = Window {
            reset: 1010,
            minimum_delay: Duration::from_secs(10),
            max_seconds: 20,
        };
        assert_eq!(
            w.check(1009, Duration::from_secs(9), false, 20),
            Check::Wait
        );
        assert_eq!(
            w.check(1010, Duration::from_secs(10), true, 20),
            Check::Wait
        );
        assert_eq!(
            w.check(1010, Duration::from_secs(10), false, 20),
            Check::Claim
        );
        assert_eq!(
            w.check(1010, Duration::from_secs(21), true, 20),
            Check::Abort
        );
        assert_eq!(
            w.check(1010, Duration::from_secs(10), false, 0),
            Check::Abort
        );
    }
}
