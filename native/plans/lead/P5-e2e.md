# Lead P5 · End-to-end verification plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Demonstrate one continuous journey from a first Lead message through a reviewed candidate on an identified build.

**Architecture** — Use the production IPC service and offline CLI doubles for deterministic failures. Run desktop checks on the exact release pair. Keep signed-in validation and release approval separate.

**Tech stack** — Cargo E2E, Swift Testing, xUnit, Xcode Release, P15 fixtures and macOS accessibility tools.

## Status · 2026-12-17

[P5A passed](../../LEAD-E2E.md#p5a-results) on combined tree `438d2352`, assembled in a disposable clone without a merge. [P5B remains open](../../LEAD-E2E.md#p5b-offline-matrix). L02–L10 passed at the CLI level. L01 needs focus verification. L11 showed a 240 pt width change offscreen. The desktop owner still needs to walk the visible controls, keyboard, VoiceOver and resize on the [frozen pair](../../LEAD-E2E.md#local-handoff-and-cleanup). P5C is live pending.

## Global constraints

Core owner runs P5A via CLI. Desktop owner runs P5B and any separately authorized P5C. Enter after [P0](P0-retry.md) through [P4](P4-continuity.md) on one combined candidate. Preserve [prior P15C evidence](../../P15C.md). Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## Core rehearsal before integration

Run [`bash native/test-lead-journey.sh`](../../test-lead-journey.sh) from the Core checkout on macOS with the [offline prerequisites](READINESS.md). It takes no project path or credentials. It runs one [Rust E2E test](../../tests/e2e/journey.rs) against a release service with an isolated home and the [P15 doubles](../../tests/fixtures/p15.h). A missing test or receipt fails the command. The last line records the Core and fixture SHA-256 values, the private service PID and the stop state. The PID is historical. The service has already stopped. The checkout status records whether local changes existed. Inspect those changes separately before freezing a candidate.

- [x] Exercise the continuous Core path for parts of L01–L05 and L09. Use the [test project and CLI team](../../tests/support/common.rs) with Review granted read access to `test.js`. Start with `p2-brief`, answer the three question types and edit the generated design goal to `dialogue-human lead-journey`. Approve the edited digest. Request a recommendation and then explicitly route Backend to `a.js` and Frontend to `b.js`. Review worker questions, a two-task wave, task context, a 65,536-byte limit and Git worktrees.
- [x] Discard the plan-start response and reconcile with the identical key and payload. Verify a single linked run, no worker before approval, one Backend answer and one Frontend dispatch. Inspect the requested task diff, the usage report and reviewer evidence. The reviewer needs both merged files, their diffs and the unchanged test. Stop at `awaiting_human`. Check the project digest, child processes and fixture directory before emitting evidence.
- [x] Repeat on the combined candidate. Record the new receipt alongside the contract results. Keep the separate failure paths below in the full Rust suite. This rehearsal cannot establish desktop or signed-in results.

| Cases | Complementary offline checks |
| --- | --- |
| L01–L03 | [Cancelled turns and races](../../tests/e2e/readiness.rs), [review and grant changes](../../tests/e2e/design_review.rs) |
| L04–L06 | [Worker handoff](../../tests/e2e/continuity.rs), [parallel questions, quota and replanning](../../tests/e2e/coordination.rs) |
| L07–L09 | [Byte refusal, retry, recovery and stale diffs](../../tests/e2e/execution.rs), [interruption and recovery](../../tests/e2e.rs) |
| L10–L11 | [Thread library, linked runs and sign-in evidence](../../tests/e2e/discovery.rs). Legacy presentation, focus and accessibility remain desktop checks. |

## P5A. Freeze the candidate and run offline contracts

- [x] Create `native/LEAD-E2E.md` when executing this phase. Record both Git revisions, working changes, OS, compiler versions and SHA-256 of each binary. Record the allowed fixture executables and private service PID. Prepare dependencies before taking the environment offline.
- [x] Run the [shared checks](README.md#shared-checks) and the commands below from the combined checkout. Replace the split worktree lookup with `kit="$PWD/apps/macos/OmniKit"` for every Swift command. Use `--require-p4` for the contract run. Require all ten baseline cases and positive execution counts for the new retry, discovery, design, thread, worker and window suites. Fail on missing scenarios, skipped required cases, leaked processes or unexpected writes.

```sh
bash native/test-lead-journey.sh
(cd native && cargo test --locked --offline --release -- --test-threads=2)
(cd native && cargo clippy --locked --offline --release --all-targets --all-features -- -D warnings)
npm test
derived=$(mktemp -d /private/tmp/omni-lead-build.XXXXXXXX)
xcodebuild -project apps/macos/OmniNative.xcodeproj -scheme OmniNative \
  -configuration Release -derivedDataPath "$derived" -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO build
shasum -a 256 native/target/release/omni-core \
  "$derived/Build/Products/Release/OmniNative.app/Contents/MacOS/OmniNative"
```

- [x] Compare the Core hash from the rehearsal, the Swift runner and the final hash command. Resolve any mismatch and rerun the affected checks before giving the desktop owner the exact binary pair.

## P5B. Desktop offline matrix

- [ ] Before launching the visible app, use [P15 fixture guidance](../P15C-full-application.md) and [desktop settings](../../DESKTOP.md). Use a renamed test app, disposable project, isolated preferences, HOME and `OMNI_NATIVE_HOME`. Verify service PID and CLI paths before dispatch. Stop if a real provider could resolve.

Run independent cases when their outcomes are incompatible. Keep one uninterrupted happy path. Mark every row pass, fail, blocked or untested, with the build, observed result and sanitized evidence.

| ID | Action | Expected observation |
| --- | --- | --- |
| L01 | Open project, pick Lead, chat, answer text and multiple choice, cancel a turn | Keyboard focus returns, one response per key, no run or worker |
| L02 | Generate, edit, reject and approve a fresh design in two windows | Prior revision stays visible and stale approval fails |
| L03 | Inspect passive registry, recommend and manually route a mixed CLI team, change a grant | No passive launch, new preview required, exact shared goal and reviewer scope |
| L04 | Enable worker questions and D/E/F, lose the plan-start receipt, reconnect | One thread link, same policy, no worker before explicit plan approval |
| L05 | Approve, run independent tasks, escalate one worker question | Task and executor identified, correct turn resumes once, sibling remains complete |
| L06 | Simulate quota exhaustion and a reviewed replan | Same task card holds replacement attempts, completed work preserved |
| L07 | Trigger byte refusal, deliberate retry and a separately edited new run | Child and gate keep policy, edited draft has no parent, no automatic increase |
| L08 | Cancel, detach and interrupt in separate fixtures, recover from two windows | At most one recovery child, fresh plan gate and eligible checkpoints retained |
| L09 | Inspect per-task diffs, stale base, totals and merged reviewer evidence | Diffs on demand, summary retained on stale base, scoped test visible, project unchanged |
| L10 | Open a second run, search, fork, archive, restore and switch projects | History retained, no cross-project data, no duplicate feed items or reopened stale answers |
| L11 | Run without new capabilities, with rejected sign-in and with long content | Legacy New Run still usable, localized errors, keyboard, focus, VoiceOver and resize usable |

- [ ] Stop at the human candidate decision. Compare project hashes, confirm no live calls, remove only test-owned state and verify no orphaned processes. Keep raw dialogue, diffs and private filesystem paths out of the report. Retest affected rows after any change of source or binary.

## P5C. Optional signed-in check and disposition

- [ ] Without separate authorization, record **live pending**. With authorization, document the approved CLI identities, model choices, maximum runs and quota budget before starting. Use a fresh disposable project and the same verified binaries. Never inject quota, authentication or cancellation failures against real accounts.
- [ ] Run the agreed happy path once within budget, record provider routes, test counts and independent review. Stop at the human decision or the first unexpected error. Do not accept, export, integrate, publish or silently retry.
- [ ] Update [handoff](../../HANDOFF.md) and [roadmap](../../ROADMAP.md) with counts by stage, known gaps and owner. Prior live D/E/F results stay attached to their original builds. Keep [production readiness](../P16-production-readiness.md) a separate decision.
