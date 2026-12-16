# Lead P5 · End-to-end verification plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Demonstrate one continuous journey from a first Lead message through a reviewed candidate on an identified build.

**Architecture** — Use the production IPC service and offline CLI doubles for deterministic failures. Run desktop checks on the exact release pair. Keep signed-in validation and release approval separate.

**Tech stack** — Cargo E2E, Swift Testing, xUnit, Xcode Release, P15 fixtures and macOS accessibility tools.

## Global constraints

Core owner runs P5A via CLI. Desktop owner runs P5B and any separately authorized P5C. Enter after [P0](P0-retry.md) through [P4](P4-continuity.md) on one combined candidate. Preserve [prior P15C evidence](../../P15C.md). Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## P5A. Freeze the candidate and run offline contracts

- [ ] Create `native/LEAD-E2E.md` when executing this phase. Record both Git revisions, working changes, OS, compiler versions and SHA-256 of each binary. Record the allowed fixture executables and private service PID. Prepare dependencies before taking the environment offline.
- [ ] Run the [shared checks](README.md#shared-checks) plus the commands below from the combined checkout. Require all ten baseline cases and positive execution counts for the new retry, discovery, design, thread, worker and window suites. Fail on missing scenarios, skipped required cases, leaked processes or unexpected writes.

```sh
(cd native && cargo test --locked --offline --release)
(cd native && cargo clippy --locked --offline --release --all-targets -- -D warnings)
npm test
derived=$(mktemp -d /private/tmp/omni-lead-build.XXXXXXXX)
xcodebuild -project apps/macos/OmniNative.xcodeproj -scheme OmniNative \
  -configuration Release -derivedDataPath "$derived" -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO build
shasum -a 256 native/target/release/omni-core \
  "$derived/Build/Products/Release/OmniNative.app/Contents/MacOS/OmniNative"
```

- [ ] Give the desktop owner the exact binary pair. Use [P15 fixture guidance](../P15C-full-application.md) and [desktop settings](../../DESKTOP.md). Use a renamed test app, disposable project, isolated preferences, HOME and `OMNI_NATIVE_HOME`. Verify service PID and CLI paths before dispatch. Stop if a real provider could resolve.

## P5B. Desktop offline matrix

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
