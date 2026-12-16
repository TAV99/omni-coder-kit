# Lead P2 · Discovery chat implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Let a user clarify a goal with one CLI Lead before selecting a team, a test or a run.

**Architecture** — Add a project-bound discovery session beside the active run session. Use the existing typed question controls and composer with a distinct pre-run destination. Core owns pending state and receipts.

**Tech stack** — Swift, SwiftUI, Swift Testing, OmniCore RPC and P15 fixtures.

## Global constraints

Desktop owner after [P0](P0-retry.md) with [P1](P1-contract.md) fixtures. Use the [discovery wire contract](../../LEAD-DISCOVERY.md). Paths below are relative to `apps/macos/OmniKit/`. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## Next work after the P0 review · 2026-12-16

Start with desktop `3b47c51c` and Core `codex/lead-readiness` at `7c2129a3`. Use the desktop agent's own checkout. The P0 fix and the six D/E/F tests are already in that desktop revision. Run the contract script from the readiness checkout with the absolute desktop package path. A default invocation there exercises an older bundled client.

| Order | Owner and deliverable | Evidence before proceeding |
| --- | --- | --- |
| 1 | Desktop builds the five discovery calls and typed models in section 1. | Decode the [20 discovery pairs](../../tests/lead/discovery.json). Check a fresh Core with no preset, worker or test selection. Make ordinary New Run usable when discovery is absent. |
| 2 | Desktop builds session state before connecting the composer. | In `RustDiscoveryTests`, settle the same version after a pending response. Drop one reply after acceptance and retry manually with the original payload. Count exactly one Lead launch. Include 8,192 and 8,193 UTF-8 bytes. |
| 3 | Desktop connects the project picker, one Lead composer and question controls. | In `RustDiscoveryWindowTests`, answer from competing windows, reconnect, cancel, change project and reject late results. Verify no run creation or worker calls. Check the P0 retry pane and keyboard shortcuts during the first desktop walkthrough. |
| 4 | Core owner checks the supplied desktop revision against the same Rust build. | Run the [shared checks](README.md#shared-checks) on that pair. Report both P2 suites by name, all ten historical scenarios and the P0 and D/E/F suites. Keep P3 disabled until the thread is settled and all questions are resolved. |

The [sandbox](READINESS.md#f--open-a-disposable-cli-sandbox) offers an independent CLI example via `./native/dev-sandbox.sh discovery`. Discover its thread and version from the printed JSON. Use fresh fixtures for automated tests. The [P3 handoff](P3-design-team.md) carries project identity, thread ID and the current server version. It must never submit a run from a chat send.

### Core work in parallel

- [ ] Extend the [xUnit checker](../../tests/support/swift_contract.py) and its tests to recognize `OmniCoreTests.RustDiscoveryTests` and `OmniUITests.RustDiscoveryWindowTests` in their respective modules. Test missing, filtered, skipped and failing cases. Keep older kits usable and require both suites explicitly for P2 sign-off.
- [ ] Recheck the discovery samples and the [readiness races](../../tests/e2e/readiness.rs) on the pinned Core before changing any RPC. Reproduce any mismatch first. Preserve the ten original scenario files.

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
- [ ] From the combined root run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh` with the intended kit per [shared checks](README.md#shared-checks). Confirm both suites executed. Verify keyboard-only interaction and that no private text reaches logs. Pass the latest settled thread to [P3](P3-design-team.md).
