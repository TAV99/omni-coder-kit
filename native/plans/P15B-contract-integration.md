# P15B · Rust and Swift contract integration

**Goal** — Compare the Swift adapter and the release CLI against the same private service and normalized [P15A matrix](P15A-core-e2e.md#acceptance-and-failure-matrix). Begin with supported features while SwiftUI catches up. Keep unimplemented rows pending.

## Work and verification

- [ ] Record the exact Core build, OmniKit revision, OS, advertised methods and supported scenario IDs. Check the [desktop runbook](../DESKTOP.md) and [wire contract](../IPC.md). Use disposable state and offline CLI doubles.
- [ ] Run P0–P7 conversation, recovery and delivery contracts. Add P8 typed inputs, P9 card identity, P10 preview and steering, P11 quota, P12 tool grants, P13 graph replacement and P14 memory as each lands.
- [ ] Compare normalized observations from RustCoreClient and the CLI. Cover reconnect, two windows racing a decision, stale versions and turn IDs, missed events, lost receipts, unknown capabilities and cancellation. Compare outcomes and call counts independent of worker finish order.
- [ ] Extend `test-swift-contract.sh` with the matching named tests. Fail on zero matching tests or missing mandatory groups. Report unsupported features and mismatched fields individually. Rerun Rust and Swift tests after fixes.

From native/ with the separate package available, run the following command.

```sh
bash test-swift-contract.sh "${OMNI_KIT:?Set the absolute OmniKit package path}"
```

## SwiftUI agent prompt

> Work only in the OmniKit test target. Extend RustContractTests and RustWindowTests with the shared scenario IDs and normalized assertions. Use RustCoreClient over the real private fixture socket. Simulate window detach, two-window conflicts, stale turns, restored history and failed delivery. Check composer state, accessible control labels and child selection without launching a GUI. Report desktop-only failures separately. Do not add production test hooks or change Rust.

## Definition of Done

- [ ] All supported scenarios have named passing Swift tests with the same observable results as P15A. Require full P0–P14 coverage and zero unexplained differences before P15C.
- [ ] Record build identities, scenario results and remaining desktop or live gaps in the shared P15 evidence report. Never count a missing suite as a pass.

[P15A](P15A-core-e2e.md) ← [P15 overview](P15-e2e-testing.md) → [P15C](P15C-full-application.md)
