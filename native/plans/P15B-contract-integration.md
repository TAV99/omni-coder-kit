# P15B · Rust and Swift contract integration

**Complete · 2026-12-14.** Core `e2e2ac6` and OmniKit `166f8ea` matched all ten [P15A scenarios](../P15.md#scenario-observations-for-p15b) in two strict comparisons. Each run passed 39 tests. The [execution record](../P15.md#p15b-adapter-results) identifies the builds, advertised methods and scope.

## Work and verification

- [x] Record the exact Core build, OmniKit revision, OS, advertised methods and supported scenario IDs. Check the [desktop runbook](../DESKTOP.md) and [wire contract](../IPC.md). Use disposable state and offline CLI doubles.
- [x] Run P0–P7 conversation, recovery and delivery contracts. Add P8 typed inputs, P9 card identity, P10 preview and steering, P11 quota, P12 tool grants, P13 graph replacement and P14 memory.
- [x] Compare normalized observations from RustCoreClient and the CLI. Cover reconnect, two windows racing a decision, stale versions and turn IDs, missed events, lost receipts, unknown capabilities and cancellation. Compare outcomes and call counts independent of worker finish order.
- [x] Extend `test-swift-contract.sh` with the matching named tests. Fail on zero matching tests or missing mandatory groups. Report unsupported features and mismatched fields individually. Rerun Rust and Swift tests after fixes.

## Repeat the comparison

Run from `native/` with the separate OmniKit package available. The [runner](../test-swift-contract.sh) prepares and reopens the [delivery fixture](../DESKTOP.md#delivery-fixture) for each pass.

```sh
for pass in 1 2
do
  bash test-swift-contract.sh "${OMNI_KIT:?Set the absolute OmniKit package path}" || exit 1
done
```

Require all ten named comparisons and the two-window test. Keep the stale-base refusal, source restoration and unchanged parent cursor assertions in place. Record any differences against the [expected JSON files](../tests/scenarios/) before using another build for [P15C](P15C-full-application.md).

## Definition of Done

- [x] All supported scenarios have named passing Swift tests with the same observable results as P15A. Require full P0–P14 coverage and zero unexplained differences before P15C.
- [x] Record build identities, scenario results and remaining desktop or live gaps in the shared P15 evidence report. Never count a missing suite as a pass.

[P15A](P15A-core-e2e.md) ← [P15 overview](P15-e2e-testing.md) → [P15C](P15C-full-application.md)
