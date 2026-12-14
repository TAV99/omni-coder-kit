# P8 · Interactive Questions Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Implemented in Rust Core. See [P8](../P8.md) and the [published contract](../IPC.md#p8-interactive-questions). Desktop verification remains separate.

**Goal** — Let the Lead pause planning to collect a typed answer from the user without treating chat as consent.

**Architecture** — Extend the existing interactive gate and journal. The planner returns either a normal plan or a clarification request. Rust validates the request, issues identifiers and resumes the same planning loop after a valid answer.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [P7 chat](../P7.md) and [P6 restart handling](../P6.md). Preserve legacy planning for old clients. Limit the first release to interactive pre-dispatch planning, including plan change requests. Worker questions and mid-turn steering belong to later phases.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

I ask for sign-in. The Lead asks which methods to support and whether a deadline matters. I select two methods and type an optional note, then submit once. The Lead uses those answers to produce a plan. I can still reject or revise it before any worker runs.

`think → skill → plan → clarification → plan → plan approval → cook`. A clarification is a gate within `plan`. While waiting, status remains `running`, the project stays locked and chat is advisory. Never replace an open plan, recovery or correction gate.

## Rust Core and persistence

Add a default-off `interactive_questions` field to `store::Job` with `serde(default, skip_serializing_if = "std::ops::Not::not")`. Require interactive CLI mode. Create `src/questions.rs` with strict tagged enums for `text`, `single` and `multiple`, typed choices and typed answers. Declare it in `src/lib.rs`. Reject extra fields, duplicate IDs and values that fail `context::check_text`.

Use schema v2. Journal `question_opened` and `question_answered` with Core and Human authors. Keep this separate from `awaiting_input` in the plan phase because `reviewed_output` currently interprets that event as plan approval data. Publish the new gate only after committing it. Persist a receipt with the normalized answer and key digest. Keep answers private in `src/store/activity.rs` and `Store::handoff`. Retain only IDs and counts in timeline.

## Proposed IPC and CLI

Advertise `v1.questions` and `v1.answer_questions`. The read method accepts `id` and optional `through` and returns `id,through_seq,groups`. Each group carries opening and optional answer sequences, typed questions, saved answers and a state of open, answered or interrupted. Interleave these private records with P7 using event order. Only a matching current snapshot enables submission. The Lead returns a strict object containing only `questions`. Core assigns the group ID and monotonic version. Plan fields mixed into that envelope are invalid. Add `--questions` to `interactive` and map it to the opt-in Job field. The CLI reads the answer object from a regular JSON file capped at 16 KiB. The file supplies only `answers`. In the example, create the demo directory first and replace 17 with the returned run ID. The client takes IDs and key from the command.

```sh
omni-core interactive --questions rehearse /private/tmp/demo login-1 "Plan sign-in"
omni-core snapshot 17
omni-core questions 17
omni-core answer-questions 17 q1 1 answer-1 answers.json
```

Example `snapshot.gate` for the proposed rehearsal fixture

```json
{"kind":"clarification","question_id":"q1","version":1,"questions":[{"id":"methods","type":"multiple","label":"Sign-in methods?","required":true,"choices":[{"id":"email","label":"Email"},{"id":"apple","label":"Apple"}]},{"id":"deadline","type":"text","label":"Deadline?","required":false}]}
```

Example `v1.answer_questions` params

```json
{"id":17,"question_id":"q1","version":1,"key":"answer-1","answers":[{"id":"methods","selected":["email","apple"]},{"id":"deadline","text":"Friday"}]}
```

Return `{id,question_id,version,accepted,replayed}`. Each group contains 1–6 questions. Each choice question has 2–8 distinct options. Permit one recommended option without implicit submission. A custom value requires explicit `allow_other` and a nonempty `other` field. Count it as one selection. Single choice needs exactly one selection. Multiple choice needs at least one when required. Omit skipped optional answers. Bound text to 2048 UTF-8 bytes per field and the encoded group to 16 KiB. Issue at most three groups per planning cycle. A fourth request fails visibly without dispatch.

