# Lead P2 · Discovery chat implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Let a user clarify a goal with one CLI Lead before selecting a team, a test or a run.

**Architecture** — Add a project-bound discovery session beside the active run session. Use the existing typed question controls and composer with a distinct pre-run destination. Core owns pending state and receipts.

**Tech stack** — Swift, SwiftUI, Swift Testing, OmniCore RPC and P15 fixtures.

## Global constraints

Desktop owner after [P0](P0-retry.md) with [P1](P1-contract.md) fixtures. Use the [discovery wire contract](../../LEAD-DISCOVERY.md). Paths below are relative to `apps/macos/OmniKit/`. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## Next work after the P0 review · 2026-12-16

The P0 baseline is desktop `3b47c51c` and Core `7c2129a3`. Use the current `codex/lead-readiness` runner for P2. Use the desktop agent's own checkout. The P0 fix and the six D/E/F tests are already in that desktop revision. Run the contract script from the readiness checkout with the absolute desktop package path. A default invocation there exercises an older bundled client.

| Order | Owner and deliverable | Evidence before proceeding |
| --- | --- | --- |
| 1 | Desktop builds the five discovery calls and typed models in section 1. | Decode the [20 discovery pairs](../../tests/lead/discovery.json). Check a fresh Core with no preset, worker or test selection. Make ordinary New Run usable when discovery is absent. |
| 2 | Desktop builds session state before connecting the composer. | In `RustDiscoveryTests`, settle the same version after a pending response. Drop one reply after acceptance and retry manually with the original payload. Count exactly one Lead launch. Include 8,192 and 8,193 UTF-8 bytes. |
| 3 | Desktop connects the project picker, one Lead composer and question controls. | In `RustDiscoveryWindowTests`, answer from competing windows, reconnect, cancel, change project and reject late results. Verify no run creation or worker calls. Check the P0 retry pane and keyboard shortcuts during the first desktop walkthrough. |
| 4 | Core owner checks the supplied desktop revision against the same Rust build. | Run the [shared checks](README.md#shared-checks) on that pair. Report both P2 suites by name, all ten historical scenarios and the P0 and D/E/F suites. Keep P3 disabled until the thread is settled and all questions are resolved. |

The [sandbox](READINESS.md#f--open-a-disposable-cli-sandbox) offers an independent CLI example via `./native/dev-sandbox.sh discovery`. Discover its thread and version from the printed JSON. Use fresh fixtures for automated tests. The [P3 handoff](P3-design-team.md) carries project identity, thread ID and the current server version. It must never submit a run from a chat send.

### Core work in parallel

- [x] Extend the [xUnit checker](../../tests/support/swift_contract.py) and its tests to recognize `OmniCoreTests.RustDiscoveryTests` and `OmniUITests.RustDiscoveryWindowTests` in their respective modules. Test missing, filtered, skipped and failing cases. Keep older kits usable and require both suites explicitly for P2 sign-off.
- [x] Recheck the discovery samples and the [readiness races](../../tests/e2e/readiness.rs) on the pinned Core before changing any RPC. Reproduce any mismatch first. Preserve the ten original scenario files.

### Core verification · 2026-12-16

On `codex/lead-readiness` based on `7cf9eb8d`, the initial offline selection passed 39 Rust tests including the discovery samples and readiness races. Two new [regressions](../../tests/e2e/readiness.rs) cover failed answers and invalidation of a reviewed design. The full release suite passed 255 tests with six opt-in checks ignored. Formatting, Clippy with warnings denied and all 12 Python checker tests passed. No production RPC, sample pair or historical scenario changed.

With desktop `3b47c51c`, a quota reset test timed out during a concurrent Rust run. Both isolated reruns passed all 52 old tests and all ten scenarios. The strict runner then correctly rejected that kit for missing both P2 suites. The first P2 desktop snapshot also failed a cancellation assertion when the turn was cancelled before the CLI launched. The next desktop snapshot waited for the launch and passed both discovery suites. The quota test still timed out on both snapshots under concurrent fixture load. Its worker ran past the four-second deadline without reporting a wait. The runner now executes the two quota cases separately and includes their results in the same mandatory validation.

### Desktop contract evidence · 2026-12-16

An isolated copy of `agy/lead-execution-ui` at `3b47c51c` plus 14 working files passed `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p2 "$kit"` twice with the release service. Both runs matched 10/10 scenarios across 62 passing tests. Separately, `swift test --skip-build` without the contract environment reported 216 passes and 54 skips. These totals overlap. SHA-256 prefixes identify the service (`02abe990cac3`), `RustDiscoveryTests.swift` (`811b2812f541`) and `RustDiscoveryWindowTests.swift` (`a4af117550f9`). The final P2 desktop commit `c549c375` matched those sources and tests. With Core `6651d70c`, the same command passed all 62 tests and matched ten scenarios. The desktop owner still needs to inspect keyboard behavior, focus, privacy and the retry pane in the app.

| Coverage | Passing cases | Observed behavior |
| --- | ---: | --- |
| P15B and prior contracts | 39 | All ten original scenarios including delivery. Both quota tests ran separately. |
| RustRetryPolicyTests and RustExecutionTests | 7 + 6 | Existing P0 and D/E/F coverage retained. |
| RustDiscoveryTests | 6 | All 20 pairs, zero-call startup, capability fallback, same-version settlement, paging, typed answers, explicit receipt recovery, UTF-8 limits, cancellation, failure and interruption. |
| RustDiscoveryWindowTests | 4 | Stale competing answer, lost receipt, cancel and reconnect with draft, project replacement and late results. No run or worker launched. |

### Offline discovery fixture for the desktop owner

Use a fresh P15 fixture with the Codex double. The [fixture](../../tests/fixtures/p15.h) logs process counts under `.codex`, `.claude` and `.gemini` (AGY).

1. Send `p2-brief` to a new thread. At version 1 require text `goal` and one `target` choice (`mac` recommended or `web`). Optional `extras` accepts `docs`, `tests` and custom text. Two targets must fail without a version change or a CLI call.
2. With a valid target, set `goal` to `p2-quota` and then `p2-auth` in separate requests. Expect `quota` at version 2 and `auth_required` at version 3. Questions persist across restart. Recover an uncertain receipt with the exact original key and payload. Each intentional new answer needs a fresh key and the latest version.
3. Answer with `sum` and a valid target. Expect settled version 4 with no open questions, four Lead calls, zero workers and an empty run history. Replaying the exact request must spend no call even if the journal reordered choices.
4. Only a separate design request at the latest version produces an unapproved proposal. Reopening discussion clears a prior design and team immediately. Cancelling that turn and restarting cannot revive old approvals or start a run.

## 1. Decode the real thread

- [ ] Create `Tests/OmniCoreTests/RustDiscoveryTests.swift`. Start a P15 fixture without selecting a team. Assert open returns version zero and listing, reading and opening spend no CLI calls. Add a missing-method fixture and require the ordinary New Run flow to remain available.
- [ ] Create `Sources/OmniCore/IPC/Discovery.swift` beside `RustCoreClient.swift`. Use its typed `call` method for `v1.discovery_open`, `v1.discovery_list`, `v1.discovery_read`, `v1.discovery_send` and `v1.discovery_cancel`. Gate each operation on the corresponding method. Decode nullable output, `next_before`, questions, state and `run_id`. Keep IDs as integers and preserve unknown states as read-only.
- [ ] Check the on-wire parameter fixtures below, substituting actual IDs. A normal message and an answer are separate requests. Cancel uses the pending version alone with the thread ID.

```json
[
  {"thread":4,"version":0,"key":"send-1","text":"Support email sign-in."},
  {"thread":4,"version":1,"key":"answer-1","answers":[{"id":"methods","selected":["email"]}]},
  {"thread":4,"version":2}
]
```

## 2. Own the conversation before a run

- [ ] Create `Sources/OmniCore/IPC/DiscoverySession.swift`. Track project identity, thread, last read version, draft and exact outstanding parameters. Read earlier pages with `before` and `limit` of 1–10. Deduplicate by version. Poll a pending version through settlement even when its number stays the same.
- [ ] On an uncertain send, preserve the key and payload, block a conflicting send and read again. Offer explicit receipt recovery only with the original request. On a stale version refresh without resubmitting. On cancellation re-read. An interrupted turn stays interrupted. Ignore late replies for a different project or thread.
- [ ] Connect `Sources/OmniUI/Shell/WorkspaceModel.swift` and `Sources/OmniUI/Welcome/WelcomeView.swift` to a project and CLI Lead picker. Add `Sources/OmniUI/Lead/DiscoveryView.swift`. Adapt `Sources/OmniUI/Run/LeadComposer.swift` and `Sources/OmniUI/Lead/QuestionViews.swift` to show one input destination, preserve multiline drafts and enforce 8192 UTF-8 bytes. Keep the existing run conversation usable.
- [ ] Identify CLI-consuming sends and answers. Render required, optional, single, multiple and text inputs according to [P8](../../P8.md). Failed answers leave the group available. Give pending, quota, sign-in, cancellation and interruption localized labels and focus recovery.

## 3. Exit checks

- [ ] Add `Tests/OmniUITests/RustDiscoveryWindowTests.swift` using the real client. Cover two windows, stale answers, a lost receipt, project replacement, restart and a cancelled turn. Assert one provider call per accepted send, no worker calls and no new run.
- [ ] From the combined root run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p2 "$kit"` with the intended kit per [shared checks](README.md#shared-checks). Confirm both suites executed. Verify keyboard-only interaction and that no private text reaches logs. Pass the latest settled thread to [P3](P3-design-team.md).
