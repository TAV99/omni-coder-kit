# I4D · Reconciled offline evidence

## Selected pair

Use the local copy under `native/target/i4c-c6c65dff` for [I5 preparation](I5-live.md). The build on macOS 26.6.2 arm64 belongs to merge `c6c65dff61cd1feb171efe91ddca6b405b12ca13`, tree `563fff1b7965c7be693ae873ebbf6fbcd83a7421`. It combines the Core writer lock change `2136c921` and exact desktop input limits `9ed88fad`. Commit `e5129947` changed only the [desktop report](../../../apps/macos/HANDOFF.md). The [previous pair and results](I4C-handoff.md) still refer to `364700c6`.

| Item | SHA-256 |
| --- | --- |
| Manifest covering 13 files | `db7b64f2be9e2a6708b4eaf7542e0a1fc17e4f8ac1965c4b98f99d98121c86db` |
| Release Core | `3597904d3d91de7cb1c7de8bf670c92392015ce8b7e3115f802d5b79b19621f8` |
| Release desktop executable | `3f0375156ce71f735b01d5f530f4e8ba74e4c0f7f5e5fabe56051ec3c32414bc` |
| Reviewed offline CLI double | `42362165074237573838290980edaf8f0a2c259af0f3281920f16391aa6a9a25` |
| [OmniKit package](INTEGRATION-READINESS.md#draft-check-separate-from-acceptance) | `43eca40ed1734dad519a8bb1c5a44b81b2fd7377ada13fbe33479fc5b06b28a7` |
| Readiness inputs | `a8a153a9c9acb085130280eab340ad85ed4f1e985dd10f62849d758a439641e3` |

The desktop copy uses `dev.omni.native.i4cc6c65dff` and was built with distribution signing disabled. The package is ignored local output. Preserve it through review. Stop on a missing file or digest mismatch. A rebuild requires its own recorded identity.

## Evidence reconciled on 2026-12-18

The desktop owner ran the checks sequentially. I4D compared the original exit summary, test logs and the five unmodified JSON reports with the merge, recomputed the readiness fingerprint and checked the Core digest against both local copies. Only the sanitized reports are retained here. The [runner](../../scripts/integration_readiness.py) always emits a conservative blocker list, including the original desktop placeholder. Read desktop coverage separately. No P16 pin changed.

| Check | Observed on this pair |
| --- | --- |
| Rust | Formatting, strict Clippy and the fork regression passed. The two-thread release run passed 341 tests including 124 E2E with eight ignored. |
| Swift | Strict build passed. Standalone Swift Testing reported 335 tests across three targets. Its log also lists 81 skips for fixture-dependent tests. The separate contract gate passed 89 tests including P15B 10/10, I3 8/8 and I4B 6/6. Counts overlap. |
| Support | 28 Python tests passed. Normal Node run passed 3,425 with 12 skipped. |
| [Stress](../../evidence/i4d/stress.json) | Seven recovery cases passed three rounds, including both previously intermittent W7 cases. |
| [Storage](../../evidence/i4d/storage.json) | Migration, backup and rollback passed. Eight private bodies totaling 1,761,360 bytes survived restore, including pending and rejected work. Replay made no calls. |
| [Profiles](../../evidence/i4d/profiles.json) | Unicode search hit p95 was 12.172 ms at 5,000 steps and 49.677 ms at 20,000. |
| [Soak](../../evidence/i4d/soak.json) | 600.04 seconds, ten human reviews reached, 200 cancellations, 1,380 events, 0.472 ms health p95, zero timeouts and no findings. |
| [Candidate](../../evidence/i4d/candidate.json) | 12 P15 checks passed. No leaked children, sockets or timeouts. The historical P16 hash differs. Distribution remains blocked. |

I4D independently verified the manifest before and after repeating the package's offline check. Three cases reached `awaiting_human` and the denied read returned `worker_tool_denied`. Each original project stayed unchanged and each service stopped. Reproduce from the repository root after comparing the manifest digest with the table.

```sh
cd native/target/i4c-c6c65dff
shasum -a 256 SHA256SUMS
shasum -a 256 -c SHA256SUMS && /usr/bin/python3 -I -B check.py
shasum -a 256 -c SHA256SUMS
```

## Desktop scope and next decision

The earlier walkthrough covered all four desktop cases, two windows and project switching. On the selected pair the desktop owner repeated the pages case. The plan displayed “9.622 byte”. After SIGTERM, the same home reopened immediately, the app reconnected, one retry produced one child with six calls and three pins, and both tasks reported compaction at human review. The other three cases on this pair have CLI coverage only. Resizing and the empty selection wording remain desktop follow-ups. The owner deferred Tab, Shift-Tab and VoiceOver until after release. No accessibility pass is claimed.

I4D closes evidence reconciliation. [I5A](I5-live.md) is offline only. I5B needs separate written scope. The merge rehearsal against `3.2.0` at `7d4ded53` still lists the [same five conflicts](INTEGRATION-MERGE.md). I6 and [P16](../P16-production-readiness.md) remain open.
