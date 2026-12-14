# P10 · Live Conversation & Steering Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Implemented in Rust Core. See [P10](../P10.md) and the [published contract](../IPC.md#p10-live-replies-and-steering). Desktop verification remains separate.

**Goal** — Let users follow a Lead reply as it arrives and explicitly propose a change while work is running.

**Architecture** — Keep the one-request socket protocol and poll a bounded live preview. Persist final replies and steering decisions separately. Apply approved instructions only to eligible work at a safe boundary.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [P7](../P7.md), [P8](P08-interactive-questions.md) and [P9](P09-subagent-experience.md). Preserve the P7 chat path for providers that return only final responses. P10 changes pending task instructions within existing grants. [P13](P13-advanced-replanning.md) owns structural graph edits.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

I read a reply while it is being generated. I then ask to add accessibility checks to pending task B. The Lead shows the exact revised instruction and waits. The current wave can finish. No affected work starts under the new instruction until I accept it. I can reject the change and continue the approved plan.

## Rust Core and persistence

Create `src/stream.rs` for a bounded per-message preview and `src/steering.rs` for typed instruction replacement. Declare both in `src/lib.rs`. A preview belongs to `(run_id,message_id,generation)`. A provider switch starts a new generation and drops the previous prefix. A monotonically increasing revision replaces the displayed prefix. One committed P7 answer remains authoritative.

Keep schema v2. Stream bytes are transient. Store `steer_requested`, `steer_proposed`, `steer_decided` and `steer_applied` events with request ID, base revision, target, proposal digest and decision. Keep private instructions out of the filtered timeline and handoff. Record the effective instruction digest in the checkpoint input. Recovery refuses reuse for interrupted runs with steering requests. Use an explicit retry with fresh planning. Claude fixtures cover incremental text. Codex and AGY remain final-only.

## Proposed IPC and CLI

```sh
omni-core reply-preview 17 4
omni-core steer 17 change-1 b "Include keyboard navigation checks"
omni-core snapshot 17
omni-core decide-steering 17 s1 1 reject decide-1
```

| Method | Params | Result |
| --- | --- | --- |
| `v1.reply_preview` | `id,message_id` | `generation,revision,state,text` with states waiting, live, final, unavailable or discarded |
| `v1.steer` | `id,key,task_id,text` | `request_id,accepted,replayed` for an interactive coordinated run |
| `v1.decide_steering` | `id,key,request_id,version,decision` | Accepted receipt for accept or reject, including replay status |

Example proposed `snapshot.gate`

```json
{"kind":"steering","request_id":"s1","version":1,"base_revision":0,"task_id":"b","before":"Test checkout","after":"Test checkout and keyboard navigation"}
```

Submitting a steer request explicitly opts into that decision gate. A run never opens it from an ordinary chat turn. Restrict steering to a single pending request and a queued, unstarted task. Reject a gate conflict or a stale target with a refreshable error. Limit request text to 2048 UTF-8 bytes and resulting task text to the current graph limit of 1500 bytes. Bind the version to an immutable proposal. A chat message cannot substitute for either mutation.

## Implementation tasks

### 1. Render only valid preview text

- [x] In `src/stream.rs` write `p10_stream_frames` with fragmented UTF-8, two JSON frames in one read, a split credential marker, duplicate frames, route switch, cancellation and final-only output. Run `cargo test --locked --lib p10_stream_frames` to reproduce the missing decoder.
- [x] In `src/provider.rs` add a Lead-chat-only frame callback alongside bounded capture. Preserve the existing timeout, process-group shutdown, stdout limit and stderr handling. Parse only documented assistant text frames verified by offline fixtures. Keep untrusted metadata, tool calls and internal reasoning out of the callback.
- [x] Hold incomplete lines and check the accumulated candidate under the existing text policy before publication. Buffer unfinished sensitive prefixes. If frame semantics cannot support safe previews, publish unavailable and use the final validator. Cap displayed text at 16 KiB, coalesce updates and clear on error.
- [x] Connect `src/interaction.rs`, `src/engine.rs`, `src/service.rs` and `src/bin/core.rs`. Append one final answer through P7. Rerun the decoder tests and `cargo test --locked conversation`.

### 2. Apply a reviewed change at a wave boundary

- [x] Add `p10_steering_boundary` in `tests/lifecycle.rs` with a dependent B and a blocked fixture A. Queue the change before A completes. Confirm the test fails before registration with `cargo test --locked --test lifecycle p10_steering_boundary`.
- [x] In `src/graph.rs` and `src/steering.rs` reserve the target under the scheduling lock. Finish the current wave, recheck eligibility and open a distinct steering gate. Serialize conflicts with worker recovery. If B is no longer eligible, expire the request and surface the reason.
- [x] Validate the accepted instruction in `src/graph/replay.rs` and `src/store.rs`. Keep the approved base plan for audit, then apply only a matching decision before the next task start. Bind `src/graph/checkpoint.rs` and `src/store/session.rs` to the effective plan. Rejection leaves B unchanged.
- [x] Register both commands and keyed receipts. Rerun the focused lifecycle test. Compare live and replayed instructions after a simulated crash.

Example race assertion inside the fixture, after proposal s1 has opened

```rust
let p = json!({"id":1,"key":"d1","request_id":"s1","version":1,"decision":"reject"});
assert_eq!(request(h,"decide_steering",p.clone()).unwrap()["replayed"],false);
assert_eq!(request(h,"decide_steering",p).unwrap()["replayed"],true);
assert!(request(h,"decide_steering",json!({"id":1,"key":"d2","request_id":"s1",
    "version":1,"decision":"accept"})).is_err());
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Live fixture pauses before its final frame | At least one eligible preview becomes visible first. Final text replaces it exactly once. |
| Provider changes or a late preview arrives | Superseded generations cannot overwrite the current answer. No fragment enters history. |
| Change targets an active or completed task | Refusal without stopping the existing turn. |
| Daemon stops between decision and apply | No silent change. Recovery checks the last durable applied instruction and requires fresh approval. |
| New instruction requests a new file | Existing write grants remain enforced and structural requests are deferred. |

## SwiftUI requirements and prompt

> Work only in OmniKit. Poll reply_preview for visible pending replies. Replace previews by generation and revision, prefer the final conversation row and stop polling after settlement. Show a separate Suggest change action on eligible queued tasks. Present the current and proposed instructions together with Accept and Reject. Keep typed chat distinct. Show a stale state when the task starts first. Support final-only providers and old daemons. Test a late preview, keyboard cancellation and reconnection without modifying Rust.

## Definition of Done

- [x] Demonstrate a real incremental fixture, final-only fallback, cancellation and a steering decision with one dispatch. No partial evidence reaches review.
- [x] Record supported frame formats, command examples, durability rules and unverified live providers in `IPC.md` and `P10.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P9](P09-subagent-experience.md) ← [Roadmap](../ROADMAP.md) → [P11](P11-quota-auto-resume.md)
