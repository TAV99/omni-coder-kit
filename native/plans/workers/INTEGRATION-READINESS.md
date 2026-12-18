# I4 preparation · Core offline acceptance

Branch `codex/integration-readiness` starts at `251c5231`. This work is for a separate CLI checkout on macOS arm64. It adds test and operator tooling. The I2 protocol, product code, storage policy and reviewed P16 pins stay unchanged. Use a private worktree, its own Cargo target and disposable service homes. Do not point any of these commands at a user journal or the P5B handoff.

## A · Desktop contract gate

Run `bash native/test-swift-contract.sh --require-i3 apps/macos/OmniKit` on a disposable checkout with both the reviewed UI tests and the readiness runner. The runner builds and tests the package it is given. Avoid the UI owner's active checkout.

- Verify the seven [worker examples](../../examples/coordinate) first. Check the ten P15B scenarios, the shared window case, the original contract suites and all nine Lead suites through P4.
- Require all four passing xUnit results in `OmniCoreTests.RustWorkerPolicyTests`. The [I3 suite](I3-desktop.md) checks both `run` and `snapshot` for each of four policy fixtures in one parameterized test. The eight responses are coverage inferred from the reviewed assertions and four completed cases. The runner requires the exact four filenames reported in Swift Testing's temporary JSONL event stream, a successful test end and matching xUnit result. Swift 6.4 formats case arguments in the event message. A change to that format may require adjusting the parser. The temporary directory is removed on exit.
- Treat absent, skipped, misnamed or failed cases as missing evidence. The older flags remain available for previous clients. The I2 package is a negative control. It passed 79 tests, including 10/10 P15B scenarios, and failed the initial I3 gate with zero worker coverage. This says nothing about the ongoing I3 implementation.

### Draft check, separate from acceptance

On 2026-12-18 a read-only copy of the uncommitted I3 package on top of `251c5231` passed the strict Swift test build and the new gate, with 83 passing xUnit rows, all ten P15B scenarios and four policy cases covering eight responses. The reviewed `RustWorkerPolicyTests.swift` SHA-256 was `86a457b64dfc89ac85e83fc30d76d16cb74cfdb6971fbcbdc42fcd3d3beb5944`. The package fingerprint was `a744f52ee0e8775d403857806c49bac2efa106e23f84ba482cf9991166d9d979`. Reproduce it from the package root with the following command.

```sh
/usr/bin/find Package.swift Sources Tests -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a256 | shasum -a256
```

Repeat on the reviewed I3 commit. The desktop Release build and launcher checks used the I2 package. No window or live provider was opened.

## B · Branch reconciliation

Use the [five-file review and six sign-in regression tests](INTEGRATION-MERGE.md). Repeat with current revisions after I3. Do not promote pre-merge evidence to a merged build.

## C–F · Reproduce locally

Use a clean checkout with the locked Rust crates, Node dependencies and compiler toolchain available locally. From the repository root, build the working Core and a separate pre-W7 reference from the target branch. The export contains the prior Rust sources and its embedded template. Keep the temporary export private. The reference is for this migration drill only.

```sh
set -eu
set -o pipefail
umask 077
export PATH="$HOME/.cargo/bin:$PATH" CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="$PWD/native/target"
work="$CARGO_TARGET_DIR/readiness"
mkdir -p "$work"
npm ci --offline --ignore-scripts --no-audit --no-fund --prefix native/tools
(cd native && nice -n 15 cargo build --locked --offline --release --bin omni-core)
old=$(mktemp -d "$work/source.XXXXXXXX")
git archive 7d4ded537d9e2a31c6133a4393abf818017de882 native/Cargo.toml native/Cargo.lock \
  native/src templates/workflows/superpower-sdlc.md | tar -xf - -C "$old"
(cd "$old/native" && nice -n 15 cargo build --release --locked --offline \
  --target-dir "$work/prior" -j 1 --bin omni-core)
shasum -a 256 "$CARGO_TARGET_DIR/release/omni-core" "$work/prior/release/omni-core"
```

Review the hashes and set `CORE_SHA` and `PRIOR_SHA` to the expected lowercase SHA-256 values. A local hash identifies the tested executable. It supplies no signature or distribution approval. Keep the checkout and binaries stable throughout the run. Use a fresh output directory and inspect exit codes before using any JSON.

```sh
out=$(mktemp -d "$work/results.XXXXXXXX")
runner=native/scripts/integration_readiness.py
for mode in stress storage profiles soak candidate; do
    set -- "$mode" --sha256 "$CORE_SHA"
    if [ "$mode" = storage ]; then set -- "$@" --prior-sha256 "$PRIOR_SHA"; fi
    /usr/bin/python3 -I -B "$runner" "$@" > "$out/$mode.json"
done
```

- **C** runs seven named E2E checks in series three times. The [new recovery test](../../tests/e2e/worker_readiness.rs) forces the agy double to exit on its second operation. It preserves A's receipt, interrupts Core, drops the recovery acknowledgement, approves the child plan and sends B to Backend. Replaying after a second restart must preserve events, workspace proofs and launch counts. Other cases cover quota, interrupted publication, corrupt receipts, four workers and sign-in refusal.
- **D** opens a copy of a synthetic prior v3 database twice with the new Core and restores a separate pre-upgrade backup with the older binary. It exercises v2 migration and rejects corrupt, newer and write-limited fixtures. A separate W7 drill verifies hashes and byte counts for two runs, backup and restore, pending and rejected decisions and replay with zero new launches. Never open an opted-in W7 journal with the older binary.
- **E** samples search at 200 and 2,000 steps, then sessions at 5,000 and 20,000 steps. The 10-minute soak uses one disposable daemon, a quota handoff and ten two-project cancellation bursts per minute. It checks resource growth, health latency, the original snapshot, cleanup and the stopped journal.
- **F** exercises the existing release matrix, including 12 P15 tests, four project slots, refusal of a fifth, recovery, one child under concurrent retries, service identity and cleanup. The combined runner sets `distribution_ready: false` in its output. The P16 release verifier still requires reviewed source and binary pins.

