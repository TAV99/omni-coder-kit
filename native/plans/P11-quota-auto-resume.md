# P11 · Quota Detection & Auto Resume Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Implemented in Rust Core. See [P11](../P11.md) and the [published contract](../IPC.md#p11-quota-policy-and-automatic-retry). Desktop verification remains separate.

**Goal** — Resume eligible work once after a verified CLI quota reset while keeping completed work and respecting pause and cancellation.

**Architecture** — Classify structured provider failures, try authorized alternatives first and wait only under an explicit run policy. Keep waits within the active process and record every transition for replay.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [P1 routes](../P1.md), [P6 recovery](../P6.md) and [P9 attempts](P09-subagent-experience.md). Coordinate with [P10](P10-live-conversation-steering.md) at a scheduling boundary. A provider version, login error or example five-hour window supplies no reset deadline. Worker waits apply to coordinated graphs. Forced manual worker recovery stays manual. Each provider receives at most one automatic probe in a run. The classifier allowlist and unsupported forms are documented in P11.md.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

One worker finishes and another hits quota with no eligible backup. I can see the affected CLI and a known reset time, allow a bounded wait, turn that policy off, pause or cancel. An eligible retry runs only the unfinished task. When the provider gives no reliable deadline, I receive a recovery choice or an explicit failure.

## Rust Core and persistence

Create `src/quota.rs` with a typed observation, an injectable clock and a wait state machine. Register it in `src/lib.rs`. In `src/provider.rs` parse only allowlisted structured provider error fields using sanitized fixtures for each supported CLI. Treat ordinary model text as content. Existing broad quota detection can suppress an exhausted route, but it cannot authorize a timer. Track provider, affected role or task, observed time, optional reset timestamp and classified reason. Never record raw stderr or credentials.

Keep schema v2 and existing active statuses. Use `quota_policy_changed`, `quota_wait_started`, `quota_wait_ended` and `quota_retry_claimed`. A wait is supplemental state on a running or paused run. It retains the active project lock and capacity slot. Persist the retry claim before dispatch. A restart ends the wait via P6 interruption. A child begins with auto-resume off and has no inherited timers.

## Proposed IPC and CLI

```sh
omni-core quota 17
omni-core quota-policy 17 wait-1 18000
omni-core quota-policy 17 disable-1 0
```

`v1.quota` accepts only `id`. `v1.set_quota_policy` takes `id,key,max_wait_seconds` and returns `id,accepted,replayed,max_wait_seconds`. Set the policy before a failure, for example at plan approval. Zero disables it. Positive values up to 86,400 seconds opt into waiting on this run. The value is the maximum permitted delay, never the inferred time until reset.

```json
{"id":17,"max_wait_seconds":18000,"waits":[{"wait_id":"w1","task_id":"b","role":"worker","provider":"agy","state":"waiting","observed_at":1797178700,"reset_at":1797180500,"remaining_retries":1}]}
```

Times are UTC Unix seconds. Return null for an unknown reset. For Lead and reviewer turns use a role plus a null task ID. Display the countdown locally with an absolute time. Only the daemon decides whether to retry.

## Implementation tasks

### 1. Detect a usable deadline

- [x] Write `p11_quota_classification` in `src/quota.rs` for a valid absolute reset, valid retry delay, unknown quota window, malformed time, overflow, authentication failure and an assistant quoting a quota error. Run `cargo test --locked --lib p11_quota_classification` before implementing.
- [x] Parse error envelopes near `cli_reply` in `src/provider.rs` before text reduction. Use checked arithmetic. Retain a future deadline only when its source and units are known. Record a normalized observation through `src/routes.rs`. Rerun the classification test.
- [x] In `src/store/activity.rs` project only normalized reasons and timestamps. Wire the query and validated keyed policy in `src/service.rs`, `src/store.rs` and `src/bin/core.rs`. A replayed policy change must not re-enable an older policy.

### 2. Wait once without blocking the service

- [x] Add `p11_quota_clock` under `src/quota.rs` and `p11_quota_resume` in `tests/lifecycle.rs`. Drive the clock manually in unit tests. Use a gated local CLI double in the lifecycle test. Verify the missing transition with `cargo test --locked p11_quota`.
- [x] In `src/routes.rs` and `src/graph/recovery.rs` exhaust authorized fallbacks first. Wait only for a pending required turn with a verified reset inside the policy. Preserve manual recovery and the existing correction and revision budgets. Exclude advisory chat, tools and delivery commands.
- [x] Use a cancellable condition variable outside service and interaction locks. Recheck the wall deadline and monotonic elapsed budget on every wake. Pause defers dispatch, cancel terminates it and disabling the policy returns to ordinary recovery. An expired budget cannot start a call.
- [x] In `src/graph/replay.rs` and `src/routes.rs` consume the recorded claim before clearing just the applicable exhaustion marker. Coalesce concurrent waits for one provider generation and allow one probe through a real pending turn. Only a successful response releases other pending work. A second quota result returns to normal recovery.
- [x] Rerun `cargo test --locked p11_quota` and `cargo test --locked --test lifecycle crash_recovery`. Verify prompt counts and no sleeps tied to actual subscription windows.

Clock test oracle for a fixture recording provider calls as UTC seconds

```rust
fn assert_one_retry(calls: &[i64], reset: i64, deadline: i64) {
    assert_eq!(calls.len(), 2);
    assert!(calls[0] < reset);
    assert!((reset..=deadline).contains(&calls[1]));
}
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Backup available, policy on | Existing route or reassignment wins. No unnecessary wait. |
| Deadline missing, past or beyond policy | No timer and no guessed retry. Recovery explains why. |
| Two wakeups, pause at deadline, cancel before release | At most one claim. Zero provider calls while paused or after cancellation. |
| Crash before or after claim | Startup has zero active dispatches. Parent shows interruption and the child requires explicit recovery. |
| Quota clears on B | A remains complete, B retries once and tests and review run against the fresh candidate. |

## SwiftUI requirements and prompt

> Work only in OmniKit. Add a run-scoped auto-resume toggle, maximum wait and a clear off state. Show verified reset time, provider, affected work, known or unknown status and remaining retry count on agent cards. Derive display countdowns locally. Never trigger dispatch from the UI timer. Keep ordinary pause, cancellation and manual recovery accessible. Reset the toggle on a child run. Verify unknown windows, suspension, clock changes and reconnection. Leave Rust unchanged.

## Definition of Done

- [x] A fake-clock trace proves no early call, duplicate dispatch, automatic paid fallback or retry on restart. Offline tests cover both workers and role routes.
- [x] Publish observed provider coverage, unsupported reset formats and policy semantics in `IPC.md` and `P11.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P10](P10-live-conversation-steering.md) ← [Roadmap](../ROADMAP.md) → [P12](P12-mcp-plugin-execution.md)
