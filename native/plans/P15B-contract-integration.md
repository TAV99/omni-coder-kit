# P15B · Rust and Swift contract integration

**Goal** — Compare the Swift adapter and the release CLI against the same private service and normalized [P15A matrix](P15A-core-e2e.md#acceptance-and-failure-matrix). Begin with supported features while SwiftUI catches up. Keep unimplemented rows pending.

Use the [P15A observations and command matrix](../P15.md) and the [expected JSON files](../tests/scenarios/) as the Rust baseline. Capture the same fields from Swift. Define each test with the matching scenario ID so failures can be compared across clients.

**Partial · 9/10.** [Current results](../P15.md#p15b-adapter-results) include the strict runner outcome and the remaining two-window issue.

## Work and verification

- [x] Record the exact Core build, OmniKit revision, OS, advertised methods and supported scenario IDs. Check the [desktop runbook](../DESKTOP.md) and [wire contract](../IPC.md). Use disposable state and offline CLI doubles.
- [ ] Run P0–P7 conversation, recovery and delivery contracts. Add P8 typed inputs, P9 card identity, P10 preview and steering, P11 quota, P12 tool grants, P13 graph replacement and P14 memory as each lands.
- [ ] Compare normalized observations from RustCoreClient and the CLI. Cover reconnect, two windows racing a decision, stale versions and turn IDs, missed events, lost receipts, unknown capabilities and cancellation. Compare outcomes and call counts independent of worker finish order.
- [x] Extend `test-swift-contract.sh` with the matching named tests. Fail on zero matching tests or missing mandatory groups. Report unsupported features and mismatched fields individually. Rerun Rust and Swift tests after fixes.

From native/ with the separate package available, run the following command.

```sh
bash test-swift-contract.sh "${OMNI_KIT:?Set the absolute OmniKit package path}"
```

## SwiftUI agent prompt

Continue from OmniKit `53caf08`. Keep the changes in the desktop worktree. Use the current [Rust runner](../test-swift-contract.sh) and [delivery fixture](../DESKTOP.md#delivery-fixture). Do not add a production test hook, edit Rust or access the delivery database directly.

1. Replace the disabled `RustContractTests.Scenarios.delivery()` stub with a real async test. Use the same suite condition as the other scenarios. Require the two delivery variables when the contract suite runs. Connect RustCoreClient to the supplied state directory and verify the PID. Read run 1, its snapshot, all events through that cursor, changes and the ready ship state. Check the manifest digest against the local verified PR receipt. Read shipDraft and githubStatus twice and confirm stable results. No remote action is required.
2. Save the bytes of the supplied index file and restore them on every exit. Change only this disposable file. Require stale ship state, disabled export and refused draft, export and candidate selection. Compare the six measured fields against [delivery.json](../tests/scenarios/delivery.json) using the same exact-key helper. Derive builds and receipts from `build_passed` and `github_verified`, files from the manifest, published from the original draft and state from the stale read. Rust owns setup, TypeScript compilation, the synthetic receipt and cleanup.
3. Add a failing assertion in `RustWindowScenarios.swift` after window A recovers the parent. Window B must stay on the parent and show `recovered`, the correct `recoveredId` and no available recovery action after refresh. Opening that child must leave exactly two runs. In the desktop adapter, update the early-return path of `RustSession.refresh()` for interrupted sessions. Recheck recovery status even when the parent cursor is unchanged. Preserve the generation guard and emit updated desktop state when recovery changes. Keep preview updates and avoid automatic selection or mutation.
4. Run the strict runner twice. Report the Core hash, OmniKit revision, all ten named results, window assertions and any failures. Run Swift package checks and repository tests before requesting a commit. Leave P15C pending until comparison succeeds.

## Definition of Done

- [ ] All supported scenarios have named passing Swift tests with the same observable results as P15A. Require full P0–P14 coverage and zero unexplained differences before P15C.
- [x] Record build identities, scenario results and remaining desktop or live gaps in the shared P15 evidence report. Never count a missing suite as a pass.

[P15A](P15A-core-e2e.md) ← [P15 overview](P15-e2e-testing.md) → [P15C](P15C-full-application.md)