## Selection and rollback

Before selecting a candidate, freeze both commits, the actual Core and app executable hashes, build configuration, macOS version and test receipts. Repeat A–F on the resolved source. Repeat P5B on the same pair, including keyboard, VoiceOver, resizing, multiple windows, reconnect and project switching. Record any separately approved live checks against their actual builds. Review and rotate P16 evidence only after independent verification. Follow [the operator guide](../../RELEASE.md) for signing, installation, migration, rollback, notarization and the release decision.

For W7, track database, WAL and backup sizes separately. Count artifact storage by retained run, including rejected and interrupted work. Before an upgrade, quiesce the service and verify a consistent pre-W7 backup. For rollback, restore to a separate home and verify prior receipts. Never delete individual bodies or truncate a live WAL. A future retention design should preview reclaimable bytes and dependencies and require an explicit decision before deleting complete run histories. See [retention and rollback](../../WORKER-ARTIFACTS.md#retention-and-rollback).

## Observations · 2026-12-18

Test host macOS 26.6.2 arm64. Source HEAD `251c5231` with the readiness additions. The local executable SHA-256 was `bd4095abcd96ede17cb31171d3b38d2286082f74106848eb098b9aea54581ffb`. This differs from the I2 delivery and the production verifier's reviewed hash. The harness checks the actual input fingerprint and binary before and after each command. The first profile run overlapped a test edit and returned no usable result. The repeat used the final input fingerprint. The four Core reports with input fingerprint `8ed84aa4…` predate a final change only to the Swift result parser and its Python test. That change rejects two contradictory end events. The Swift check was repeated separately with the hardened parser.

| Check | Outcome |
| --- | --- |
| [Recovery stress](../../evidence/integration/stress.json) | Three consecutive rounds passed all seven named tests each. The new process-exit case preserved the W7 receipt and child run across restart, replay and reassignment. |
| [Storage](../../evidence/integration/storage.json) | Prior build `7d4ded53` restored two runs and 59 events. Two additional W7 runs each used two source files totaling 440,056 bytes. All eight bodies survived restart and restore, including those from the rejected run. Their total was 1,761,360 bytes. WAL samples grew from 127,752 to 3,003,512 bytes. The stopped backup occupied 1,916,928 bytes. |
| [Profiles](../../evidence/integration/profiles.json) | At 20,000 steps across 101 threads in two projects, p95 timeline was 0.900 ms, replay 0.374 ms and Unicode search hit 60.009 ms. The same search at 5,000 steps took 15.325 ms p95. Seven samples per session size justify further measurement before changing indexing. |
| [Timed soak](../../evidence/integration/soak.json) | 600.04 seconds, 210 runs, 1,379 events. Ten quota handoffs reached human review and 200 cancellations settled. The 200 health reads had p50 0.162 ms, p95 3.105 ms and max 11.912 ms. No timeouts. Each of the eleven idle samples had seven threads and eight descriptors. Idle RSS ranged from 2,240 to 5,168 KiB. Cumulative daemon CPU time ended at 0.73 s. |
| [Candidate](../../evidence/integration/candidate.json) | 12 P15 cases passed. No surviving provider processes, service sockets or timeouts. The wrong SHA-256 negative control failed before exercising the binary. The unchanged P16 verifier refused the current inputs. No release artifact was staged for distribution. |

**Unresolved intermittent failure.** The first stress invocation reported `worker_merge::worker_merge_discards_bad_receipts_and_transitive_dependents_only` as failed during concurrent local verification. Only the case name survived in the filtered log. Five isolated repeats and two full three-round invocations then passed with the same Rust tests and Core hash. The linked stress report records the last invocation. No assertion, deadline or product logic was changed to obtain this result. The cause remains unknown. Repeat this case on the final pair and retain the private failure trace locally if it recurs.

The timed sample began before the combined CLI was complete. It called the existing `soak.exercise` through an isolated Python invocation with the same staged binary, fixture checks, ten-minute duration, socket cleanup and final digest check. Its original report omits the later wrapper's input fingerprint, source HEAD, mode and distribution fields. It cannot authorize release. The soak overlapped other local checks. The figures are observations on a shared machine, with no claim about production throughput or long-term growth.

The explicit `diagnostic_checks.py --real` case requires the original reviewed P16 inputs. It refuses this branch at the input check. Run the default offline diagnostic tests from `native/` with `/usr/bin/python3 -I -B tests/support/diagnostic_checks.py`. The launcher checks use a local desktop Release build at `native/target/desktop` and a disposable home. They never open a window.

For failures, preserve the failed test name and reproduce it in a private terminal with `cargo test --release --locked --offline --test e2e -- --exact NAME --test-threads=1` from `native/`. Inspect full local diagnostics there. Exclude raw provider output, private paths and source from shared evidence.
