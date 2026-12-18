//! One reviewed allowance shared by all dispatches in a run.
use crate::engine::Emit;
use anyhow::{Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::Mutex;

const MAX: u32 = 1024;
const CALL_LIMIT: &str = "Run model call budget exhausted";
const RETRY_LIMIT: &str = "Automatic retry budget exhausted";
pub(crate) const FAILURES: [(&str, &str); 2] = [
    ("run_call_limit", CALL_LIMIT),
    ("auto_retry_limit", RETRY_LIMIT),
];

pub(crate) fn code(message: &str) -> Option<&'static str> {
    FAILURES
        .iter()
        .find(|(_, msg)| *msg == message)
        .map(|(code, _)| *code)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Limits {
    max_calls: u32,
    max_auto_retries: u32,
}

impl Limits {
    pub fn capabilities() -> Value {
        json!({"version":1,"min_calls":1,"max_calls":MAX,"min_auto_retries":0,"max_auto_retries":MAX})
    }

    pub fn validate(self) -> Result<()> {
        ensure!(
            (1..=MAX).contains(&self.max_calls) && self.max_auto_retries <= MAX,
            "Expected 1–{MAX} model calls and 0–{MAX} automatic retries"
        );
        Ok(())
    }

    // An omitted policy is the legacy path. An explicit null must fail closed.
    pub fn present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<Self>, D::Error> {
        Self::deserialize(d).map(Some)
    }
}

#[derive(Default, Clone, Copy, Deserialize)]
pub(crate) struct Usage {
    calls_reserved: u32,
    auto_retries_reserved: u32,
}

impl Usage {
    // Threads publish outside the lock, so journal order can differ from reservation order.
    pub fn observe(&mut self, sample: Self) {
        self.calls_reserved = self.calls_reserved.max(sample.calls_reserved);
        self.auto_retries_reserved = self.auto_retries_reserved.max(sample.auto_retries_reserved);
    }

    pub fn report(self, limits: Limits) -> Result<Value> {
        ensure!(
            self.calls_reserved <= limits.max_calls
                && self.auto_retries_reserved <= limits.max_auto_retries,
            "Invalid run budget counters"
        );
        Ok(json!({
            "calls_reserved":self.calls_reserved, "auto_retries_reserved":self.auto_retries_reserved,
            "remaining_calls":limits.max_calls-self.calls_reserved,
            "remaining_auto_retries":limits.max_auto_retries-self.auto_retries_reserved
        }))
    }
}

#[derive(Default)]
pub(crate) struct Budget {
    pub limits: Option<Limits>,
    usage: Mutex<Usage>,
}

impl Budget {
    pub fn call(&self, phase: &str, emit: &Emit<'_>) -> Result<()> {
        self.reserve(1, 0, "model_call", phase, emit)
    }

    // Avoid a useless version probe or human question when no continuation
    // is possible. Only call() at dispatch can acquire the slot.
    pub fn check_call(&self, phase: &str, emit: &Emit<'_>) -> Result<()> {
        self.reserve(0, 0, "model_call", phase, emit)
    }

    pub fn retry(&self, retries: usize, reason: &str, phase: &str, emit: &Emit<'_>) -> Result<()> {
        self.reserve(0, retries, reason, phase, emit)
    }

    // A retry reserves permission to start recovery. Each resulting model
    // dispatch still needs its own call reservation, including the Lead.
    fn reserve(
        &self,
        calls: u32,
        retries: usize,
        reason: &str,
        phase: &str,
        emit: &Emit<'_>,
    ) -> Result<()> {
        let Some(limits) = self.limits else {
            return Ok(());
        };
        let (usage, refused) = {
            let mut used = self.usage.lock().unwrap();
            let refused = if used.calls_reserved >= limits.max_calls {
                Some(CALL_LIMIT)
            } else if retries > (limits.max_auto_retries - used.auto_retries_reserved) as usize {
                Some(RETRY_LIMIT)
            } else if calls == 0 && retries == 0 {
                return Ok(());
            } else {
                used.calls_reserved += calls;
                used.auto_retries_reserved += retries as u32;
                None
            };
            (*used, refused)
        };
        let mut event = json!({"reason":reason,"calls_reserved":usage.calls_reserved,"auto_retries_reserved":usage.auto_retries_reserved});
        if let Some(message) = refused {
            event["code"] = json!(code(message));
            emit(phase, "Core", "run_budget_blocked", &event.to_string());
            bail!(message);
        }
        emit(phase, "Core", "run_budget_reserved", &event.to_string());
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn concurrent_reservations_and_reordered_receipts_respect_both_limits() {
        let limits = Limits {
            max_calls: 7,
            max_auto_retries: 3,
        };
        let budget = Budget {
            limits: Some(limits),
            ..Default::default()
        };
        let receipts = Mutex::new(Vec::<Usage>::new());
        let emit = |_: &str, _: &str, kind: &str, message: &str| {
            if kind == "run_budget_reserved" {
                receipts
                    .lock()
                    .unwrap()
                    .push(serde_json::from_str(message).unwrap());
            }
        };
        // A declined batch must not partially consume retry slots.
        assert!(budget.retry(4, "worker_recovery", "cook", &emit).is_err());
        let start = std::sync::Barrier::new(16);
        let accepted = std::thread::scope(|s| {
            let handles: Vec<_> = (0..16)
                .map(|_| {
                    s.spawn(|| {
                        let retry = budget.retry(1, "worker_recovery", "cook", &emit).is_ok();
                        start.wait();
                        let call = budget.call("cook", &emit).is_ok();
                        (u32::from(call), u32::from(retry))
                    })
                })
                .collect();
            handles
                .into_iter()
                .map(|t| t.join().unwrap())
                .fold((0, 0), |(c, r), (a, b)| (c + a, r + b))
        });
        assert_eq!(accepted, (7, 3));
        let mut usage = Usage::default();
        for receipt in receipts.into_inner().unwrap().into_iter().rev() {
            usage.observe(receipt);
        }
        let report = usage.report(limits).unwrap();
        assert_eq!(report["remaining_calls"], 0);
        assert_eq!(report["remaining_auto_retries"], 0);
    }
}
