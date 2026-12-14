# P13 · Advanced Dynamic Replanning Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Rust Core and CLI implemented on 2026-12-14. See [the delivered contract](../IPC.md#p13-structural-replans). Desktop verification remains separate.

**Goal** — Allow the Lead to split, merge or replace unfinished graph tasks while keeping valid completed work and explicit user control.

**Architecture** — Validate a complete candidate graph against the frozen Job. Compute the change set in Rust, ask for approval and switch the graph atomically between waves. Replay the same validation during recovery and settlement.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [existing recovery](../P1.md), [P6](../P6.md), [P9 cards](P09-subagent-experience.md) and [P10 steering](P10-live-conversation-steering.md). Respect active [P11 waits](P11-quota-auto-resume.md) and [P12 tool grants](P12-mcp-plugin-execution.md). Only interactive coordinated jobs that opt in may receive a structural proposal.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

Task A is complete. Pending B owns two files and C depends on B. The Lead proposes B1 followed by B2, each covering one original file, then C depends on B2. I inspect a graph diff, see which outputs are retained and approve the replacement. A remains complete. B never starts and its historical card points to B1 and B2.

## Rust Core and persistence

Create `src/graph/replan.rs` and register it in `src/graph.rs`. Keep ordinary `Graph::revised` for bounded provider recovery. Introduce `graph_version` starting at 1 for structural replacements. Retain independent plan version, recovery revision, task attempt, correction count and workspace attempt. Compute a canonical base digest over the current graph, routing, completed identities, pending eligibility and version to detect intervening changes.

Keep SQLite schema v2. No table migration is required. Add `replan_requested`, `replan_proposed`, `replan_rejected`, `replan_expired` and `replan_applied`. Commit the human decision, immutable candidate digest, new version and replacement map together before dispatch. A private proposal holds the candidate within the event limit. Store only IDs, counts and version in the filtered timeline. Extend the P9 card key for replacement nodes with their first graph version. Retained tasks keep their existing card ID. Rebuild from the original approved graph plus the ordered applied revisions. Interrupted drafts require a fresh proposal.

## IPC and CLI

Enable `structural_replans` at start with `--structural-replans`. A user can explicitly request a proposal or the Lead can suggest one when a dependency blocks progress. Require the same decision path in both cases.

```sh
omni-core propose-replan 17 r-key-1 "Split checkout validation from persistence"
omni-core replan 17 r1
omni-core decide-replan 17 r1 1 accept r-key-2
```

| Method | Parameters and behavior |
| --- | --- |
| `v1.propose_replan` | `id,key,text` → request ID. Queue at a safe boundary and reject a second pending change. |
| `v1.replan` | `id,request_id` → immutable preview with complete tasks, before and after edges, owners, writes, reuse candidates, invalidations and reason. |
| `v1.decide_replan` | `id,request_id,version,decision,key` → receipt with effective graph_version. Accept or reject only the exact displayed gate. |

Example summary inside the preview. The candidate task records are obtained from the same response.

```json
{"request_id":"r1","version":1,"base_graph_version":1,"proposed_graph_version":2,"retained":["a"],"replaced":{"b":["b1","b2"]},"changed":["c"],"invalidated":["b","c"],"requires_new_run":false}
```

Reject new owners, file grants, roles, tools or suite changes in place. A request outside the frozen grants returns `requires_new_run=true` and a reason. Let the user explicitly choose a new Job with reviewed grants. No automatic escalation or silent parent retry.

## Implementation tasks

### 1. Validate a proposed graph

