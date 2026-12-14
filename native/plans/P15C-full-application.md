# P15C · Full macOS application E2E

**Entry gate** — SwiftUI supports P0–P14. [Core scenarios](P15A-core-e2e.md) and [adapter comparisons](P15B-contract-integration.md) pass for the exact builds under test. The desktop agent owns this phase.

## User journey

- [ ] Start the built macOS app against a disposable service. Select a project and reviewed notes. Submit a goal, follow up in Lead chat, answer typed questions and approve the displayed plan.
- [ ] Follow parallel subagents. Simulate quota exhaustion, reassignment, a rejected change and an approved split. Verify retained work, executor identities and history in chat, cards and graph.
- [ ] Deny and approve scoped tool requests in separate planning cases. Exercise pause, cancellation, detach, reconnect, a second window and stale controls. Interrupt the fixture daemon and recover explicitly into one child.
- [ ] Inspect fresh build, tests, reviewer findings, patch and delivery controls. Verify stale base rejection. Review a summary draft, save it explicitly, revoke it and verify project isolation.
- [ ] Verify keyboard navigation, VoiceOver labels, focus recovery and accessible errors. Confirm no unexpected writes, process leaks or network use in the offline run.
- [ ] With explicit live-run authorization, repeat a bounded happy path on signed-in CLIs using a disposable project. Record provider versions and observations separately. Keep quota faults synthetic. No paid API, integration, push or publication.

## SwiftUI agent prompt

> Use the matching built app and Core release. Exercise the complete user journey above. Record scenario IDs, build revisions, observed outcomes and redacted evidence. Separate offline, live and accessibility checks. Report every missing result and assign discrepancies to the owning component. Leave Rust unchanged.

## Definition of Done

- [ ] Publish the combined evidence with explicit pass, failure or pending status. Resolve blockers and rerun affected scenarios before [P16](P16-production-readiness.md). A missing desktop or live check remains open.

[P15B](P15B-contract-integration.md) ← [P15 overview](P15-e2e-testing.md) → [P16](P16-production-readiness.md)
