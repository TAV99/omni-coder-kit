# P9 · Subagent Experience Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Implemented in Rust Core. See [P9](../P9.md) and the [published contract](../IPC.md#p9-subagent-cards). Desktop verification remains separate.

**Goal** — Show one expandable thread of delegated work with trustworthy status, attempts and reassignment history.

**Architecture** — Build a read-only projection over existing run events and graph replay. Rust provides stable identities and the current control targets, while SwiftUI groups them under the Lead.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Builds on [P1 history and routing](../P1.md), [P6 recovery](../P6.md), [P7 conversations](../P7.md) and [P8 gates](P08-interactive-questions.md). No second scheduler or per-worker chat sessions. No new worker permissions.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

While the Lead explains progress, I expand two parallel tasks. Backend has finished. Frontend has exhausted its quota. After reassignment I can see both attempts on the same card, open the reviewer’s result and return to the conversation. A reused checkpoint must never look like another paid or live call.

## Rust Core and persistence

Create `src/store/agents.rs`. Fold safe events into a per-run view and use `src/graph/replay.rs` for authoritative owner, executor, dependencies and reuse. Use `src/store/activity.rs` for the same allowlisted reasons and routes as the timeline. A card identifies work, not a provider. Use `(run_id, role, task_id)` as the logical identity, with a separate reviewer card. P13 must extend identity for replaced nodes. Group changes by workspace attempt and task attempt. Preserve parallel ordering by first visible sequence.

Schema stays v2. Approved DAG tasks now emit one task_declared each for unique card cursors. Legacy DAG cards begin at their first task_started. Prefer existing `task_started`, `task_completed`, `task_reused`, `graph_revised`, `role_switched`, `turn_finished` and review events. In `src/interaction.rs` and `src/engine.rs` emit a matching `turn_started` with the allocated turn ID, task ID and executor before provider invocation for interactive workers. Carry turn ID into the finish event. Older recordings may lack exact timing. Use null when unknown. Never infer a model call from a task start or a completion from elapsed time.

## Proposed IPC and CLI

```sh
omni-core agents 17
omni-core agents 17 128
omni-core snapshot 17
```

`v1.agents` accepts `{"id":17,"through":128}`. Omit `through` for the latest journal boundary. Return the Lead name and a list of cards. The example shows a single card extracted from that list.

```json
{"card_id":"worker:b","role":"worker","task_id":"b","owner":"Frontend","executor":"Backend","status":"running","wave":2,"reused":false,"first_seq":50,"attempts":[{"workspace_attempt":1,"task_attempt":1,"executor":"Frontend","state":"failed","reason":"quota","turn_id":2},{"workspace_attempt":1,"task_attempt":2,"executor":"Backend","state":"running","reason":null,"turn_id":3}]}
```

The response envelope contains `id`, `through_seq`, `lead`, `cards`, `has_more` and `next_after`. Use optional `after` as an exclusive first-event sequence and `limit` from 1 to 16, default 16. Hold `through` fixed when paging. Use a distinct source event per card, including independent assignments. Include observed provider, configured model and elapsed milliseconds where available. Exclude file bodies, raw logs, prompts, diagnostics, private summaries and checkpoint payloads. Never use a historical record to enable controls. Match a fresh `snapshot.turns` or `snapshot.gate` with the selected run.

## Implementation tasks

### 1. Reconstruct the cards

- [x] Write `p09_agents_replay` in `src/store/agents.rs` and register the module in `src/store.rs`. Feed events for worker A completion, worker B quota, reassignment and review. Assert two worker cards and one reviewer, with two attempts on B.
- [x] Run `cargo test --locked --lib p09_agents_replay`. Confirm a failing fold before implementing `Store::agents` in one read transaction. Handle pre-P9 recordings without inventing turn IDs.
- [x] Use the existing read-only `Replay::view` fields in `src/graph/replay.rs` for the fold. For independent work use assignment owner and phase. A reviewer retry appends an attempt to its existing card. Rerun the focused test.

### 2. Correlate live turns and reconnect

- [x] Add `p09_agents_reconnect` to `tests/lifecycle.rs` using `install_recovery_fixture` and `start_recovery_daemon`. Start the existing interactive manual-recovery scenario. Expect a missing method before registration.
- [x] In `src/interaction.rs` reserve the ID under the mutex and release it before emitting turn events. Match finish and cancellation by ID even when the owner has changed. Cross-check with `src/engine.rs` and worker execution in `src/graph.rs`.
- [x] Wire `v1.agents` into `src/service.rs` and `agents` into `src/bin/core.rs`. Validate positive bounds, reject future cursors, and compare a frozen page before and after stopping the disposable daemon.
- [x] Run `cargo test --locked --test lifecycle p09_agents_reconnect` and `cargo test --locked --test lifecycle coordinate_cli_recovers`. Require both to pass.

Example after reassignment in the run 1 fixture with service home `h`

```rust
let view = request(h,"agents",json!({"id":1})).unwrap();
let b = view["cards"].as_array().unwrap().iter()
    .find(|c| c["card_id"]=="worker:b").unwrap();
assert_eq!(b["owner"],"Frontend");
assert_eq!(b["executor"],"Backend");
assert_eq!(b["attempts"][0]["reason"],"quota");
assert!(!view.to_string().contains("BASE_B"));
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Recovered checkpoint and real worker finish together | Reused badge only on the matching task. No invented duration or provider turn. |
| Expired turn ID after reassignment | Existing stop and pause commands refuse the stale target. |
| Reconnect after several waves | Same pinned pages, no duplicates, no jump between runs. |
| Reviewer failover and failed review | Provider change and verdict appear as separate facts. |
| P8 question pending | Only Lead interaction is active. No fabricated worker cards. |

## SwiftUI requirements and prompt

> Work only in OmniKit. Add a compact agent group inside LeadView, anchored to the run's journal order. Render each worker and the reviewer with role, owner, current executor, status, provider, duration if known and checkpoint reuse. Expand to inspect attempts, dependencies, failure reasons and links to Tasks, Graph and Activity. Match snapshot identities for every control. Keep rows stable during parallel updates and give VoiceOver a text summary. Use existing task views when agents is unavailable. Test duplicate pagination, stale actions and recovery without modifying Rust.

## Definition of Done

- [x] Independent and coordinated jobs, including an old recording, have deterministic cards with no raw source. Restart keeps pinned results stable.
- [x] Document the new projection, ordering and live-action restrictions in `IPC.md` and `P9.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P8](P08-interactive-questions.md) ← [Roadmap](../ROADMAP.md) → [P10](P10-live-conversation-steering.md)