- [x] Add `p13_replan_split` and `p13_replan_invalid` in `src/graph/recovery_tests.rs` using a four-node result. Run `cargo test --locked --lib p13_replan` and confirm the missing replacement semantics.
- [x] Parse the whole candidate through `Graph::parse`. Enforce 1–16 tasks, unique stable IDs, exact write coverage, valid shared writers, one assignment per configured worker at minimum and an acyclic graph. Never reuse retired IDs for new work.
- [x] Compare completed task owner, executor, instruction, dependencies, file set and checkpoint key byte for byte. Reject an edit to completed or running work. Require replacement mappings to explain every removed pending ID. Preserve failed-task exclusions.
- [x] Compute invalidation from changed roots over both old and new descendant edges in `src/graph/checkpoint.rs`. A changed dependency or input prevents reuse. Recompute waves and inspect the targeted test results.

### 2. Persist approval and resume safely

- [x] Add `p13_replan_restart` in `tests/lifecycle.rs` and a scripted split response to `tests/fixtures/recovery.c`. Run `cargo test --locked --test lifecycle p13_replan_restart` before wiring.
- [x] In `src/engine.rs` and `src/graph.rs` allow one pending request between waves. Serialize with recovery, steering and quota waits. Reject stale base digests, bound structural approvals to two per run and never reset existing failure budgets.
- [x] Add typed methods and a versioned gate to `src/service.rs`, `src/interaction.rs` and `src/bin/core.rs`. Update live execution, reviewer material, task-linked findings and P9 cards together. Retain historical identities and lineage.
- [x] In `src/store.rs`, `src/graph/replay.rs` and `src/store/session.rs` verify author, proposal hash and base at every apply. Reconstruct the effective plan before P6 input checks. Discard superseded build or review evidence. Rerun the focused test and `cargo test --locked recovery`.

Example oracle for the split fixture with the response in `preview`

```rust
assert_eq!(preview["retained"],json!(["a"]));
assert_eq!(preview["replaced"]["b"],json!(["b1","b2"]));
assert_eq!(preview["invalidated"],json!(["b","c"]));
assert_eq!(preview["requires_new_run"],false);
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Valid split and merge of pending siblings | No duplicate writes. Original completed work runs once. Correct edges reach the reviewer. |
| Cycle, ID recycling, dropped mandatory file or changed completed input | Proposal rejected before dispatch. Active graph unchanged. |
| Another worker completes before approval | Stale digest expires. A fresh proposal must reflect the completion. |
| Duplicate decision or crash during commit | Exactly one version increment or no change. Replay and the live graph agree. |
| New file beyond scope | Separate user-reviewed run required. No permission expansion. |

## Implementation evidence

The initial graph tests lacked replacement support. The first CLI check lacked the structural methods. After implementation, `cargo test --locked p13_replan` passed 3 library and 5 lifecycle tests. The recovery filter passed 17 tests. Shared verification passed formatting, warning-free Clippy, release build and all 167 tests including ignored probes. Offline release runs for split and merge each produced one TypeScript build, Node test and scripted review. A modified second approval referencing the first proposal digest failed graph, card and candidate replay.

Dispatch is frozen from proposal through decision. A worker finishing while the request is queued enters the new base. Replay rejects an intervening worker transition or changed checkpoint. Unresolved previews expire on interruption. The [guide](../P13.md) covers limits, the private event journal and recovery. Live providers and the separate SwiftUI worktree remain unverified.

## SwiftUI requirements and prompt

> Work only in OmniKit. Render an inline proposed graph diff with before and after dependencies, file ownership, retained outputs, invalidated work and the reason. Use a keyboard-accessible list alongside Graph. Keep replaced agent cards as history with links to successors. Bind approval to request ID and version. Explain why additional grants need a new run. Never manufacture replacement tasks or merge a proposal locally. Test concurrent changes, recovery and an expired proposal. Leave Rust unchanged.

## Definition of Done

- [x] One approved split and one merge pass fresh build, test and review. Replayed evidence cannot authorize an older candidate.
- [x] Document graph versions, immutable grants, invalidation, rejection and recovery in `IPC.md` and `P13.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P12](P12-mcp-plugin-execution.md) ← [Roadmap](../ROADMAP.md) → [P14](P14-memory-context.md)