## Implementation tasks

### 1. Define a testable question contract

- [x] Add `p08_question_validation` to `src/questions.rs`. Cover duplicate choices, empty required values, mixed text and selection shapes, a skipped optional field and custom single-choice input.
- [x] Run `cargo test --locked --lib p08_question_validation` and confirm the failing case before implementing `validate_answers(group, answers)`. Normalize selections into declared order for replay comparison.
- [x] Update `src/store.rs` and all Rust Job initializers. Require the unchanged P7 serialization when the flag is false. Rerun the validator test and `cargo test --locked --test policy`.

### 2. Persist one answer and resume planning

- [x] In `tests/lifecycle.rs` add `p08_question_gate` using the existing `spawn` and `start` helpers. Use the gate above for opt-in rehearsal. The initial failure should be a rejected Job field or missing gate.
- [x] In `src/engine.rs` discriminate the clarification envelope before calling the assignment or graph parser. Send only validated answers as untrusted planning context to the Lead. Keep the pending revision note. Do not increment plan version for a question.
- [x] In `src/service.rs` and `src/interaction.rs` publish and wait on the existing condition variable. Validate identity before saving. A storage error keeps the gate open. A duplicate key with identical input retrieves its receipt even after advancement.
- [x] In `src/store/session.rs` invalidate the recoverable plan while clarifying a replacement. An unanswered gate interrupted before a new checkpoint requires an explicit retry. Never forward queued answers to a child.
- [x] Implement private history in `src/store/questions.rs` and register it in `src/store.rs`. Test that submitted forms remain readable after settlement and that interrupted drafts never appear answered.
- [x] Register CLI parsing in `src/bin/core.rs`, implement method discovery and rerun `cargo test --locked --test lifecycle p08_question_gate`.

Example assertions inside the lifecycle test with service home `h` and run 1

```rust
let gate = wait_gate(h, 1, "clarification");
assert_eq!(gate["question_id"], "q1");
assert!(request(h, "approve_plan", json!({"id":1,"version":1})).is_err());
let p = json!({"id":1,"question_id":"q1","version":1,"key":"a",
               "answers":[{"id":"methods","selected":["email"]}]});
assert_eq!(request(h,"answer_questions",p.clone()).unwrap()["replayed"],false);
assert_eq!(request(h,"answer_questions",p).unwrap()["replayed"],true);
assert_eq!(wait_gate(h,1,"plan")["version"],1);
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Two clients answer the same gate with different keys | One decision wins. The loser refreshes. No duplicate planner call. |
| Send ordinary chat or submit a stale version | The same question remains pending. No worker call. |
| Disconnect, pause, resume, cancel | Reconnection restores the active gate. Pause refuses new answers. Cancel wakes the waiter. |
| Restart after an answer but before a plan | Historical receipt remains readable. No implicit job, consent or reissue. |
| Legacy P7 job | No clarification envelope requested and normal plan tests pass. |

## SwiftUI requirements and prompt

> Work in OmniKit only. Extend CoreIPC, RustSession and LeadView with a clarification card under the Lead message. Negotiate questions and answer_questions before enabling the job flag. Rebuild answered cards from questions and order them alongside P7 messages by event sequence. Support radio buttons, checkboxes, free text, optional skip and explicit custom answers. Preserve drafts by run, question ID and version. Use one submit action and reuse the same key on transport loss. Keep the normal composer available for advisory chat. Show the next approval separately. Test Vietnamese text, keyboard navigation, VoiceOver, stale replies, reconnect and cancellation. Leave Rust unchanged.

## Definition of Done

- [x] Both independent and coordinated fixtures reach a new approval gate with zero worker starts before approval. Malformed input fails closed.
- [x] Publish the verified request, example answers file and old-client fallback in `IPC.md` and `P8.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P7](../P7.md) ← [Roadmap](../ROADMAP.md) → [P9](P09-subagent-experience.md)
