# Lead P4 · Thread continuity, routing and worker questions implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Follow multiple linked runs and resolve task questions without leaving the Lead conversation.

**Architecture** — Keep the thread feed, run snapshot and task dialogue as separate projections. Route through reviewed presets. Only a live snapshot grants the ability to answer a worker.

**Tech stack** — SwiftUI, OmniCore RPC, Rust CLI fixtures and Swift Testing.

## Global constraints

Desktop owner after [P3](P3-design-team.md). Core owner verifies the [A/B/C contract](../../LEAD-CONTINUITY.md). Paths below use `apps/macos/OmniKit/`. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## A. Follow a project thread across runs

- [ ] Create `Tests/OmniCoreTests/RustThreadTests.swift` for two linked runs, a fork, an archived thread, search, a reconnect between pages and a pending entry settling in place. Test duplicate and missing entries before implementing the projection.
- [ ] Create `Sources/OmniCore/IPC/ThreadLibrary.swift` for `v1.discovery_list`, `v1.thread_rename`, `v1.thread_archive`, `v1.thread_fork` and `v1.thread_timeline`. Page with the same `through` and that page's `next_after` until `has_more` is false. Resume polling after the bound without `through`. Keep the run event cursor and discovery revision independent.
- [ ] Extend `Sources/OmniUI/Shell/SidebarView.swift` and `Sources/OmniUI/Lead/ConversationView.swift` with project-filtered search, rename, archive, restore, fork and linked history. Use the returned child on fork. Block archiving active work. Preserve historical links when another discussion begins. A second window must refresh after recovery.

## B. Route through authorized provider profiles

- [ ] Create `Sources/OmniCore/IPC/ProviderRegistry.swift`. Test `v1.provider_registry` with unknown authentication, missing executable, default model, past quota, rejected sign-in and a changed preset. Require zero provider launches from inventory reads.
- [ ] Add a preference picker to `Sources/OmniUI/Lead/TeamReviewView.swift`. Send `v1.team_route` with ordered preset worker names and required relative paths. Distinguish configured, observed and unknown values. Observed quota evidence cannot establish remaining credit. Never initiate login or switch providers silently.
- [ ] Compare the resolved grants, reviewer scope, fallback routes, policy and digest to P3. Neither preferred paths nor selection create new grants. Changing options requires fresh review.

## C. Bind questions to the requesting task

- [ ] Add `Tests/OmniCoreTests/RustWorkerDialogueTests.swift`. Opt into `worker_questions` only with `v1.worker_dialogue` and `v1.worker_answer` available, before `v1.team_route` or `v1.team_propose`. Confirm a new digest and leave P8 planning questions independent.
- [ ] Implement `Sources/OmniCore/IPC/WorkerDialogue.swift`. Read `worker_questions[]` as the live set returned by `v1.snapshot`. Read history with `v1.worker_dialogue` bounded by run event sequence. Only a pending unpaused turn of a running job accepts input. Bind each answer to the real IDs as in this fixture.

```json
{"id":42,"task_id":"api_route","turn_id":3,"request_id":"w3","key":"answer-42-3","answers":[{"id":"method","selected":["one"]}]}
```

- [ ] In `Sources/OmniUI/Lead/AgentCards.swift` keep one card per task with nested attempts, executor changes, Lead evidence, peer confirmation and escalations. In `Sources/OmniUI/Lead/QuestionViews.swift` identify the task before sending. Keep other eligible work visible. Render completed dialogue read-only.
- [ ] Add `Tests/OmniUITests/RustContinuityWindowTests.swift` for an underscore in the task ID, two pending workers, peer veto, stale answer after reassignment, pause, cancellation, replay after restart and an unchanged completed sibling. Reject changed payload under the same key. Never put answers or raw dialogue in logs.

## Exit checks

- [ ] From the combined root run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh` and the Rust checks in [shared checks](README.md#shared-checks). Verify all three suites executed. Confirm D/E/F usage and on-demand diffs remain bound to the correct run. Give [P5](P5-e2e.md) a two-window fixture and capability matrix.
