# Lead P3 · Design review and team assembly implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Make design review, team selection, plan request and plan approval distinct user decisions.

**Architecture** — Read the authoritative design and assembly from the discovery snapshot. Submit exact digests to Core and attach the returned run to the existing plan view. No local preview grants approval.

**Tech stack** — OmniCore typed RPC, SwiftUI, Swift Testing and Rust discovery fixtures.

## Global constraints

Desktop owner with Core contract review. Requires [P1](P1-contract.md) and [P2](P2-discovery.md). Read [discovery](../../LEAD-DISCOVERY.md) and [execution policy](../../LEAD-EXECUTION.md). Paths below use `apps/macos/OmniKit/`. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## Core contract review · 2026-12-17

The desktop baseline is `agy/lead-execution-ui` at `c549c375`. Its OmniKit sources and tests are unchanged at `0e92d057`. Core P3 is committed at `9c64999e` on `codex/lead-readiness`. Record any later changes when testing. Run the [shared checks](README.md#shared-checks) from that checkout with the intended package path. A passing P2 client alone cannot establish P3 support.

- [x] Recheck the [14 design and team pairs](../../tests/lead/design-team.json) and the existing [review and execution cases](../../tests/e2e/discovery.rs). Keep the five P3 RPC methods and existing receipt formats.
- [x] Add [five offline regressions](../../tests/e2e/design_review.rs) for design size and rejection, a cancelled proposal, an obsolete recommendation, shared file grants and concurrent plan requests.
- [x] Compare the preset again when a recommendation returns. The CLI sandbox reproduced an outdated worker model in an apparently successful preview. The revised Core withheld that preview, retained the approved design and accepted a new explicit selection without creating a run.
- [x] Extend the [contract runner](../../DESKTOP.md#lead-contract-coverage) with `--require-p3`. Require both new suites in their own modules and retain P0, D/E/F, both P2 suites and all ten P15 scenarios.
- [x] Verify both new suites on a client containing P3. The [P5 preparation run](../../HANDOFF.md) verified four design cases and two team window cases on the isolated P3/P4 working copy. Desktop walkthroughs remain separate.

### Test inputs for the desktop owner

Use fresh P15 fixtures for window races. The following cases supplement the static JSON examples. Each fixture uses isolated CLI doubles.

| Case | Expected result |
| --- | --- |
| Local edit after a settled chat | The composed goal includes both localized headings and separators. Accept 8,192 UTF-8 bytes, reject 8,193 without spending a key or advancing the revision. Recreating a rejected design requires another decision even for identical text. |
| Replacement during a draft | Set the previous design approach to `slow-discovery` and request a proposal. Wait for the Codex double to launch, cancel and settle before editing again. Replaying the old proposal recovers its receipt only. |
| Preset change during recommendation | Set the Backend model to `slow-discovery` before calling `team_propose` without workers. Save a different model while pending. Expect `failed`, `invalid_proposal`, an approved design and no assembly. Refresh both thread and preset. Offer a new selection without automatic retry. |
| Shared file or changed skill | Include both named owners for a shared file. Show the pinned skills and reviewer read scope. A changed pin blocks start even if the worker names match. |
| Lost start reply | Persist the original key, thread version and assembly digest. Identical requests return one run ID. A competing key cannot link another run. Read the independent plan version from the run gate before submitting approval. |

Run the Rust checks in isolation from the Core root.

```sh
(cd native && cargo test --locked --offline --release --test e2e -- readiness::design_review:: --test-threads=2)
/usr/bin/python3 -B native/tests/support/test_swift_contract.py
```

## 1. Review the shared design

- [ ] Create `Tests/OmniCoreTests/RustDesignReviewTests.swift`. Verify an unanswered group, unfinished chat or stale revision cannot proceed. Exercise rejection, local edit, a second-window decision and a late generated proposal.
- [ ] Add `Sources/OmniCore/IPC/DesignReview.swift` on the P2 client. Implement `v1.design_propose` as a provider turn, `v1.design_edit` as a local revision and `v1.design_decide` with the current version and exact design digest. Read the latest snapshot after receipts. Preserve historical decisions.
- [ ] Add `Sources/OmniUI/Lead/DesignReviewView.swift` to the thread. Present `goal`, `approach` and `acceptance` as editable fields. Show what workers will receive. A new discussion or edit invalidates stale controls. Conceal private alternatives and notes from the shared goal. Show the Core rejection if the composed goal exceeds the byte bound.

## 2. Review the resolved roster

- [ ] Create `Sources/OmniUI/Lead/TeamReviewView.swift` and extend the typed client with `v1.team_propose`. Omitting `workers` requests a quota-consuming recommendation. An explicit nonempty selection resolves locally. Avoid an automatic recommendation after design approval.
- [ ] Reuse `Sources/OmniUI/Welcome/ExecutionPolicySection.swift`. Omit policy by default. Negotiate `v1.execution_report` and both `v1.task_workspaces` and `v1.task_diff` before worktree selection. Preserve the exact policy returned by Core. Keep worker questions off until P4 support. Example explicit selection with an opted-in policy follows.

```json
{"thread":4,"version":3,"key":"select-1","preset":"Pool","test":"test.js","workers":["Backend","Frontend"],"execution_policy":{"max_parallel":2,"worker_context":"task","workspace":"git_worktree"}}
```

- [ ] Show Core's exact shared goal, test, lead, independent reviewer, one to four workers, models, pinned skills, file grants, reviewer read scope, reason and retained or removed fallback coverage. Keep the original Lead provider and model. Changing a grant requires a revised preset and preview. Re-preview after any policy, test or roster change.
- [ ] Cover duplicate or unknown workers, overlapping edits, preset drift, incompatible model and stale digests. Verify the private discussion is absent from the run. Use the combined preview in `Sources/OmniCore/IPC/LeadDesign.swift` only as a local aid where present.

## 3. Hand over once

- [ ] Implement `v1.design_start_plan` with the current thread, version, stable key and **assembly** digest. Its receipt contains a run ID. Never also submit `v1.start`. In `Sources/OmniUI/Shell/WorkspaceModel.swift` attach that ID and retain the thread selection. Show the existing `Sources/OmniUI/Inspector/PlanInspector.swift` with policy and waves.
- [ ] Add `Tests/OmniUITests/RustTeamWindowTests.swift`. Race two starts, drop one receipt, reconnect and reopen the same run. Assert one run link and zero workers before `v1.approve_plan` on the displayed plan version. Reject a late second approval. No design action accepts a candidate.
- [ ] Run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p3 "$kit"` from the Core checkout following [shared checks](README.md#shared-checks). Confirm both new suites, unchanged direct New Run and all ten scenarios. Pass the linked thread and run states to [P4](P4-continuity.md).
