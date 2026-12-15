# P15C · Full macOS application E2E

**2026-12-15 · Partial offline coverage.** [Reconciled results](../P15C.md) include two bounded live successes on the baseline and the LF2 follow-up. The checklist below requires confirmation on the integrated app. The [current UI handoff](../SWIFTUI-INTEGRATION.md) supersedes the original entry prompt.

## User journey

- [ ] Start the built macOS app against a disposable service. Select a project and reviewed notes. Submit a goal, follow up in Lead chat, answer typed questions and approve the displayed plan.
- [ ] Follow parallel subagents. Simulate quota exhaustion, reassignment, a rejected change and an approved split. Verify retained work, executor identities and history in chat, cards and graph.
- [ ] Deny and approve scoped tool requests in separate planning cases. Exercise pause, cancellation, detach, reconnect, a second window and stale controls. Interrupt the fixture daemon and recover explicitly into one child.
- [ ] Inspect fresh build, tests, reviewer findings, patch and delivery controls. Verify stale base rejection. Review a summary draft, save it explicitly, revoke it and verify project isolation.
- [ ] Verify keyboard navigation, VoiceOver labels, focus recovery and accessible errors. Confirm no unexpected writes, process leaks or network use in the offline run.

## Live verification · separate authorization required

- [x] The UI owner recorded two bounded happy paths on signed-in CLIs using a disposable project. [Versions, results and exclusions](../P15C.md#live-cli-evidence) apply to the earlier build. Keep quota faults synthetic. No further live action without explicit authorization.

## SwiftUI agent prompt

> Run **P15C offline only** in the desktop worktree. Use the built OmniNative Release app, release Core and [shared observations](../P15.md#scenario-observations-for-p15b). Check the revisions and hashes. If the implementation changed, repeat the relevant P15A and P15B checks first.
>
> Prepare disposable projects, a private HOME and service state, and verified CLI doubles following the [Rust harness](../tests/support/mod.rs) and [fixture scenarios](../tests/e2e.rs). Stop before dispatch if an executable could resolve to a real provider. Give the app and daemon the same `OMNI_NATIVE_HOME`. Launch with `OMNI_NATIVE_PROJECT` and `OMNI_NATIVE_PRESET` or attach with `OMNI_NATIVE_RUN_ID`. Verify the app uses the intended daemon and run. The default preview uses mock data. The [contract runner](../DESKTOP.md#delivery-fixture) removes its temporary services when it exits.
>
> Exercise the [user journey](#user-journey) through visible controls. Use separate fixture runs as needed. Keep Rust and production data unchanged. Keep the run offline. Do not call paid APIs, integrate changes, contact GitHub, commit, push or publish.
>
> Return a redacted report with build identities, scenario IDs, actions, expected and observed results, evidence and cleanup checks. Mark each case passed, failed, blocked or untested. Include keyboard, VoiceOver and focus results separately. Provide reproduction steps and the responsible component for each issue. Leave live verification and P16 open.

## Definition of Done

- [ ] Publish the combined evidence with explicit pass, failure or pending status. Resolve blockers and rerun affected scenarios before [P16](P16-production-readiness.md). A missing desktop or live check remains open.

[P15B](P15B-contract-integration.md) ← [P15 overview](P15-e2e-testing.md) → [P16](P16-production-readiness.md)
