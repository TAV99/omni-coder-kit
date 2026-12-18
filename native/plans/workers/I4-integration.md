# I4 · Integrated worker acceptance

## I4A · Frozen inputs

The local merge `7287d51d288064cd4de7d65d43d5f02b3adf3855` on `codex/worker-i4-integration` has two parents. Its `apps/` tree matches desktop I3 `a4ff9c06` and its `native/` tree matches readiness `72588eaf`. Both parents descend from I2 `251c5231`. The OmniKit fingerprint from the [I3 check](INTEGRATION-READINESS.md#draft-check-separate-from-acceptance) was reproduced before adding I4B tests. The separate I4C desktop changes are outside this pair.

| Local build on macOS arm64 | SHA-256 |
| --- | --- |
| Release omni-core | `49ad7e02c34913491a79c72d76a6c07dee0c3b6239638b2fe6ee8f613db2d7ae` |
| Release OmniNative executable, distribution signing disabled | `f13ec3c8e38b61a07750366e6ed54345c8c483285cdcc7c3322d6163eeeb8ac3` |
| Pre-W7 rollback fixture from `7d4ded53` | `5e8ac86fd3b581258753b796da1978c1dd39498f346ae0dcaee1c94f90d4a08c` |

Execute the [offline runbook](INTEGRATION-READINESS.md) with fresh service homes. The reports below belong to this integration build. The earlier rehearsal remains in its original directory. Core checks the source revision and fingerprint before and after each mode. The I4B Swift tests and the later result validator are outside the frozen I4A results. The automated blocker list is the conservative default of that runner. Desktop acceptance still requires a separate session with a human.

| Check | Observation |
| --- | --- |
| Swift contract | `--require-i3` passed 83 distinct tests, ten P15B scenarios, nine Lead suites and eight policy responses. |
| Branch rehearsal | `git merge-tree --write-tree --name-only 7287d51d 7d4ded53` still reports the [same five files](INTEGRATION-MERGE.md). The six sign-in regression checks passed on I4. The target branch was left untouched. |
| Rust | Formatting and release Clippy with warnings denied passed. The release test suite passed 340 tests, including 124 E2E. Eight opt-in tests were excluded from that count. |
| Node | Each input worktree passed normal and loaded runs with 3,425 passes and 12 skips each. Two watchdog cases failed under concurrent load on the first readiness run. Both passed in isolation and the complete loaded rerun passed without timeout changes. |
| [Stress](../../evidence/i4/stress.json) | Three rounds of seven recovery checks passed. The intermittent corrupt-receipt case from the pre-merge run passed all three rounds and the regular E2E suite. |
| [Storage](../../evidence/i4/storage.json) | Eight W7 bodies totaling 1,761,360 bytes survived restart and restore. Pending and rejected work remained available. Replay launched no worker. |
| [Profiles](../../evidence/i4/profiles.json) | Unicode search hit p95 was 12.614 ms for 5,000 steps and 54.493 ms for 20,000. These are local samples with concurrent verification work. |
| [Soak](../../evidence/i4/soak.json) | Over 600.05 seconds one daemon handled 10 runs to human review and 200 cancellations, with 1,380 events and zero timeouts or findings. Health p95 was 0.852 ms across 200 probes. |
| [Candidate](../../evidence/i4/candidate.json) | All 12 P15 checks passed with zero timeouts, remaining sockets or leaked children. The historical P16 hash differs. Distribution remains blocked. |

## I4B · Desktop client through human review

Run from the repository root with the reviewed offline dependencies. The contract runner provides a temporary release Core, disposable state and the existing P15 provider doubles. The six [execution cases](../../../apps/macos/OmniKit/Tests/OmniCoreTests/RustWorkerExecutionTests.swift) use the production OmniCore client. They never open SwiftUI or apply the candidate to a user project.

```sh
export CARGO_NET_OFFLINE=true
(cd apps/macos/OmniKit && swift build --build-tests -Xswiftc -warnings-as-errors && swift test --skip-build)
bash native/test-swift-contract.sh --require-i4b apps/macos/OmniKit
/usr/bin/python3 -B -m unittest discover -s native/tests/support -p 'test_*.py'
```

The focused runner passed 89 distinct tests, including all six execution scenarios and all I3 requirements. The Python support suite passed 28 tests, including negative checks for missing and skipped I4B cases and incomplete I3 evidence. The strict Swift build passed. A plain Swift test run skips the Rust suites by design.

For additional coverage, a temporary copy of the runner used the strict build, kept quota separate and removed the positive suite filter. Four existing window tests failed in the first concurrent run during profiling. The failures were in window commands, recovery, conversation and continuity. The identical repeat after profiling passed 332 distinct tests including the dynamic map regression, with the same Core SHA-256. The timing sensitivity remains open. Do not count the two runs as independent coverage.

| Scenario | Expected evidence |
| --- | --- |
| W4 isolated edits | Both tasks reach merged review with distinct isolation digests and on-demand diffs. The project stays unchanged. |
| W5 two plan sessions | A second session cannot approve the same gate. One plan approval, one run and four calls per task reach human review. |
| Team assembly | Switching only artifact storage invalidates the previous approval input. A stale session and the old digest paired with a current version both fail before any run is linked. |
| W5 denied read | Core returns `worker_tool_denied` and never publishes a proposal or retries the rejected operation. |
| W6 compaction | A baseline determines the smaller byte limit using the AGY transport. Each task still receives six calls. The report accounts for removed bytes once. |
| W7 private storage | Two source files over 200 KiB each yield four bounded receipts. Restart preserves the receipts and candidate digest at `awaiting_human`. |

A separate [RPC regression](../../../apps/macos/OmniKit/Tests/OmniCoreTests/WorkerPolicyTests.swift) checks distinct dynamic dictionary keys for limits, CLI pins and file paths. No wire format change was needed. The first discovery test normalized `/private/tmp` to the `/tmp` alias with Foundation. Using the original canonical fixture path fixed the test.

## Remaining checks

The [I4C handoff](I4C-handoff.md) records the desktop fixes and I4B repeat at `364700c6`. The desktop owner still needs to check that exact pair. Verify the policy editor, review screen, refusals, receipts, keyboard, VoiceOver, reconnect and two visible windows on the actual app. Record executable hashes for that build. Keep live provider qualification, target reconciliation, P16 pin review, signing, notarization and release approval separate.
