# Omni Native Core handoff · 2026-12-20

## Phase A working tree on 296698cd

Read the [acceptance notes](PHASE-A.md) before the historical entries below. New editing runs use isolated checked patches and CLI preflight. Ship can request local branch creation with a Core-owned macOS confirmation. The installed beta and release pins are separate from this candidate.

## Chat or team in one conversation, K3b · 2026-12-25

Contract in [IPC.md](IPC.md#conversation-options), plan in [K3B](plans/core/K3B-chat-or-team.md), desktop side and test results in [the desktop handoff](../apps/macos/HANDOFF.md).

- **Files:** `store/discovery.rs` (options, adoption of a CLI, Lead of a team), `discovery/conversation.rs` (context, note, reading an old reply), `discovery/reading/settings.rs` (consent), `stream/discovery.rs` (offset preview, partial replies, hidden lines).
- **Migrations** are additive: `lead` on steps, `open_lead` on threads, `covers` on read settings, and tables for notes, copied exchanges, context and the answer for all projects.
- **Pins:** rotated on 2026-12-25, see below.

- **Hidden credentials:** the [review of hidden lines](SECURITY-REVIEW-2026-12-25.md) found that part of a credential could stay visible and that a very long reply could freeze Core. [SEC2](plans/core/SEC2-hidden-blocks.md) fixes both by hiding whole blocks. Its four known limits are in [SECURITY-PRIVACY](SECURITY-PRIVACY.md#k3b-replies-notes-and-reading-consent). Other details are in the desktop handoff.

## Live replies in discovery chat, K3a · 2026-12-23

`v1.discovery_preview` returns a pending turn's reply text and reasoning summary from memory. A failed turn keeps its redacted exit facts and has clearer reasons. The contract is in [IPC.md](IPC.md), the behaviour in [LEAD-DISCOVERY.md](LEAD-DISCOVERY.md) and the desktop side in [the desktop handoff](../apps/macos/HANDOFF.md).

- **Files:** `stream/discovery.rs` (decoder and screen), `stream/candidates.rs` (what to hold back), `invoke_discovery` in `provider.rs`, the preview map in `service.rs`.
- **Changed outside discovery:** a failed Claude run-chat turn is now classified from its last `result` record, not from the text of the conversation.
- **Pins:** `native/src` changed, so the P16 pins must rotate before the next beta.

## CLI check and model catalog · 2026-12-20

Core owns the CLI checks, the model catalog and validation (owner choice A). See `IPC.md` › "Choosing from the catalog".
- **Methods.**
  - `v1.cli_status {refresh}` returns per-CLI state, version, sign-in command and model count. With `refresh: false` it returns the last saved check without running CLIs.
  - `v1.models {provider, refresh}` returns the cached catalog: id, label, default, resolved model, efforts and default effort.
  - Both run through the sandbox owner in fixed-argv `status`/`models` modes. In status mode, CLI exit 1 is remapped to 81.
- **Files.** `provider/catalog.rs` (parsers, `valid_effort`, `agy_efforts`), `provider/check.rs` and `catalog_cache.rs` (`check_choice`, `check_team`, `check_lead`).
- **Effort.**
  - `Agent.effort` and `FallbackCli.effort` are stored. The discovery thread stores its Lead effort, with an additive `ALTER TABLE` migration.
  - `guard::command(provider, model, effort, mode)` passes effort to the owner, which validates it again.
  - Flags: Codex `-c model_reasoning_effort="<e>"`, Claude `--effort`, agy `--effort` (skipped for suffixed ids).
  - Replies include `effort` only when one was chosen (`with_effort`), so the existing contracts and snapshots keep their shape.
- **Validation.** `save_team`, `team_propose` and `discovery_open` reject a model or effort that is not in the catalog, using the messages listed in `IPC.md`. The preset Lead must keep the thread's provider, model and effort.
- **Tests.** `effort_flags_follow_each_cli`; e2e `cli_catalog.rs`, including `cli_catalog_discovery_lead_keeps_its_effort`; the C double `fixtures/check.h`. E2E tests that save presets now seed catalogs.
- **Still open (owner approval).** A live read-only check on the owner's Mac (status and model scans, no model turn). P16 qualification of the effort flags on the pinned CLI versions, then a pin rotation; the beta builds Core from pinned source.

## P16 rotation to Core 5493c6b2 · 2026-12-25

The release pins name candidate `f513d2bb` and prior `6fb16a0e` (Core `cd5684de`, the Core in the beta of 2026-12-23). The candidate is Core `5493c6b2`, the release build of `ef346ee9`: K3a, K3b and SEC2.

- **Results.** Three clean audits, release check (12/12 P15), rollback drill from `cd5684de`, 15-minute soak, diagnostics, desktop flows and a local `beta.sh build --core-from-source` passed. See [P16](P16.md).
- **Audit runner fixed.** It waits for a worker that stays alive, so a short CLI call no longer stops the audit. Its digest changed. The release verifier now reads the runner at each pin, so a later fix does not invalidate the prior's reports.
- **Desktop fixture.** On a Core before K3a, only the Codex double of the P15 build answers chat turns. The newer chat double is refused there.
- **Still open.** Live requalification of runs on `5493c6b2` and live MCP acceptance (both need approval), review findings 8 to 13, signing, notarization, release approval, and the deferred keyboard and VoiceOver checks.

## P16 rotation to Core cd5684de · 2026-12-23

These pins named candidate `6fb16a0e` and prior `eca429c` (Core `22d4effe`, the Core in the beta released before it). The candidate is Core `cd5684de`, the release build of `08f1052e`: Phase A delivery, the Phase C MCP gateway, D2, B1a, K1 and the security review fixes. The beta workflow refuses to build while `native/src` differs from the pinned revision.

- **Earlier attempt.** A rotation to `e67b7558` was prepared on 2026-12-20 and never committed, because the security review changed Core. Its reports are kept in `evidence/p16/e67b7558/` and `scripts/core-reliability/candidate-e67b7558/`.
- **Two commits.** The verifier reads the audit files at the pinned revision. The audit record is therefore committed first (`6fb16a0e`), and the pins second.
- **Results.** Release check (12/12 P15), rollback drill from `22d4effe`, 15-minute soak, diagnostics, desktop flows and a local `beta.sh build --core-from-source` passed. See [P16](P16.md).
- **Audit runner.** Two of five attempts stopped with `sleeping worker not observed`. The runner can catch a CLI call of 2 to 3 ms that Core makes before the worker. Fixed with the next rotation.
- **Rebuilding the prior.** The binary hash depends on the build folder. `22d4effe` came back byte for byte from `c5228037` at its original path, `worker-i4-integration` in the Codex worktrees.
- **Still open.** Live requalification on `cd5684de` and live MCP acceptance (both need approval), review findings 8 to 13, signing, notarization, release approval, and the deferred keyboard and VoiceOver checks.

## Beta updates from GitHub · 2026-12-19

Owner decisions: no Apple Developer account, so packages are ad-hoc signed and testers accept an unsigned install once. GitHub Actions builds every push to `main`, and the prereleases are public. The app reports a newer beta and installs it only when the tester clicks. Core in GitHub builds is built from the pinned sources rather than the pinned binary, because that binary contains build-machine paths. See [BETA.md](BETA.md).
- **Workflow.** `.github/workflows/omni-beta.yml` (`xcode-27`, Xcode 27.2): beta checks, then `scripts/beta.sh build --sign - --core-from-source`, then prerelease `beta-<build>` with the zip and `update.json`. The first run on `macos-26` built Core from source and passed the path check, then failed at the app: OmniKit needs Swift tools 6.4, and that image has only Xcode 26.
- **Builder.** Build number from the commit time (`CFBundleVersion`), `--core-from-source` (rustc 1.100.1, paths remapped, refuses a remaining home path), and `DEST.update.json`.
- **Tester tools.** `install.sh`:
  - `--check` and `--after-app-exit PID --open`;
  - restarts Core with the PATH saved by `omni-beta start`;
  - writes `Beta/update-error` after a failed app-driven update;
  - asks the tester before removing the download quarantine.
- **App.** The beta opens on a Mở dự án view with the folder picker instead of the sample (`LaunchStart`, `ProjectStartView`). `OmniUI/Update` adds `BetaUpdater` and `UpdatePrompt`, with the check at launch and in **Omni › Kiểm tra cập nhật…**.
- **Checks.** `beta_checks.py` (7 tests), `BetaUpdaterTests` (7) and `LaunchStartTests` (4).
- **Trial.** Scratch home with a local feed: build 100 offered build 200, downloaded it, quit, and backed up the store. It installed with no quarantine, restarted Core and reopened. Build 200 then reported it was up to date, and rollback to 100 with the real Core passed.
- **Historical limit of the pinned beta.** That binary keeps the build-time `native/` path for its TypeScript tools, so TypeScript test runs fail on testers' Macs. This was already true of the pinned binary.
- **Still open.** The first workflow run on `main`, a browser download on a second Mac, and live CLI requalification on the pinned Core.

## Internal beta package · 2026-12-19

The first package: builder `scripts/beta.sh`, tester tools in `native/beta/`, and an ad-hoc trial in a scratch home. That trial covered an offline rehearsal, reinstall with backup, report and uninstall. The updates entry above supersedes its open items.

## P16 rotation to Core 22d4effe · 2026-12-19

The release pins now name candidate `eca429c` and prior `c9cf945`. The candidate is Core `22d4effe`, the release build of `c5228037`, with the AWS key and `password: value` screening.

- **Evidence.** The new audit files are `candidate-1/2/3.json`, and the pin uses runs 1 and 2. The `62985616` audit moved to `scripts/core-reliability/candidate-62985616/`, and its P16 reports to `evidence/p16/62985616/`. The diagnostics digests and the release test hash were repinned.
- **Results.** All three audit runs were clean. The release check (12/12 P15), the rollback drill from `c9cf945`, the 15-minute soak and diagnostics passed. Desktop upgrade, reconnect and rollback passed. See [P16](P16.md).
- **Found and fixed.** The Discovery page clipped the sidebar at 1024 × 772. The cause was the labelled segmented provider picker, not a missing `c3d4702f` (I1 already carries it). See the [desktop handoff](../apps/macos/HANDOFF.md#discovery-page-squeezed-the-sidebar--2026-12-19).
- **Still open.** Live requalification on `22d4effe` (needs approval), signing, notarization, release approval, and the deferred keyboard and VoiceOver checks.

## P16 release pair rotation to 62985616 · 2026-12-19

The release pins in `scripts/release.py` now name candidate `25071f4` and prior `c9cf945`. The candidate is Core `62985616`, the release build of `2283af0c` and the I5B executable.

- **Evidence lookup.** `EVIDENCE` maps each pin to its audit files: `candidate-1/2.json` and `fixed-1/2.json`. Both pins must report no findings.
- **Diagnostics.** The report digests in `scripts/diagnostics.py` were repinned. The previous reports moved to `evidence/p16/c9cf945/`.
- **Results.** Audit runs 1 and 3 were clean. Run 2 has a scheduling-noise flag, kept and explained in [CANDIDATE.md](../scripts/core-reliability/CANDIDATE.md). The release check (12/12 P15) and the rollback drill from `c9cf945` passed, and so did the 15-minute soak and diagnostics. Desktop upgrade, reconnect and rollback passed on an offline fixture. See [P16](P16.md).
- **Security addendum.** The controls added since `c9cf945` were reviewed and probed in [SECURITY-PRIVACY.md](SECURITY-PRIVACY.md#addendum--controls-added-since-c9cf945--2026-12-19). No blocking issue was found. The owner accepted running without a default run budget. Credential screening gained AWS key and `password: value` rules after `62985616`, so `release-check.sh` refuses the tree until the pair is rotated again.
- **Still open.** Signing, notarization, release approval, and the deferred keyboard and VoiceOver checks.

## I5B trials and CLI exit evidence · 2026-12-19

**Trial 3 passed.** The trial ran on the rebuilt package `6ce93fef…` with Claude Code 2.1.353 and the same scope. It reached `awaiting_human` in 8 of 10 run calls with zero retries. Both editors completed, isolated tests passed and the Codex review approved with no findings. The project was unchanged and nothing was accepted. Trials 1 and 2 failed on Claude Code 2.1.347, and that failure is now attributed to that CLI release. See the [I5B results](plans/workers/I5B-scope.md#trial-3-result--2026-12-19--passed).

Two approved live trials on the [I5B package](plans/workers/I5B-candidate.md) failed in the same way: Claude returned `provider_error` on its first W5 call and the run stopped with `auto_retry_limit` (10/0). Codex Lead and agy behaved as planned. Two approved direct Claude calls, using Core's exact sandbox, flags and W5 handshake prompt, succeeded. The cause therefore lies in Core's launch path. Details are in the [scope and results](plans/workers/I5B-scope.md) and the [redacted evidence](evidence/i5b).

The working tree adds redacted CLI exit evidence. It is not yet committed:
- **Exit facts.** A failed call carries a typed `CliExit` with the exit code or signal, a fixed stderr category, byte counts and any numeric API status. It is surfaced as `cli_observation.exit` (see [IPC](IPC.md)).
- **Signals.** The provider owner now reports a signal as code 128 plus the signal, instead of always 1.
- **Unchanged behavior.** Existing error messages and outcome classification stay the same.
- **Checks.** fmt and Clippy passed. Rust passed 358 tests with 8 ignored. 28 Python tests passed. Swift passed 359 tests with 0 warnings. `--require-i4b` matched P15B 10/10 across 97 tests, I3 8/8 and I4B 6/6, with `RustRunBudgetTests` passing. `npm test` passed 3,425 with 12 skipped. The new Core is `62985616…`.
- **Before the next trial.** Committed as `73ad3196`. The package was rebuilt as `native/target/i5b-c9968f21` (manifest `6ce93fef…`), and the preflight was repinned and passed with the full readiness suite. One approved reproduction is still needed.

## Run Budget and I6 integration

**I5B candidate, 2026-12-19.** `codex/worker-i4-integration` was fast-forwarded to `7dcccc2d`. The [candidate package](plans/workers/I5B-candidate.md) `native/target/i5b-7dcccc2d` (manifest `966f19d6…`, Core `6c633c7b…`) passed its six offline cases and the full readiness suite. The owner selected it, and the repository preflight now pins it and also checks the run budget. I5B remains unapproved until the preflight is repeated in the launch environment and the live scope is approved in writing.

**2026-12-19 · codex/run-budget-integration.** The integration combines Core `402c9113`, the 16-path SwiftUI handoff from `codex/run-budget-ui` based on the same commit and [I6](plans/workers/INTEGRATION-MERGE.md#resolution--2026-12-19) at `884a6d9d`. The only merge conflict concerned the I4C walkthrough in this file. Keep the completed retest and the accessibility deferral. The target `3.2.0` remains at `7d4ded53`.

See the [desktop handoff](../apps/macos/HANDOFF.md) and [run budget contract](LEAD-EXECUTION.md#run-budget). Keep the older I4D package and I5A receipt as historical evidence. No live I5B check, distribution approval, P16 pin change or merge into the target is included.

Offline verification of the integrated tree:
- Core `ada21383…`.
- fmt and Clippy passed. The six sign-in regressions passed 3/3 per command. 354 Rust tests passed with 8 ignored. 28 Python support tests passed.
- 359 Swift tests passed. `--require-i4b` matched P15B 10/10 across 97 tests, I3 8/8 and I4B 6/6, with `RustRunBudgetTests` 8/8.
- The legacy I6 Core case and the Release app build passed. `npm test` had 0 failures in both runs.

Details are in the [desktop handoff](../apps/macos/HANDOFF.md#integration--codexrun-budget-integration).

## Run budget · Integration branch after I5A

**2026-12-19 · codex/worker-i4-integration.** Commit `3d0047c4` records I4D and I5A. The subsequent Core changes add [per-run limits](LEAD-EXECUTION.md#run-budget) to the reviewed execution policy. Start with [the socket tests](tests/e2e/run_budget.rs), [counter](src/run_budget.rs) and [report](src/store/usage.rs). Read the capability on each connection. The same policy covers planning, workers, Lead chat and review. Automatic retry decisions share a separate counter. A new child starts a fresh allowance. Discovery before launch is outside the run.

Offline checks on the working tree passed formatting, Clippy with warnings denied and the release suite with two test threads (354 passed, 8 ignored, including 136 passing E2E tests). The 12 budget scenarios cover the plan, Discovery assembly, concurrency, interrupted calls, chat, W5, clarification and retry paths. A separate 16-thread test exercises reservations and reversed event order. Reproduce with `CARGO_TARGET_DIR="$PWD/target/budget" cargo test --locked --offline --release run_budget:: -- --test-threads=2` from `native/`.

The isolated Core at `native/target/budget/release/omni-core` had SHA-256 `6c633c7b953dba9146d30ddf43fe9c132b4475407cb8cfbdc302fae06830ebd9`. A temporary copy of the Swift contract runner redirected only source and target paths. Its `--require-i4b` check matched 10/10 P15B scenarios across 89 passing tests. This verifies the existing desktop contract. It does not exercise new desktop controls or qualify the binary for release.

**I5B remains on hold.** Keep the frozen I4D pair separate. It lacks run budgets. Follow the [updated I5 plan](plans/workers/I5-live.md#budget-support-after-i5a) before considering a replacement. See the [combined desktop handoff](../apps/macos/HANDOFF.md) for the new controls and offline checks.

## I4D and I5A · Frozen integration baseline

**2026-12-18 · codex/worker-i4-integration.** Start with the [reconciled I4D results](plans/workers/I4D-evidence.md), [desktop report](../apps/macos/HANDOFF.md) and [I5 plan](plans/workers/I5-live.md). Merge `c6c65dff` contains the Core fork fix and exact input display. Commit `e5129947` adds the report. The selected local pair is `native/target/i4c-c6c65dff`. Earlier pairs and their measurements below are historical. Keep them separate.

The [offline preflight](evidence/i5a/preflight.json) validated the private service, four profiles and a synthetic plan cancelled before approval. The inventory found three executable CLI names, including two candidate paths for Codex. The real account, model, version pins and quota remain unverified. Do not use the offline preset for a live run. It has a replacement worker, mock pins and a different timeout.

**I5B is on hold.** No signed-in probe, model call or target merge was authorized. Resolve the [automatic retry and correction limits](plans/workers/I5-live.md#retry-and-budget-decision) before any live run. The [I6 resolution](plans/workers/INTEGRATION-MERGE.md#resolution--2026-12-19) below records the five target conflicts. P16 pins and distribution approval stay separate.

## I6 · Target reconciliation with 3.2.0

**2026-12-19 · codex/i6-target · merge `4e15fd95`.** The merge brings 3.2.0 (`7d4ded53`) into the integrated worker branch at `e5129947` and keeps the target's history. The 3.2.0 branch itself is unchanged. See the [resolution](plans/workers/INTEGRATION-MERGE.md#resolution--2026-12-19).

- **Conflicts:** the five expected files. The integration side already implemented the sign-in fix with broader checks, so each conflict kept that side. Git also auto-merged an unreachable second sign-in check into `parse_reply`; it was removed.
- **Result:** the merged tree `018bf1b0` equals `e5129947`.
- **Checks on this checkout:**
  - the six sign-in regressions passed three times per command;
  - fmt and release Clippy passed;
  - the Rust release suite passed 341 tests with 8 ignored;
  - 335 Swift tests passed with zero warnings;
  - `--require-i4b` matched P15B 10/10 across 89 tests;
  - 28 Python support tests passed.
- **Not repeated:** npm and the five readiness modes. They passed on the identical code at `c6c65dff`.
- **Core identity:** Core built here hashes to `a714867d…`, against `3597904d…` at `c6c65dff`. Both binaries have the same size. Their strings match once the embedded checkout path is normalized. Record the release Core hash from the checkout that produces the candidate.

Still pending, each needing the owner:
- P16 pin review and rotation after independent review of this candidate.
- Desktop checks in the release verifier, signing, notarization and the release decision.
- I5 live qualification, paused.

Tab, Shift-Tab and VoiceOver are deferred until after release.

## Core restart after a provider fork

**2026-12-18 · codex/core-restart-lock · based on `4dd0974e`.** The [I4C handoff](plans/workers/I4C-handoff.md) and its frozen pair still describe the earlier build. The [writer lock change](ARCHITECTURE.md#persistence-and-restart) is separate. The later I4D report records the integrated pair.

The macOS regression `service::restart_can_lock_while_a_forked_provider_has_not_execed` holds a forked child before exec with a pipe. Releasing the parent's descriptor reproduced `Another Core owns this data directory` on the original code. With `O_CLOFORK`, a new owner acquires the same lock immediately while the child is still alive. A concurrent owner is still refused. There is no retry, timeout change, PID lookup or socket cleanup before ownership. The non-macOS path is unchanged.

On macOS 26.6.2 arm64, a local CLI diagnostic sent a slow Discovery turn through an offline double in each private home, waited for the daemon's first child, killed and reaped only that daemon, then tried a nonblocking lock on the same inode before relaunch. The original build still had a busy lock in 60 of 60 samples. All 60 actual relaunches succeeded because the lock cleared during startup. The new build had zero busy samples across 100 cycles. All 100 restarts retained one interrupted turn and recognized a replay of the original key. Old against new, new against old and new against new each rejected the second writer without changing the serving PID or socket. The original stress runner recorded only failed test names. These observations cannot identify the cause of every historical failure.

The first full run lacked the local TypeScript installation and failed three build tests. After offline setup, the two-thread release suite passed 341 tests, including 124 E2E, with eight ignored. The focused regression passed 50 additional runs. The seven recovery cases in the integration stress matrix passed all three rounds on the same executable. This was a working-tree check, outside the committed candidate release process.

To repeat the regression, install the pinned TypeScript tools with `npm ci --offline --prefix native/tools --ignore-scripts --no-audit --no-fund` from a populated cache. Run the following from the repository root.

```sh
cd native
cargo test --locked --offline --release --lib -- --exact service::restart_can_lock_while_a_forked_provider_has_not_execed
cargo test --locked --offline --release --no-fail-fast -- --test-threads=2
```

## I4C · Integrated offline handoff

**2026-12-18 · codex/worker-i4-integration · `364700c6`.** I4B `504ad113` and desktop fixes `e0a69222` are combined. Read the [pair identities, offline results and desktop prompt](plans/workers/I4C-handoff.md). Use the private local copy under `native/target/i4c-364700c6` on the build Mac. Verify the manifest before each walkthrough. The earlier [screen check](../apps/macos/HANDOFF.md) used the I2 Core image. The frozen-pair retest passed and was repeated on `c6c65dff`. See the [desktop handoff](../apps/macos/HANDOFF.md). Keyboard navigation and VoiceOver are deferred until after release.

Two parallel Rust runs hit a lock error on immediate daemon restart in different tests. The initial stress run reported two failures. Its repeat passed 21 checks. Preserve the original observations and repeats in the linked test notes. Do not relax the single-writer lock. The [I5 plan](plans/workers/I5-live.md) is ready for scope review. No signed-in calls were made. The [I6 resolution](plans/workers/INTEGRATION-MERGE.md#resolution--2026-12-19) covers all five conflicts. Historical P16 pins, signing and distribution remain separate decisions.

## I4A and I4B · Offline integration

**2026-12-18 · codex/worker-i4-integration.** Start with the [integrated results and repeat commands](plans/workers/I4-integration.md). Merge `7287d51d` combines I3 `a4ff9c06` with readiness `72588eaf`. The I4B additions exercise the real release Core from OmniCoreTests through human review, including stale plan and assembly decisions. Use `bash native/test-swift-contract.sh --require-i4b apps/macos/OmniKit` to require the full worker suite. Keep the UI owner's separate I4C fixes out of this baseline. Recheck the selected pair after those changes.

The expanded concurrent Swift run had four window failures before a clean repeat. The Node watchdog tests also needed a repeat under lower load. See the [test notes](plans/workers/I4-integration.md) before relying on those results. The [target conflict review](plans/workers/INTEGRATION-MERGE.md) still applies. Keep the P5B handoff, P16 pins and `3.2.0` unchanged.

## I4 preparation · Offline readiness

**2026-12-18 · codex/integration-readiness from I2 `251c5231`.** Work here is separate from the active I3 checkout. Read the [runbook and evidence](plans/workers/INTEGRATION-READINESS.md) and [conflict review](plans/workers/INTEGRATION-MERGE.md). The staged rehearsal used a locally rebuilt Core with SHA-256 `bd4095abcd96ede17cb31171d3b38d2286082f74106848eb098b9aea54581ffb`. This hash differs from the I2 handoff and the reviewed P16 binary. Each set of measurements belongs to its recorded image.

The [stress matrix](evidence/integration/stress.json) passed 21 checks on repeat. A corrupt receipt test failed in the first invocation and then passed five individual repeats and six later matrix rounds. Keep this intermittent result open for the final pair. Check the [full observations](plans/workers/INTEGRATION-READINESS.md#observations--2026-12-18) for the storage, timing and candidate limits.

Use the new `--require-i3` runner on a disposable combined checkout after reviewing the desktop tests. The I2 package passed the 79-case prior contract and correctly failed the new gate with zero worker coverage. A [disposable I3 copy](plans/workers/INTEGRATION-READINESS.md#draft-check-separate-from-acceptance) passed 83 contract tests including all eight worker responses. Verify the [test layout](plans/workers/I3-desktop.md#verification-and-handoff) and rerun on the reviewed commit. Desktop acceptance, target reconciliation and release approval remain open. Preserve the separate P5B handoff and the pre-W7 rollback copy.

## I1–I2 · Worker desktop integration

**2026-12-18 · codex/worker-ui-integration.** Start with the [I2 worker contract](WORKER-IPC.md) and [I3 assignment for the desktop owner](plans/workers/I3-desktop.md). Use the integrated branch with both I1 and I2 for desktop work. The desktop handoff describes the earlier UI baseline. Keep the P5B pair and the target branch separate.

I1 applied the 44-path desktop delta from `a9789ff6` to `c3d4702f` under `apps/macos` on top of W8 `2dff5b02`. The I1 commit `5ab665a7` matched the preflight tree `f7137883c4351b020e51d36311c374aaedcf00e4`. Keep Core's LeadDesign.swift, LeadDesignTests.swift and stricter RunDraft.swift. I2 adds optional `health.worker_capabilities` and `probe[].worker_pin_eligible` with no protocol major, RPC, default policy or storage change. The offline fixtures include a sanitized plan snapshot and selected W6 and W7 evidence.

| Local verification on macOS arm64 | Result |
| --- | --- |
| Release Core SHA-256 | `a291ed957f7060f3c50f10a697881eba3979967139215f7dcd641bd512ce31b6` |
| Release desktop executable SHA-256 | `158beee0cf1e02a7d2337dc571da30777d96dbb03b72fe740aed694b926405c5` with distribution signing disabled |
| Rust and support | 339 passed including 123 E2E, eight opt-in exclusions, 20 Python tests passed. Formatting and release Clippy passed with warnings denied. |
| Swift | Strict test build passed. Standard `--require-p4` passed 79, including all ten P15B scenarios and nine Lead suites. Removing the positive test filter in a disposable copy of the runner yielded 304 distinct passes including those 79. |
| Node | `npm test` passed 3,425 with 12 skips, zero failures or cancellations. |
| Offline Lead rehearsal | Reached `awaiting_human`. All 12 checksums in the frozen P5B handoff matched. |

**Historical I2 issue, resolved by I3.** The earlier decoder accepted only the two legacy responses. I3 decoded all eight run and snapshot responses on the integrated branch. See the I4 results above for the post-approval checks.

## W8 · Large project acceptance

**2026-12-18 · codex/worker-workspace · pinned W7 commit df910129.** Both Node suites passed 3,425 tests each with 12 skips, no failures and no cancellations before the W7 commit. Those runs cover W7. W8 changes tests, doubles and documentation only. The release Core SHA-256 remains `12761d3a7d82ad4c75cc61a4f680ce6785e78b01e215be9b5582826d1a05a1c1`.

Read the [W8 evidence and reproduction steps](plans/workers/ACCEPTANCE.md) and [plan](plans/workers/W8-e2e.md). Use the cited Git objects in a private temporary environment. The four focused tests passed in debug and twice in release. The default editor path refused all three oversize inputs. With W7 enabled, two concurrent 2 MiB grants used under 18 KiB of reported serialized input across ten calls. Database and WAL growth was 13,162,800 bytes. The archive journey checked two existing JavaScript modules and the untouched source tree. Quota recovery reused both verified outputs and produced the same file hashes as the uninterrupted run.

The legacy Swift contract runner used a disposable package export from `269b96df`. It passed 78 tests, all ten P15B scenarios and all nine Lead suites through P4. This covers older client behavior. No SwiftUI changes, installed app, live account or delivery to a real project were involved.

The full offline Rust release run passed 334 tests including 119 E2E cases with zero failures and eight opt-in exclusions. Release Clippy with warnings denied, formatting, 20 Python support tests and the Graphify regression passed. All 12 checksums on the P5B handoff matched. The existing partial Swift extraction warning remains in Graphify.

Next is integration review of the opt-in policy and retention cost. Before enabling desktop controls, agree on field support with the UI owner. Existing RPC names alone cannot distinguish W7. Preserve the frozen P5B handoff and keep service homes separate.

## W7 · Multi-agent merge and recovery

**2026-12-18 · codex/worker-workspace · base 2ba3085d.** W6 was committed after both normal and loaded Node suites each reported 3,425 passes, 12 skips and zero failures or cancellations. These suites cover W6. The W7 work stays in this worktree. Keep the frozen P5B handoff and SwiftUI branch separate.

Read the [W7 plan and evidence](plans/workers/W7-merge.md), [storage and rollback guide](WORKER-ARTIFACTS.md) and [offline policy example](examples/coordinate/worker-artifacts.json). Use a separate private home with a compatible Core. The flag defaults to false. W7 requires isolated task context and worker tools. No RPC advertises this policy. Older builds should use the pre-W7 home.

The focused offline suite passed seven cases. A pair of UTF-8 inputs above 200 KiB stayed out of the bounded event stream. Core merged disjoint same-line edits in either order and refused an out-of-range resolution or a copy of one side. A failed artifact insert left no completion. Recovery dropped invalid receipts and descendants, preserved independent tasks and required fresh review. The 64 KiB event limit, 192 KiB graph evidence limit and 4 MiB IPC reply limit remain in force.

The final single-threaded offline release run passed 330 tests, including 115 E2E cases, with eight opt-in exclusions and zero failures. Release Clippy across all features and targets, formatting, 20 Python support tests and the Graphify regression passed. Local release Core SHA-256 `12761d3a7d82ad4c75cc61a4f680ce6785e78b01e215be9b5582826d1a05a1c1`. All 12 frozen P5B checksums matched. Graphify still reports a partial Swift extraction in `WorkspaceModel.swift` near line 204.

The [W8 acceptance plan](plans/workers/W8-e2e.md) uses this W7 implementation as its pinned candidate.

## W6 · Adaptive worker context

**2026-12-18 · codex/worker-workspace · base 062bcef1.** W5 was committed after both Node suites passed 3,425 tests with 12 skips and no failures. These Node runs cover W5. Keep the P5B pair and the UI worktree separate.

[W6 selection rules](LEAD-EXECUTION.md#w6-adaptive-worker-context) apply only to W5 editing calls. Try the complete prompt first. Preserve the initial manifest, recent anchors, required decisions and grants when dropping older results. The report adds optional numeric compaction details. Existing snapshot clients need no changes. Use a compatible build and private state for testing.

The [W6 plan and offline measurements](plans/workers/W6-context.md) record three unit tests and five E2E cases. The two CLI doubles used 43.5% and 46.0% fewer serialized input bytes in the six-call fixture. The quota-switch case preserved the dependency handoff and the completed sibling. Reports reconciled after restart for both a compacted success and a local refusal. No live provider was contacted.

The single-threaded offline release suite passed 323 tests, including 108 E2E cases, with eight opt-in exclusions and zero failures. Release Clippy across all features and targets, formatting, 20 Python support tests and the Graphify regression passed. Local release Core SHA-256 `99067a02d5220473428317ebd2a9c830315777f1a9467abf3c82860c0e7abb94`. All 12 checksums for the P5B handoff matched.

At the W6 checkpoint, coordinated editor inputs were still limited to 32 KiB. [W7 merge and recovery](plans/workers/W7-merge.md) adds a separate opt-in path.

## W5 · Native CLI worker operations

**2026-12-18 · codex/worker-workspace · base 32830b6f.** W4 was committed after the normal and four-way Node suites each reported 3,425 passes, 12 skips and zero failures. These totals cover W4. The W5 changes stay on the isolated worker branch. Keep the original P5B binaries, UI worktree and service data untouched.

Read the [W5 plan](plans/workers/W5-providers.md), [transport matrix](WORKER-PROVIDERS.md) and [fixture policy](examples/coordinate/worker-tools.json). Use the offline test harness. Live calls can consume quota and need separate approval. No desktop change or new method is required. A client cannot infer field support from existing method names.

The first two E2E cases failed on the absent policy field. The final focused run selected and passed six cases for scoped edits across three CLI doubles, request denials, policy checks, quota wait, replacement, partial output, sign-in, timeout, cancellation, byte limits, clarification, replay and proof survival after restart. Two unit tests passed for ambiguous CLI output, native tool attempts and mixed creation and edit grants. Release Clippy with all features and targets, formatting and 20 Python support tests passed.

The single-threaded offline release suite passed 315 tests including 103 E2E cases, with eight opt-in exclusions and zero failures. The Graphify regression passed. Release Core SHA-256 `bb9e853b56a5ab4b77832c1b8216888feb3e6451ee2dba795b66e7f13bce2c31` identifies the local CLI build. All 12 checksums for the frozen P5B pair matched.

Before [W6 adaptive context](plans/workers/W6-context.md), the editing loop sent the complete bounded history and refused prompts over budget. The coordinated editor source ceiling is still 32 KiB. W7 owns larger persisted artifacts. No live CLI version has been qualified.

## W4 · Isolated execution workspaces

**2026-12-18 · codex/worker-workspace · base 5ea66acd.** W0–W3 and the nine plans were committed after the normal and four-way Node runs each passed 3,425 tests with 12 skips. W4 is a separate change. The [W4 plan](plans/workers/W4-isolation.md), [command guide](WORKER-ISOLATION.md) and [sample policy](examples/coordinate/isolated.json) cover opt-in execution. Keep `codex/lead-readiness` and the P5B pair untouched.

Use the existing interactive coordination or assembly flow with `workspace` set to `isolated` and `worker_context` set to `task`. Approval still precedes dispatch. Core stages a private source view and separate synthetic Git base. Workers can supply W3 anchored edits to existing targets. The same validated full output feeds merge, test, review and human acceptance. The 32 KiB live source limit and existing event limits remain. The W3 preview continues to support larger local files independently.

Six CLI E2E cases passed, including a dirty Git project, simultaneous questions, malicious changes to the scratch view, cancellation, a hard interruption during preparation, fresh approval on recovery, checkpoint reuse and an attempted cross-run proof substitution. A negative control reproduced deletion of a substituted directory on cancellation. The fix pins the original inode and skips cleanup if the root identity changes. Crash residue is never a recovery source. See [cleanup and sandbox boundaries](WORKER-ISOLATION.md#lifetime-and-limits).

The single-threaded release suite passed 307 tests, including 97 E2E cases, with eight opt-in exclusions. Release Clippy across all features and targets, formatting, the Graphify regression and 20 Python support tests passed. Release Core SHA-256 `5a58beb54cadacb6ab14a7bca91d0971e7ad173ae5bfa119d29c8c2febf9f2b3` identifies this CLI-only build. The 12 original P5B checksums still match. The Node totals above cover the W0–W3 commit.

The [W5 provider execution plan](plans/workers/W5-providers.md) builds on this baseline. Scope provider operations to the approved task and keep native tools behind verified capabilities. W4 grants no shell or new provider filesystem access. Coordinate any desktop rollout separately. Older clients cannot infer support for the new enum from the existing method names.

## Worker preview

**2026-12-18 · codex/worker-workspace · base 4aea4e52.** [W0–W3](ROADMAP.md#worker-workspaces-w0w8) are verified offline in the separate worker worktree. See the [limit audit](plans/workers/AUDIT.md) and [command guide](WORKER-PREVIEW.md). The new command reads only explicitly granted files and validates changes in memory. Existing runs still send whole files and keep their original size limits. No RPC, database, desktop, provider execution or P5B artifact changed.

- W0 passed two compatibility cases for the shared 32 KiB input and independent file output limits.
- W1 passed four range, scope and size cases, including a late page in a 2 MiB source, 4 MiB per-file and 16 MiB aggregate boundaries, altered grants and a changed sibling.
- W2 passed two navigation cases. A local Graphify node for `serve()` resolved to line 875 of `src/service.rs`. Only a matching declaration in a granted path can be used. The CLI example returned a 316-byte diff and the original digest stayed unchanged.
- W3 passed three cases. Git applied the two-file preview in a disposable copy with exact expected bytes. A single 2 MiB line used compact output. Mixed invalid batches produced no candidate.
- On this branch, four of the six Rust sources larger than 32 KiB at baseline passed individual preview scans. `engine.rs` contains a synthetic key marker in a test. `provider.rs` contains authentication header templates. The existing credential heuristic blocks both. Preserve that protection. Plan a separate review of false positives before W8.

The single-threaded offline release suite passed 301 tests with eight opt-in exclusions. Formatting, release Clippy across all features and targets with warnings denied, and 20 Python support cases passed. Release Core SHA-256 `39c7ab1378d034cd037ed71aad8e13af2cf743c5e8aa97d0125ab03154fddc91` identifies this local verification build. Keep it separate from Lead P5B.

[W4 isolation](plans/workers/W4-isolation.md) follows this baseline. The offline CLI assumes trusted arguments. Do not expose it as an unrestricted provider command. [W5](plans/workers/W5-providers.md) owns provider dispatch. [W7](plans/workers/W7-merge.md) owns large-artifact recovery, review and merge.

## Lead reliability · separate offline worktree

The [A–F audit](plans/lead/HARDENING.md) on `codex/lead-hardening` starts at `221bc0ad`. It adds six offline Rust checks and a [CLI runner](test-lead-reliability.sh). The runner returns JSON with the Core binary hash, test counts, timings, memory, launch counts and checkpoint evidence. Run it only in the hardening checkout while P5B uses the frozen pair in `codex/lead-readiness`. Do not replace the handed-off fixture with the new test double.

The [G–J follow-up](plans/lead/HARDENING-FIX.md) updates the Rust service in this worktree. A validated independent worker result can survive a sibling waiting for input. After interruption with a worker question, keep `retry_required` and require a fresh plan and approval. Check `task_reused` in the child. Thread search handles Vietnamese case differences and task context skips empty editor prompt sections. IPC shapes and schema version remain unchanged. Use the expanded offline runner for the retry stress case. The P5B app still uses the original pair.

The [K–P verification and integration handoff](plans/lead/HARDENING-KP.md) extends the runner through multi-worker interruption, checkpoint evidence, quota replay, large thread libraries and unsafe Lead revisions. Use the existing CLI entry point in this worktree. A rejected sign-in after a quota probe now reaches the existing `auth_required` path. Keep the frozen P5B pair unchanged. The [retest matrix](plans/lead/HARDENING-KP.md#p--integration-criteria) applies only when evaluating a new combined candidate.

## Lead workflow · next assignments

The [Lead P0–P5 index](plans/lead/README.md) uses separate numbering from the original native phases. Lead P0 and the P1 desktop follow-up passed offline on the [verified pair](plans/lead/P0-retry.md#offline-verification--2026-12-16). [P2 Discovery](plans/lead/P2-discovery.md) passed the offline contract checks. The [P3](plans/lead/P3-design-team.md) and [P4](plans/lead/P4-continuity.md) contracts passed on a desktop working copy. The [P5 report](LEAD-E2E.md) identifies the combined test build. P5A passed. P5B needs desktop verification.

**P0 and P1 revisions.** Core `codex/lead-readiness` at `7c2129a3` and an exported OmniKit from `claude/lead-execution-ui` at `3b47c51c`. The UI branch contains the D/E/F probes at `01ac3e25` and the retry fix at `9200db81`. Pass the desktop package path to the contract runner. The bundled OmniKit on the readiness branch predates those changes. The eight changed OmniKit files passed a dry run with `git apply --check`. No integration has taken place. Preserve the combined branch's stricter `RunDraft` checks, `LeadDesign.swift` and its tests. Keep the previous P15C evidence and release branch separate.

**P2 verified pair.** Core `6651d70c` and an isolated export of OmniKit `c549c375` passed all 62 contract tests including the six discovery cases, four window cases and ten original scenarios. OmniKit is unchanged at `agy/lead-execution-ui` revision `0e92d057`. Keyboard, accessibility and privacy checks in the app remain with the desktop owner.

**P3 Core · 2026-12-17.** Commit `9c64999e` on `codex/lead-readiness` prevents a recommendation from presenting obsolete grants if another window changes the preset during the Lead call. The existing [failure shape](LEAD-DISCOVERY.md#changes-during-team-review) preserves design approval and clears the preview. The CLI sandbox reproduced the stale model before the fix and verified the new behavior. There is no RPC or schema change.

The [five new tests](tests/e2e/design_review.rs) passed. The full `cargo test --locked --offline --release -j 3 -- --test-threads=2` run in `native/` passed 260 tests including 68 E2E tests. Six opt-in checks were ignored. Formatting, release Clippy with warnings denied and all 13 Python checker tests passed.

With the P3 release binary (SHA-256 prefix `9d10d0713636`) and OmniKit `c549c375`, `--require-p2` passed 62 tests and matched all ten scenarios. The same package with `--require-p3` passed the same cases and correctly failed validation for exactly the two missing P3 suites. The P3 desktop contract remains open.

**P4 Core · 2026-12-17.** The [P4 checks](plans/lead/P4-continuity.md#core-verification--2026-12-17) are committed at `9173030c` on `codex/lead-readiness`. Thread references now identify the task and turn for pause, resume, stop and cancellation. Recovery selections identify the task. Each routing preview samples installation per CLI and uses a single timestamp for quota checks. No RPC, schema or permission change.

The offline `dialogue-transfer` case finishes `a`, stops Frontend on `api_route` and explicitly reassigns that task to Backend. Old or mismatched IDs fail. The completed task retains its single attempt. The accepted answer has one receipt after restart. Use the [continuity contract](LEAD-CONTINUITY.md) for projection boundaries and keep private dialogue out of the feed and logs.

The release suite in `native/` passed 265 tests including 71 E2E tests with `cargo test --locked --offline --release -j 3 -- --test-threads=2`. The same six opt-in checks stayed out of the default run. Formatting, Clippy across all targets and features with warnings denied, and all 14 Python contract checker tests passed.

With release Core SHA-256 prefix `d36075f1fdd4` and an isolated export of OmniKit `0e92d057`, `--require-p2` passed 62 tests, matching all ten scenarios. The [`--require-p4` check](DESKTOP.md#lead-contract-coverage) ran the same 62 passing cases and exited 1 for exactly the two missing P3 and three missing P4 suites on that older export. No live providers or app windows were used.

**P5 preparation · 2026-12-17.** Commit `b47807d6` added the [rehearsal](plans/lead/P5-e2e.md#core-rehearsal-before-integration) on `codex/lead-readiness`. This preparation changes only tests, fixtures, a CLI runner and documentation. The full offline Rust release suite passed 266 tests including 72 E2E tests, with the same six opt-in cases ignored. Formatting, Clippy in both dev and release profiles across all targets and features with warnings denied, and 14 Python contract checker tests passed. The P5 preparation `npm test` run passed 3,425 tests with 12 skipped and no failures.

`bash native/test-lead-journey.sh` ran `readiness::journey::from_discovery_to_human_decision` on macOS 26.6.2 (25G83), arm64, Rust 1.100.1 and Node 24.16.0. The private daemon (PID 28241, since stopped) used the same verified CLI double for Codex, Claude and agy. Core SHA-256 `d36075f1fdd47cb6e3c58c6172881ccf692d8d50d48137b694aed9c5a2de956a`. Fixture SHA-256 `e7e6c7c79989ed74c3ba63c83c91a194126db05c260f60f238e74b92097c834d`.

The test discarded the plan-start response and recovered one run. An escalated question on one worker did not repeat the other worker's submission. The reviewer verified both merged changes and the scoped test. The run stopped at `awaiting_human` with the project unchanged. The wrapper rejected an empty Cargo filter result. A disposable negative control requiring missing scope evidence failed without a receipt.

**Desktop inputs for P5.** The UI owner supplied working changes on `agy/lead-execution-ui` at `0e92d057`. An isolated copy of `Package.swift`, `Sources` and `Tests` contains 202 files. The SHA-256 of the manifest of relative files in C sort order, one `shasum -a 256` line per file from the package root, is `bc2230e882d1548ebd122ff21645804b463416fb9d11db7641c4c0cf2422baac`.

A 39-file OmniKit patch from desktop base `a9789ff6` to that copy passed `git apply --check` against Core `9173030c`. No patch was applied. Keep the Core checkout's `LeadDesign.swift`, `LeadDesignTests.swift` and `RunDraft.swift` checks for NUL, exactly one reviewer and one to four workers. Recheck the final desktop commit before integration.

The isolated OmniKit copy built with Swift 6.4.2 and `swift build --build-tests -Xswiftc -warnings-as-errors`. With the release Core above, `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p4 "$kit"` passed 78 tests including 10/10 historical scenarios. All nine [Lead suites](DESKTOP.md#lead-contract-coverage) ran. Retry and execution passed 7 and 6 cases, discovery and its windows 6 and 4, design review and team windows 4 and 2, thread, dialogue and continuity windows 4, 4 and 2. The snapshot and the original package still matched the manifest after testing.

**P5A · 2026-12-17.** A disposable clone combined `b47807d6` and the 39-file desktop patch above. Neither branch was merged. [Tree `438d2352`](LEAD-E2E.md#candidate-identity) passed 266 Rust tests, 298 Swift tests with fixtures and 3,425 Node tests. Six opt-in Rust tests and twelve Node tests were skipped. Both `--require-p4` runs passed 79 cases including 10/10 scenarios. The extra design case comes from the combined checkout. The release Core hash matched the journey, contract runner and [local handoff](LEAD-E2E.md#local-handoff-and-cleanup).

**P5B · CLI only.** The [offline matrix](LEAD-E2E.md#p5b-offline-matrix) covers all eleven rows. L02–L10 passed at the client and service level. The continuous journey reached `awaiting_human`. No visible app was launched.

1. **Desktop owner** — verify the frozen pair and isolate the test app before launch. Walk the matrix in the visible app. Check L01 keyboard focus after answering and cancelling. For L11, check keyboard navigation, VoiceOver and the [240 pt resize discrepancy](LEAD-E2E.md#resize-reproduction-for-the-ui-owner) on expansion past 1199 pt.
2. **Core and desktop owners** — record the final desktop commit and compare manifests. Repeat affected checks if sources or binaries change. Keep P5B open until the visible results are recorded. P5C requires separate live authorization. No acceptance, merge, publication or release follows automatically.

Use [Graphify](../GRAPHIFY.md) in the intended worktree. Start with `scripts/graphify check` and `scripts/graphify explain v1.thread_timeline` here. On the UI branch use `scripts/graphify def retryRun`. Its client references cannot prove runtime support. Record each phase's revisions, commands, results, unresolved cases and next owner here.

## Lead P2–P4 · Offline Core readiness · 2026-12-16

Worktree `codex/lead-readiness` starts from `codex/lead-design` at `cc4dcba`. It adds test assets and a CLI sandbox. It leaves the production Rust protocol, Swift sources, P0 worktree and ten original scenarios untouched. See the [readiness guide](plans/lead/READINESS.md) for commands, scenario inputs and measurements.

- **Desktop owner after P0** — begin with [discovery](tests/lead/discovery.json), then [design and team](tests/lead/design-team.json) and [continuity](tests/lead/continuity.json). The 45 sample pairs use synthetic, normalized data. Verify mutations against a fresh service and its current versions. The sandbox uses local CLI doubles. Each printed home expires with its process.
- **Core checks** — nine default readiness tests passed three consecutive runs. They cover lost receipts, change races, authorization drift, two simultaneous questions, two concurrent CLI failures, checkpoint retention during replanning and paging through a restart. The separate 1,000 and 10,000 thread profile found search sensitive to library size. Keep long-transcript profiling open.
- **Verification** — from `native/`, `cargo test --locked --offline --release -j 3 -- --test-threads=2` passed 253 tests including 61 socket and CLI E2E cases. The six opt-in cases cover the library benchmark, the developer sandbox and four existing installed-version or release checks. Run the first two separately using the guide. Graphify indexes the added files. Its Swift parser reports partial extraction of `WorkspaceModel.swift` near line 204, so consult the file for UI work.
- **Joint check completed** — 39 targeted Rust tests passed. The Swift runner matched all ten scenarios across 52 passing tests, including seven retry tests and six D/E/F tests. Five additional temporary cases verified lost responses and missing capabilities. Desktop P2–P4 and P5 remain open.

## Lead P1 · Original Core evidence · 2026-12-16

Combined Core and OmniKit at `be92681` plus the P1 test changes. No production RPC or storage change. The desktop worktree at `c393179` was left separate. The release Core SHA-256 was `bceccc49bbf5ffd0c5cd7d976353bf08285ded799cb09ba62940341345430f64`.

- The [P1 commands](plans/lead/P1-contract.md) passed 30 targeted cases, up from 25. The full `cargo test --locked --offline --release -- --test-threads=2` passed 244, including 52 E2E. Four opt-in checks were ignored, covering installed CLI versions and pinned release or restore prerequisites. Formatting and release Clippy with warnings denied passed.
- With unchanged explicit settings a cancelled parent supplied one eligible checkpoint. Changing only the byte limit required a fresh call for that task. The P0 desktop defect remains independently reproducible on the original build. Policy retention is the client's responsibility on `v1.start`.
- `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh` passed 40 tests matching 10/10 scenarios. The kit contained neither `RustRetryPolicyTests` nor `RustExecutionTests`. The [runner](DESKTOP.md#lead-contract-coverage) checks those suites when their files exist and prints their counts separately. The Python checker passed seven tests.
- In a disposable archive of the same kit, the existing D/E/F probe ran as `RustExecutionTests`. The runner passed 46 tests including all six new cases. Replacing only the fixture task ID `tail` with `api_route` in a private copy also passed 6/6. The desktop owner has a tested copy and instructions at `$HOME/Documents/OmniKit-handoff-8e44904/P1-desktop.md` on the development machine. The desktop owner subsequently adopted this suite in `01ac3e25`.
- Swift's strict test build and ordinary package tests passed. The contract counts above come from the isolated runner with CLI doubles. No live provider sessions, app launches or candidate acceptance were needed.
- P2 can start from the verified discovery fixture once P0 is ready. For P3, use the latest reviewed assembly digest, keep approval separate, and recover an uncertain start using the original request. Two windows and a service restart must resolve to one linked run.

## Prior verification · 2026-12-15

**D/E/F desktop and review evidence · codex/lead-design · 2026-12-15.** The branch now carries the SwiftUI side of D/E/F on top of `01c5653`.
- **SwiftUI wiring.** `b278a01`, `cb66937`, `b8282ea`, `1d90cbf`, `2ca6496` and `dffd734` cover the following:
  - the execution policy section in the New Run sheet;
  - task proposals bound to their run;
  - CLI usage, reachable from every run stage;
  - task worktree diffs;
  - prefilling a new run from a run stopped by `worker_context_limit`.
- **Mirror branch.** `claude/lead-execution-ui` carries the same app commits without the Core changes. Keep the two branches in step.
- **Review evidence (`49af9df`).** Coordinated review evidence adds `file_diffs`: a unified diff of each merged file against the editors' starting inputs. Diffs are dropped, with `file_diffs_omitted` set, if they would push the evidence past 192 KiB. The candidate files are never trimmed. See [IPC](IPC.md#coordinated-development).
- **Reviewer read scope (`f009e19`, `cdac228`).** The New Run sheet can give the reviewer one read scope, for example the test file. Setting it switches the reviewer from `prompt` to `read`. The draft applies Core's path rule. A missing path stops the run at preparation, before any CLI call.

Evidence:
- `cargo test --release` passes and clippy reports 0 warnings.
- P15B matched 10/10 scenarios and the DEF probe passed 6/6.
- `swift test` passed 140/76/26 with a strict build.
- `npm test` passed 3437 tests with 0 failures.
- Two live coordinated runs used Claude Code and AGY (Codex was out of quota), and both reached the accept gate with tests passing 2/2. In the second run, on `49af9df`, the reviewer used `file_diffs` to confirm that `sum` was kept.
- The reviewer read scope was checked on screen with CLI doubles only.

- A third live run set the reviewer read scope to `test.js` in the app, with Core `cdac228`. Tests passed 2/2 and the review approved. The reviewer read `test.js`: it flagged that a worker summary misdescribed how the test imports `math.js`, and it no longer asked for the missing test.

Not done:
- Capturing a double reviewer's prompt. The provider sandbox refuses a logging wrapper, so only a Rust test covers that the scoped file reaches the prompt.

Runs were never accepted, and nothing was pushed. The full report is outside the repo at `~/Documents/DEF-screen-check-2ca6496/REPORT.md`.

**Development branch · codex/lead-design.** The OmniKit preview at `16cdc69` is followed by the [Rust discovery workflow](LEAD-DISCOVERY.md). Review the IPC capabilities and test on isolated service state. The pre-run SwiftUI controls remain a separate assignment. Keep `codex/native-integration` at `289f5ca` for P15C.

**Core follow-up · codex/lead-design.** [Thread continuity, passive CLI routing and opt-in worker questions](LEAD-CONTINUITY.md) extend `7fabf3c`. Keep private state separate from the P15C worktree. The desktop agent needs the new per-method checks, cursor handling and question controls before these features are available in SwiftUI.

**D and E · codex/lead-design.** [Execution policy and usage](LEAD-EXECUTION.md) extend `a5fc123`. Check `v1.execution_report` before sending a policy. The user can opt into critical path ordering, parallelism limits, task-specific editor inputs and per-worker prompt limits. Existing jobs keep their original semantics. The UI and live testing remain separate.

**F · codex/lead-design.** [Isolated task worktrees](LEAD-WORKTREES.md) extend `f4506e4`. Opt in through the execution policy. Use `v1.task_workspaces` for summaries and `v1.task_diff` for explicit source inspection. The existing provider sandbox and final review stay in effect. Keep this work separate from P15C.

**Integration branch · codex/native-integration.** The branch starts at `28d941b` with the LF2 Core correction from `7d4ded5` and the app and presentation contract from `ba48c66`. Keep the source worktrees separate. Read [the reconciled P15C report](P15C.md) and [SwiftUI brief](SWIFTUI-INTEGRATION.md). The desktop owner reported two bounded live successes on the previous build. The new build still needs offline app and accessibility checks.

**New Core behavior.** Read [terminal error codes and service refusals](IPC.md#terminal-error-codes). Test the `p08-multiple` and `p15-auth` goals with CLI doubles only. [Release checks](P16.md) and [support pins](SUPPORT.md) cover the previous candidate. Preserve them until a new build has independently reviewed evidence. No release approval.

**P15B complete.** Core `e2e2ac6` and OmniKit `166f8ea` matched ten scenarios across 39 passing tests in each of two strict runs. Swift verified the delivery receipt and stale base refusal. The second window refreshes its recovery action even when the parent cursor stays unchanged. Use the [contract runner](DESKTOP.md#offline-contract-check) to repeat the comparison after relevant changes.

**P15A update.** The [Rust release matrix](P15.md) passed three times on macOS. The [harness](tests/support/mod.rs) uses private service state, compiled CLI doubles and synthetic SQL. No production command, schema or protocol change. The release tests cover Node and TypeScript, two concurrent projects, recovery and lost receipts. The production daemon retains its ordinary sandbox. See the [offline limits](P15.md#isolation-and-limits).

**P14 update.** Read [project memory, upgrade instructions and SwiftUI prompt](P14.md) and [IPC](IPC.md#p14-project-memory-and-context-budgets). Back up an existing store before the v3 upgrade. The previous release refused a migrated disposable database. Notes reach the Lead only through explicit versioned selections. The release CLI exercised save, selection, chat, draft, context budget, quota recovery, tested output, deletion and replay using offline doubles. Byte counts follow the CLI encoding. Token counts remain estimates. No live provider prompts or desktop checks were used. A P12 sandbox probe timed out once in the full suite and passed on an isolated run and the full rerun without changing its timeout.

**P13 update.** Read [structural replanning and SwiftUI prompt](P13.md) and [IPC](IPC.md#p13-structural-replans). Interactive CLI coordination can opt into two human-approved structural changes per run. Keep the existing recovery and correction budgets. P6 replays approved changes and requests fresh child plan approval. A regular retry after structural approval needs fresh planning. Offline release checks for split and merge passed TypeScript compilation, Node tests, independent scripted review and source isolation. No live model prompts or SwiftUI checks were used. Desktop work remains separate.

**P12 update.** Read [local tool setup and SwiftUI prompt](P12.md) and [IPC](IPC.md#p12-local-tool-grants). Interactive CLI jobs can opt into one-shot read-only lookups. Verify the owner registry, Lead scope and exact pending gate. A tool-dependent retry needs fresh planning. Never reuse a grant or replay an uncertain call. Release CLI smoke tests with offline doubles reached awaiting_human for MCP approval, plugin approval and denial. No live adapters, provider prompts or SwiftUI checks were used. A daemon crash can leave a private executable copy and the 11-second fallback alarm is best effort.

**P11 update.** Read [quota waits](P11.md) and [IPC](IPC.md#p11-quota-policy-and-automatic-retry). Active CLI-only runs can opt into bounded waits on structured reset timestamps. Alternatives take priority. One required turn probes each provider at most once per run. Pause, disable, cancellation and restart are covered with short offline reset fixtures. Coordinated workers and required role turns are supported. Independent worker waits, real provider reset formats beyond the allowlist and SwiftUI rendering remain unverified or unsupported as documented.

**P10 update.** Read [live replies and steering](P10.md) and [IPC](IPC.md#p10-live-replies-and-steering). Claude text-delta fixtures drive bounded transient previews. Other providers retain final-only replies. A human can reserve an unstarted task and review a Lead-proposed instruction at a wave boundary. Replay requires human acceptance. Interrupted steered runs require explicit retry with fresh planning. Live provider compatibility and SwiftUI rendering remain unverified.

**P9 update.** Read [subagent cards](P9.md) and [IPC](IPC.md#p9-subagent-cards). Rust exposes source-free cards and attempts using graph and route replay. New task declarations provide unique paging cursors. Worker start and finish events share a turn ID. Reviewer failover stays inside a review attempt. CLI doubles verify reuse, reassignment and restart. Live providers and SwiftUI rendering remain unverified.

**P8 update.** Read [Interactive Questions](P8.md) and [IPC](IPC.md#p8-interactive-questions). Opt-in independent and DAG planners can request typed questions. Answers are validated and journaled before planning resumes. Restart preserves history and answer receipts. Pending clarification invalidates an older recovery plan. CLI doubles verify both planner paths without model prompts.

**P7 update.** Read the [conversation guide and SwiftUI prompt](P7.md) and [IPC contract](IPC.md#p7-ai-lead-conversations). Interactive runs support multi-turn Lead advice, keyed sends and paged history. The CLI fixture checks context, delivery and isolation without live model prompts. P8 adds Lead-initiated questions. Chat cannot approve work or steer active tasks.

**P6 update.** Read [crash recovery](P6.md) and the [IPC contract](IPC.md#p6-crash-recovery). Use `recovery-status ID` before `recover ID NEW_KEY`. A single explicit child preserves session settings and rechecks saved work. No automatic provider calls occur on daemon restart. Rehearsal and offline CLI doubles cover repeated crashes, approvals and corrections. The SwiftUI prompt is in P6.md.

**P5 update.** Read [post-draft tracking](P5.md) and the [IPC additions](IPC.md#p5-github-tracking). The terminal can refresh verified PRs, CI and review decisions or follow releases. The daemon exposes the latest recorded attempt and last successful observation separately. Only explicit CLI refreshes query GitHub for tracking. The SwiftUI prompt is in P5.md. Tests use offline doubles. Live GitHub refresh remains unverified.

**P4 update.** Read [GitHub draft instructions](P4.md) and [IPC additions](IPC.md#p4-github-draft-receipts). Only explicit terminal commands contact GitHub. The signed-in GitHub CLI can create one separately confirmed draft PR and draft release per run against existing remote refs. The service exposes local receipts only. No push, tag creation, merge or release publication is implemented. Verification used offline doubles and temporary Git projects. Live GitHub behavior remains unverified. The SwiftUI prompt is in P4.md.

**P3 update.** Read [local Git handoff and drafts](P3.md) and [IPC additions](IPC.md#p3-local-git-and-draft-handoff). The service exposes Git inspection and offline PR and release drafts. Only a human in a terminal can authorize one commit on a new local branch. The current checkout and staging stay unchanged. Branch creation, export, integration and publication are distinct. The P3 commands remain local. Tests use temporary repositories and CLI doubles. The SwiftUI agent has a separate prompt in P3.md.

**P2 update.** Read [project extensions and patch handoff](P2.md) and the [IPC additions](IPC.md#p2-extensions-and-ship). The native CLI now inspects skill availability, pins exact inputs, lists disabled MCP and plugin declarations and exports a selected patch to a new file. The separate SwiftUI adapter must preserve skill_pins on every round trip. The release rehearsal found 44 readable skills in this checkout and verified the Lead hash against the selected file. No live model call or project integration was needed.

**P1 update.** Read the [terminal guide](P1.md) and [IPC additions](IPC.md#p1-additions-for-history-topology-and-recovery). N6 exposes project history, graph topology and a filtered recovery timeline. N7 adds run-local CLI observations and opt-in fallback routes for the Lead and reviewer. The Swift worktree is maintained separately. Its adapter must preserve fallback_clis on preset and job round trips before using the new role routes.

**Resume here.** The Rust Core and macOS CLI can coordinate a multi-module feature through independent review. The latest checkout demo stopped at `awaiting_human`. Dynamic replanning and agent recovery are implemented for CLI-only coordinated jobs. The recovery exercises used offline CLI doubles. No integration has been authorized.

**Preserve the checkout.** Work on branch `3.2.0`. The Native Core was added after `9d43cdb`. Keep generated builds and local service state out of Git. Avoid cleaning unrelated untracked files. Commit or push only when the user requests it. Integration approval belongs to the user.

## User decisions

- Speak Vietnamese with the user. Write code comments and docs in English. Read the repository [working rules](../docs/HANDOFF-P7.md) before development. The older P7 and P8 instructions concern the Node CLI and Squad daemon. Keep their state and gates separate.
- macOS first, Windows and Linux later. Independent Rust Core with an existing SwiftUI design worktree. Keep the native interface and separate CLI verification path.
- Rust enforces permissions, scheduling, evidence and approval. A configurable AI Lead proposes work. Teams specify roles, providers, models, skills and scopes. The Core embeds stage guidance from the [Omni CLI SDLC registry](../templates/workflows/superpower-sdlc.md).
- Use signed-in CLI sessions only. Codex uses the ChatGPT session, AGY uses `gemini-4-hydrogen-low`, and Claude Code has been tested with `sonnet`. Keep all connections set to `cli`. Leave paid flags and API fallback off. A version probe cannot establish current login or quota.

## Where the implementation lives

| Area | Entry points and behavior |
| --- | --- |
| CLI and IPC | [core.rs](src/bin/core.rs), [service.rs](src/service.rs), [IPC contract](IPC.md). One writer owns a private Unix socket and SQLite database under `OMNI_NATIVE_HOME`, defaulting to `~/.omni-native`. |
| Teams and execution | [lib.rs](src/lib.rs), [context.rs](src/context.rs), [provider.rs](src/provider.rs), [engine.rs](src/engine.rs). The Lead, 1–4 workers and an independent reviewer use a frozen team snapshot. |
| Scheduling | [graph.rs](src/graph.rs). `coordinate` validates 1–16 tasks, unique IDs, complete write grants and acyclic dependencies. Ready tasks run in waves, one per worker at a time. `develop` retains one assignment per worker. |
| AI Lead chat | [conversation.rs](src/conversation.rs) bounds prompt history and [store/conversation.rs](src/store/conversation.rs) reads receipts and paged exchanges from SQLite. |
| Crash recovery | [session.rs](src/store/session.rs) reconstructs interrupted work and [engine_session.rs](src/engine_session.rs) checks the current inputs before reuse. |
| Project memory | [Note storage](src/store/memory.rs) and [context budget](src/memory.rs). The schema v3 migration and receipts stay inside SQLite transactions. Revalidate selections before Lead calls and recovery. |
| Structural changes | [replan.rs](src/graph/replan.rs), [replan_replay.rs](src/graph/replan_replay.rs) and [decision storage](src/store/replan.rs). Keep the live and replayed change sets identical. |
| Recovery | [recovery.rs](src/graph/recovery.rs), [checkpoint.rs](src/graph/checkpoint.rs). The Lead adjusts pending dependencies and executors. Core checks the frozen grants, exclusions, revision budget and checkpoint fingerprints. |
| Workspace | [manager.rs](src/graph/manager.rs), [workspace.rs](src/workspace.rs), [build.rs](src/build.rs). Each task receives a scoped in-memory snapshot and direct dependency summaries. Rust validates whole-file JSON, stages the merged candidate and runs the selected suite in a disposable workspace. |
| GitHub tracking | [tracking.rs](src/integration/github/tracking.rs) checks a verified target, records a bounded summary and guards against superseded refreshes. |
| GitHub drafts | [github.rs](src/integration/github.rs) checks remote refs and records attempts and verified drafts. [cli.rs](src/integration/github/cli.rs) runs the signed-in GitHub CLI and Git outside the project. |
| Local Git | [shipping.rs](src/integration/shipping.rs) verifies HEAD against the tested inputs, creates a commit with an isolated index after confirmation and reconciles the recorded ref on restart. |
| Evidence and approval | [replay.rs](src/graph/replay.rs), [store.rs](src/store.rs), [integration.rs](src/integration.rs). `graph ID` reconstructs the attempt from events. `changes ID` shows the diff. Only a human at a local TTY can authorize integration of the reviewed bytes. |

## Invariants and known limits

1. Each editor has 1–12 explicit targets. New paths have one owner. Exactly two editors can opt into an existing path through matching `shared_files` and existing grants. Dependency edges convey summaries without widening source access.
2. Shared writers use the same base. Core merges compatible line edits. Ambiguous changes get one resolution turn from the second authorized writer. A failed merge discards that task’s partial changes before recovery. Build, tests and review still need to catch semantic conflicts.
3. Keep original per-task outputs for retries. Give the reviewer the DAG, both original inputs for shared paths and a single merged candidate. Persist canonical final proposals grouped by worker. Mixing these formats caused the first two live failures described below.
4. Worker recovery has two revisions per run. The separate two-correction budget covers build, tests and reviewer feedback. The Lead selects correction roots. Core invalidates descendants and checks saved submissions before reuse. Restart marks unfinished jobs interrupted. Explicit same-team retries can reuse a partial first workspace. See [scope and limitations](README.md#dynamic-replanning-and-agent-recovery).
5. One selected test entry runs per job. Python and Node suites, a single Cargo package and TypeScript with the pinned compiler are supported. See [runner limits and integration caveats](README.md#compiled-project-support). SQLite contains plaintext source and diagnostics. Keep test state private and use disposable projects for experiments.

## Evidence from the last session

| Exercise | Result |
| --- | --- |
| [Three-provider smoke](examples/cli-sdlc/README.md) | Codex planned and reviewed. Claude and Gemini worked in parallel. This was a proposal workflow. Claude later reached a subscription limit. Check current availability before relying on it. |
| [Rust and TypeScript module runs](examples/modules/README.md) | Recorded CLI edits, builds and tests. A separate scripted Rust DAG regression exercises a real Cargo E0308 failure, correction and SQLite settlement. |
| [Coordinated checkout](examples/coordinate/README.md) | Run 1 misattributed merged bytes to both authors. Run 2 passed review but settlement rejected a formatting mismatch. Both bugs were fixed. Run 3 took 43 seconds with Codex and AGY. Pricing and Delivery ran together, Delivery resolved a same-line overlap, then Pricing composed checkout. Four candidate files passed compilation, 5/5 Node tests and reviewer approval. |

The [graph](examples/coordinate/graph.json), [event trace](examples/coordinate/activity.json) and [diff](examples/coordinate/review.diff) are portable evidence. Restart preserved the graph and diff. Resubmitting the same key returned run 3 without new model calls. Six original files retained their hashes and the proposed checkout file stayed absent. The test daemon was stopped. Run 3 belongs to a temporary demo database, never assume that ID in the default database.

## Resume and verify on macOS

Run from the repository root with Xcode Command Line Tools, rustup, Node and npm available. On a fresh setup, run `bash setup.sh` inside `native/` once to fetch locked dependencies and install the pinned TypeScript tools.

```sh
cd native
source "$HOME/.cargo/env"
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo build --locked --release
cargo test --locked --all-features -- --include-ignored
```

Expected macOS baseline is 187 passing tests across 117 library, 12 E2E, 50 lifecycle and 8 policy tests. The `p14_memory` filter covers 8 tests and `conversation` covers 6. The suite includes a CLI version probe and rebuilds recorded candidates without live model prompts. For a focused replay use `cargo test --locked rebuild_recorded_cli_batches`.

Optional read-only inspection from `native/` while the original temporary state still exists follows. If it has expired, use the portable evidence above.

```sh
demo=/private/tmp/omni-dag.HrmCgq
if test -f "$demo/state/core.sqlite3"; then
  OMNI_NATIVE_HOME="$demo/state" ./target/release/omni-core changes 3
fi
```

## Swift contract

[IPC v1](IPC.md) defines the shared contract. The SwiftUI worktree now has an opt-in RustSession and RustWindow in both executables. Use the [desktop runbook](DESKTOP.md) for offline tests and launch options. The [UI requirements](SWIFTUI-REQUIREMENTS.md) and [implementation prompt](SWIFTUI-PROMPT.md) cover the remaining UI work. Keep terminal integration separate. Plan gates, Lead questions, per-turn control, manual recovery, corrective review and reviewed candidate selection are implemented. Restart remains explicit.

## Recovery verification

Run `cargo test --locked --test lifecycle coordinate_cli_recovers` for an offline end-to-end exercise with three CLI protocol doubles. AGY reports quota exhaustion, the Lead changes task B's executor and prerequisites, and the successful sibling runs once. Real Node tests, independent scripted review, SQLite settlement and a service restart verify the diff and graph. The source project stays unchanged.

The Rust correction regression combines a simulated quota error and real Cargo E0308 diagnostics. Only the affected branch and its dependent task are regenerated. The explicit retry test reopens SQLite and checks changed grants, changed source and unchanged inputs. The earlier checkout artifacts still replay with their original shape.

The [opt-in checkout preset](examples/coordinate/recovery-team.json) permits both editors to act for one another. Real subscription limits and live model decisions during recovery remain unverified. A Lead or reviewer outage can switch to an explicitly authorized CLI in the same run. No backup is implicit. No automatic restart or API fallback is enabled.
