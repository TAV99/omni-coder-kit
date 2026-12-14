# P15A · Rust Core End-to-End Testing Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Run the release CLI over IPC. Keep all test controls in the test harness.

**Goal** — Verify the Rust release binary and terminal client from job submission to reviewed candidate and record shared observations for P15B.

**Architecture** — Exercise the release binary over its private socket with deterministic CLI doubles. Publish normalized observations for the Swift contract suite. Keep test controls outside production IPC.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

**Verified on 2026-12-14.** See the [execution record, isolation limits and shared observations](../P15.md). All three release runs passed 12 checks. The [desktop adapter](P15B-contract-integration.md) remains a separate gate.

## Global constraints and dependencies

Requires the verified Core contracts through [P14](P14-memory-context.md). Run independently of OmniKit. P15B owns desktop adapter checks. P15C owns the full application journey.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

I start a sign-in project, answer a question, approve a plan and follow two workers. A worker runs out of quota. I reconnect from a second window, authorize a scoped change and review a tested patch. I expect both clients to agree on which decisions succeeded and which files would change.

## Rust Core and persistence

Use `tests/lifecycle.rs` as the working reference. Create `tests/e2e.rs` with fixture helpers under `tests/support/mod.rs`. Extract only the helpers shared by both suites. Keep deterministic provider frames in `tests/fixtures/` and expected observations in `tests/scenarios/`. Use a unique private HOME, OMNI_NATIVE_HOME, project and process group for every case. Fail closed if the fixture executable cannot be resolved. Deny network access in offline jobs.

No new schema. Build v2 histories from synthetic SQL fixtures and run the P14 upgrade on copies. Compare run IDs, action counts, parent links, gate versions and evidence before and after. Do not include databases, real project files or account state in test artifacts.

## IPC and CLI contract under test

No new production method or command. Read `v1.health` at startup and after reconnect. Exercise real `v1.start`, `v1.snapshot`, `v1.events`, `v1.chat`, `v1.conversation`, graph, recovery and candidate methods. For later features consume the names actually published in `IPC.md`. Never introduce an IPC method to force a test failure or skip a gate.

From `native/`, run the first two filters now. Run the release matrix after implementing the suite.

```sh
cargo test --locked --test lifecycle conversation_
cargo test --locked --test lifecycle crash_recovery
cargo test --locked --release --test e2e p15_
```

Normalize generated IDs by first appearance, paths to fixture-relative names and timestamps to ordering assertions. Preserve task identity, actor role, causality, version and per-target invocation counts. Compare invariants across independent runs. Never depend on which parallel worker finishes first.

Example expected result stored in `tests/scenarios/recover.json`

```json
{"case":"recover","parent_status":"interrupted","child_status":"awaiting_human","replayed_receipts":1,"reused_tasks":["a"],"fresh_test":true,"fresh_review":true,"project_writes":0}
```

## Implementation tasks

### 1. Make the harness reproducible

- [x] Add `p15_fixture_isolation` and `p15_fixture_missing` to `tests/e2e.rs`. Run `cargo test --locked --test e2e p15_fixture`. Confirm failure when the fixture resolver would select an installed real provider.
- [x] Implement per-case setup, binary identity checks, readiness by socket PID, bounded polling and cleanup on panic in `tests/support/mod.rs`. P11 injects time into internal checks only. Drive the unmodified release process with short synthetic reset timestamps and bounded polling. Control faults by fixture input and process lifetime. Never wait for real quota.
- [x] Move common setup out of `tests/lifecycle.rs` without changing its assertions. Rerun the existing two filters and both isolation tests. Assert that each child process exits and every source tree hash remains unchanged.

### 2. Verify realistic combinations

- [x] Add one `p15_` test per matrix row below. Make each fail for a specific mismatched observation before completing its expected trace. Use the real Node fixture plus a compiled project from `examples/modules/` for independent evidence.
- [x] In `tests/support/mod.rs` reject unrecognized output fields before serializing trace artifacts. Inject a synthetic private marker into model diagnostics and verify it never appears in exported evidence.
- [x] Run the complete fixture suite three times including concurrent projects. Record counts, platform, build identity, phase coverage and failed assertions. Compare causal constraints and stable outcomes.

Example Rust assertions for a normalized recovery trace in `actual`

```rust
let expected: serde_json::Value =
    serde_json::from_str(include_str!("scenarios/recover.json")).unwrap();
assert_eq!(actual, expected);
assert!(!actual.to_string().contains("PRIVATE_FIXTURE_MARKER"));
```

## Acceptance and failure matrix

| Case | Fault or action | Required observation |
| --- | --- | --- |
| Conversation | Lose receipt, repeat key, answer P8 form | One message and one form submission. Chat cannot start workers. |
| Parallel work | Reassign B while A completes | Accurate P9 owners, executors and attempts. No extra call for A. |
| Streaming | Drop preview, switch route, reject steering | One committed answer. No rejected instruction reaches the worker. |
| Quota | Unknown reset, known reset, cancel before wake | Zero blind retries and at most one eligible retry. |
| Tools | Deny, then approve one verified call | No side effects on denial. One launch despite duplicate acceptance. |
| Graph | Split B, invalidate C, interrupt before merge | Completed A is retained. Old evidence cannot settle the new graph. |
| Recovery | Kill only test daemon after a checkpoint | One explicit child, fresh approval, tests and review. Match recover.json. |
| Memory | Upgrade a copy, revoke a note, open another project | No cross-project context or stale recovery. |
| Delivery | Modify base after review, retry an offline draft receipt | Stale selection blocked. No real GitHub request, integration or publication. |
| Compatibility | Legacy capability list and unknown event | Graceful fallback, no unsupported mutations and no invented state. |

## Definition of Done

- [x] Every matrix row has release evidence. Run the suite three times including concurrent projects, verify cleanup and repeat P0–P7 regression checks.
- [x] Publish the command matrix, fixture semantics and separate Core, Swift and live status in `P15.md`. Leave missing desktop evidence open for P15B and P15C.
- [x] Run [shared verification](../ARCHITECTURE.md#verification-and-handoff), record results and risks, and update the roadmap and handoff.

[P14](P14-memory-context.md) ← [P15 overview](P15-e2e-testing.md) → [P15B](P15B-contract-integration.md)
