# Lead P4 · Thread continuity, routing and worker questions implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Follow multiple linked runs and resolve task questions without leaving the Lead conversation.

**Architecture** — Keep the thread feed, run snapshot and task dialogue as separate projections. Route through reviewed presets. Only a live snapshot grants the ability to answer a worker.

**Tech stack** — SwiftUI, OmniCore RPC, Rust CLI fixtures and Swift Testing.

## Global constraints

Desktop owner after [P3](P3-design-team.md). Core owner verifies the [A/B/C contract](../../LEAD-CONTINUITY.md). Paths below use `apps/macos/OmniKit/`. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## Core verification · 2026-12-17

These checks use disposable homes and local CLI doubles. The desktop checkboxes below stay open until verified against the client.

- [x] A. `thread_controls_reference_the_right_worker_on_a_pinned_page` pauses and resumes one of two pending workers. Pin the first page, cancel that task, then fetch the next page and poll past the bound. All three controls retain the correct run, task and turn without exposing question text.
- [x] B. The [registry tests](../../src/store/discovery/registry.rs) `availability_is_scoped_to_one_read_and_keeps_unknowns` and `auth_and_quota_are_provider_wide_but_model_rejections_are_local` use synthetic executable metadata and time to cover a missing CLI, unknown defaults, quota reset, authentication and model rejection. `passive_routing_refreshes_grants_without_adding_access` changes a saved grant, checks a fallback CLI, rejects the obsolete path and verifies the selected roster without new grants or provider calls.
- [x] C. In the [continuity suite](../../tests/e2e/continuity.rs), `reassignment_expires_the_old_question_and_keeps_the_completed_sibling` verifies reassignment, stale and mixed request IDs, pause, replay after restart and one attempt for the completed sibling.

To reproduce C, compile [recovery.c](../../tests/fixtures/recovery.c) with `-DP15` as in the desktop fixture. Follow `linked_dialogue` with goal `dialogue-transfer` and the [test team](../../tests/support/common.rs). Enable worker questions and retain Backend as an authorized fallback for Frontend. After `a` completes, stop the Frontend turn for `api_route`. Select Backend with `v1.reassign_task` using the recovery gate version. Read both new IDs from `v1.snapshot`. Only the live, unpaused request accepts the choice below. Use a new key when switching attempts. After restart an explicit replay of that exact accepted request returns its receipt without a second answer.

From the Core root, run the focused checks with the following commands.

```sh
(cd native && cargo test --locked --offline --release --lib discovery::registry::tests)
(cd native && cargo test --locked --offline --release --test e2e -- readiness::continuity:: --test-threads=2)
/usr/bin/python3 -B native/tests/support/test_swift_contract.py
```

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

The [P5 preparation run](../../HANDOFF.md) verified all nine Lead suites and ten original scenarios on the separate P3/P4 working copy, including four thread, four dialogue and two continuity window tests. The UI owner supplied the two-window fixture list and capability matrix in the desktop handoff. Keep the final combined rerun open.

- [ ] On the combined candidate, from the Core root run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p4 "$kit"` and the Rust checks in [shared checks](README.md#shared-checks). Verify the three P4 suites, six earlier Lead suites and ten original scenarios. Confirm D/E/F usage and on-demand diffs remain bound to the correct run. Give [P5](P5-e2e.md) a two-window fixture and capability matrix.
