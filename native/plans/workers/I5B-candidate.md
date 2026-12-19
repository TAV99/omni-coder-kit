# I5B · Candidate package for review

**Selected for I5B preparation; live trial not approved.** On 2026-12-19 the owner had the repository preflight repinned to this package. This package replaces the [I4D pair](I4D-evidence.md) as the proposed build for an [I5B trial](I5-live.md#i5b--authorization-required), because only this build carries the [run budget](../../LEAD-EXECUTION.md#run-budget) that a zero-retry trial needs. The I4D package, its I5A receipt and its evidence stay unchanged. This document approves no live version check, login, request, model, account route, budget or spend.

## Current package · rebuilt from `c9968f21`

After the two failed trials, Core gained [redacted CLI exit evidence](../../IPC.md) (`73ad3196`), and the package was rebuilt from a clean checkout of `codex/worker-i4-integration` at `c9968f21b2d403a19bcd856d34a484240f650959`. The [preflight](../../../scripts/core-reliability/i5_preflight.py) now pins this package. The `7dcccc2d` package below and its evidence are kept unchanged for the trial record.

| Item | SHA-256 |
| --- | --- |
| Manifest covering 14 files (`native/target/i5b-c9968f21`) | `6ce93fefb260bcefb36e84c1e01b8ef7f91c05cefb83798eee25e1a3d35755f5` |
| Release Core | `62985616d4bca813498d2390880915d41f1ffbedca2c00ab6e3b40a44ef9441a` |
| Release desktop executable (`dev.omni.native.i5bc9968f21`, unsigned) | `4f5497f111d2cfc01c591306b4b459eff329de85be8a864dd552eef93bf2d5cb` |
| Offline CLI double, check, prepare, team and policies | Byte-identical to the `7dcccc2d` package |
| Readiness inputs | `3ece055377cc1f7b…` |

Evidence is in [`evidence/i5b-c9968f21`](../../evidence/i5b-c9968f21):
- **Package check.** Six cases passed, including budgets 10/0 and 9/0. The manifest verified before and after.
- **Preflight.** Tests passed three times. The pinned preflight passed with zero CLI launches and the run budget kept at the plan gate.
- **Stress.** 21 of 21 passes.
- **Storage.** Restore preserved 1,761,360 private bytes with no replay calls.
- **Profiles.** Unicode search hit p95 was 11.962 ms at 5,000 steps and 48.387 ms at 20,000. That is back to the I4D level, so the earlier 71 ms sample was noise.
- **Soak.** 600 s, zero timeouts, no findings.
- **Candidate.** 12 P15 checks, no leaked children.

Full test results for `73ad3196` are in the [handoff](../../HANDOFF.md#i5b-trials-and-cli-exit-evidence--2026-12-19).

## Previous package · `7dcccc2d`

The local copy is `native/target/i5b-7dcccc2d`. It is ignored output, built on macOS 26.6.2 arm64 from a clean checkout of `codex/worker-i4-integration` at `7dcccc2defa266d249ea80e1b6a75580470dbb9a`, tree `88f56ee7be7c`. That commit combines Core `402c9113`, the I6 resolution `884a6d9d` and the SwiftUI run budget `d1c2eb20`, together with the integration fixes in the [desktop handoff](../../../apps/macos/HANDOFF.md#integration--codexrun-budget-integration).

| Item | SHA-256 |
| --- | --- |
| Manifest covering 14 files | `966f19d635d8dd11ccd7c200e4300d43fd04b2acbe93c83db721d845dced3d04` |
| Release Core | `6c633c7b953dba9146d30ddf43fe9c132b4475407cb8cfbdc302fae06830ebd9` |
| Release desktop executable | `d47cd6b0371ada8497d81cb6213c32260d109addd6a0703242d7e294a0f5a1ef` |
| Reviewed offline CLI double, unchanged from I4D | `42362165074237573838290980edaf8f0a2c259af0f3281920f16391aa6a9a25` |
| Readiness inputs | `f55c906b75b6475ea26cc36c9e204aadbc4e9ad0339a7521733c34ac07b90c44` |

The desktop copy `OmniNative-I5B.app` uses `dev.omni.native.i5b7dcccc2d` and was built with distribution signing disabled. Core differs from the `ada21383…` build verified on the integration branch only by the checkout path embedded at build time. The tree is identical.

Compared with the I4D package:
- `omni-core`, the app and the check differ;
- `prepare.py` changed only its description and temporary prefix;
- `run-budget.json` is new. It is `worker-tools.json` plus `run_budget {max_calls 10, max_auto_retries 0}`, the reviewed example shape. It grants no live allowance;
- the double, team, Node pin and other policies are byte-identical.

Preserve the package through review. Stop on a missing file or digest mismatch. A rebuild needs its own recorded identity.

## Offline evidence on 2026-12-19

Run sequentially on the build Mac. Retained reports are in [`evidence/i5b-candidate`](../../evidence/i5b-candidate). The [runner](../../scripts/integration_readiness.py) always lists conservative blockers. No P16 pin changed.

| Check | Observed on this package |
| --- | --- |
| Package `check.py` | Six cases passed. The four I4D cases are unchanged: three reached `awaiting_human` and the denied read returned `worker_tool_denied`. Budget 10/0 reached `awaiting_human` with all ten calls reserved, none remaining and no replan. Budget 9/0 failed with `run_call_limit`, nine reserved and one blocked. Each project stayed unchanged and each service stopped. The manifest verified before and after. |
| I5A preflight | The repository [preflight](../../../scripts/core-reliability/i5_preflight.py) now pins this manifest and checks 14 rows. It also requires the v1 `run_budget_capabilities`, sends the 10/0 budget in the rehearsal and checks that the plan keeps it with only the Lead's call reserved (1 used, 9 left, 0 retries). Its [tests](../../../scripts/core-reliability/test_i5_preflight.py) add refusals for missing or narrower budget bounds and a changed plan budget, and passed three times. Protocol 1, capability version 1, four passive profiles, zero registry or editor launches, plan cancelled before approval, project hash unchanged, cleanup complete. Codex and agy resolve first under the user's local bin directory, Claude via PATH. Each has one candidate. [Receipt](../../evidence/i5b-candidate/preflight.json). |
| [Stress](../../evidence/i5b-candidate/stress.json) | Seven recovery cases passed three rounds, 21 passes. |
| [Storage](../../evidence/i5b-candidate/storage.json) | Migration, backup and rollback passed. Eight private bodies totaling 1,761,360 bytes survived restore, including pending and rejected work. Replay made no calls. |
| [Profiles](../../evidence/i5b-candidate/profiles.json) | Unicode search hit p95 was 12.826 ms at 5,000 steps and 71.297 ms at 20,000. I4D measured 49.677 ms at 20,000. This is a single sample with no threshold. Repeat before reading it as a regression. |
| [Soak](../../evidence/i5b-candidate/soak.json) | 600.05 seconds, ten human reviews, 200 cancellations, 1,380 events, 0.449 ms health p95, zero timeouts and no findings. |
| [Candidate](../../evidence/i5b-candidate/candidate.json) | 12 P15 checks passed. No leaked children and no timeouts. The historical P16 hash differs. Distribution remains blocked. |

The same tree passed the full suite on the integration branch: Rust 354, Swift 359, contract P15B 10/10 with `RustRunBudgetTests` 8/8, the legacy I6 Core case and `npm test`. See the [Run Budget integration](../../HANDOFF.md#run-budget-and-i6-integration).

To reproduce from the repository root, first compare the manifest digest with the table:

```sh
cd native/target/i5b-7dcccc2d
shasum -a 256 SHA256SUMS
shasum -a 256 -c SHA256SUMS && /usr/bin/python3 -I -B check.py
shasum -a 256 -c SHA256SUMS
```

## Not covered

- No desktop walkthrough on this package. The app was built but not opened. The earlier walkthrough and the pages repeat belong to the I4D app. Desktop budget coverage is client-level only.
- The preflight ran on the build Mac only. Repeat it in the actual launch environment before any live step.
- No live CLI version probe, sign-in check, provider call or quota reading.
- Resizing, the empty selection wording and the deferred Tab, Shift-Tab and VoiceOver work remain open.

## Decision needed before any I5B step

1. ~~Accept this package as the I5B build by manifest digest and repin the preflight.~~ Done on 2026-12-19.
2. Rerun the preflight in the actual launch environment.
3. Complete the [I5B approval table](I5-live.md#i5b--authorization-required) in writing. That covers the operator, models, account aliases and version probes. It also sets the whole-run `max_calls` with `max_auto_retries` 0, a duration and spend ceiling, the monitoring method and stop authority.

Until steps 2 and 3 are done, I5B stays blocked.
