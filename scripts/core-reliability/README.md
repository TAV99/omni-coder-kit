# Offline Rust Core reliability audit · 2026-12-15

**Baseline at commit `1237abe`.** The offline audit identified two high-priority faults and one medium-priority contention risk. [Follow-up measurements](FIX.md) cover the isolated Rust candidate. Keep the [P15C desktop run](../../native/plans/P15C-full-application.md) on its existing build until the desktop owner is ready to revalidate the changed Core.

## Scope and reproduction

[Run 1](run-1.json) and [run 2](run-2.json) use the [P15 release artifact](../../native/P15.md), Core 0.1.0 on macOS 26.6.2 (25G83), arm64. Checkout HEAD was `6fe6860`. Last change under `native/src` was `72c5e79`. The artifact identity comes from its digest. No rebuild, Swift invocation, production-state access, live provider, integration or publication was part of this audit.

Run from the repository root with Apple Command Line Tools, Python 3.9+ and Node (tested with 24.16.0) installed. Use an unprivileged account and the prebuilt release. For a subsequent build, substitute its independently verified digest.

```sh
cd native
/usr/bin/python3 -B ../scripts/core-reliability/audit.py \
  --sha256 97557b0605ed6d671cb50a232f69ea73bde81ea7d51650e5d941954cd754a4d8 \
  > /private/tmp/omni-audit-result-$$.json
```

[The runner](audit.py) emits a JSON report on stdout. Exit 1 with a complete report means it observed findings. Exit 0 means no flagged observations. Exit 2 indicates an incomplete run or invalid invocation. The settlement fault, unsupported schema and malformed journal deliberately exercise error paths on stderr. Never treat an empty result as a pass.

- Each run copies and verifies the executable, lowers scheduling priority, and creates owner-only disposable directories. Each case has its own HOME, provider config, TMPDIR, SQLite journal and Unix socket. Health must identify the subprocess launched by the runner. Only the owned daemon receives a kill signal.
- The harness compiles the [P15 doubles](../../native/tests/fixtures/recovery.c), checks their imported symbols against the [Rust harness](../../native/tests/support/mod.rs), and checks the local provider bytes and permissions before each launch. Coordinated runs use these binaries and a fixed local Node test. Other jobs use rehearsal. No provider credentials are passed. Isolation depends on verified executables and synthetic inputs. No packet capture was performed.
- The runner checks source contents, waits for logged double PIDs to disappear, and removes its private directories. Scratch residue is counted **before** harness cleanup. Database fault injection targets only the disposable service. Never run the trigger or lock experiment against a user journal.

## Findings and proposed regression checks

### High · Core exit can leave a provider running

The scripted worker for task A sleeps for two seconds. Normal cancellation stopped the process before the run reached `cancelled` and left zero scratch directories. Killing the disposable daemon during the same worker left the provider alive, then one scratch directory remained even after restart. The worker exited on its own. The experiment does not bound the lifetime or quota usage of a real CLI.

The original [provider execution](../../native/src/provider.rs#L547) created a process group and relied on the [parent's error path](../../native/src/provider.rs#L588) to terminate it. SIGKILL bypassed that path and the [temporary directory destructor](../../native/src/lib.rs#L231).

**Proposed fix.** Supervise provider groups with a process that detects loss of its parent through a private pipe. Clean only verified per-run scratch directories after the group has exited. Avoid terminating a process based on a persisted PID alone. Test a long-running double, a descendant holding open pipes and a simultaneous unrelated project. Require bounded teardown and zero residue across restart, while leaving the other project intact.

### High · A failed terminal write leaves a project unavailable

An audit-only SQLite trigger aborted the transition from `cancelling` to `cancelled`. After removing the trigger, `health.running` was zero while the journal still read `cancelling`, the project listed an active ID and another start failed. A clean restart marked the row `interrupted` and a new job succeeded. This simulates a write failure. Disk exhaustion and power loss were not exercised.

The original [settlement path](../../native/src/service.rs#L193) logged the failed transaction and removed the in-memory control. [Health](../../native/src/service.rs#L232) counted controls, while the [unique project index](../../native/src/store.rs#L333) still covers the unsettled row. [Startup](../../native/src/store.rs#L339) reconciles it.

**Proposed fix.** Keep explicit pending settlement state. Retry transient failures with bounded backoff outside the service mutex. Recheck the journal before retrying and commit the terminal state and event exactly once. Surface persistent failure as degraded service with a recovery action. Test both a single rejected write and a persistent failure. Require a truthful active count and project availability after a successful retry.

### Medium · Database waits also delay health checks

A disposable second SQLite connection held a write reservation for about 350 ms. A start request waited for it. A health request sent 50 ms after the start was still pending 300 ms later. Both calls completed after release. This is contention with an external writer, an artificial case outside the normal single-writer design. No permanent deadlock was observed.

[Dispatch](../../native/src/service.rs#L221) holds shared state across database work. The [projects query](../../native/src/store/activity.rs#L72) also groups the entire history before limiting results. The measurements below show how read latency changes with history size.

**Proposed fix.** Keep health responsive with a small, consistent state snapshot. Bound SQLite waits and measure lock hold time before restructuring reads. Profile the project summary and the optional project filter separately. Retest with the same lock duration and verify that a committed start remains replay-safe, with no second writer or stale active count.

## Measured results

All time values below are milliseconds. Each IPC request used a new Unix socket. Timings include connection, encoding, service work, response and Python decoding. Each distribution uses nearest-rank percentiles. Single-client and four-client read phases each took 100 samples per method with 4 ms between calls per client. The four clients queried projects, filtered history, health and snapshot. Each audit therefore measured 1,600 read calls across the two database sizes, in addition to mutations, polling and replay.

| Measurement | Run 1 | Run 2 |
| --- | ---: | ---: |
| Normal cancel to observed worker exit and cancelled state | 32.26 | 28.54 |
| Daemon kill to observed worker exit | 1,898.58 | 1,907.17 |
| Health during artificial writer contention | 410.74 | 312.30 |
| Start through observed cancellation, p95 of 200 | 66.67 | 68.27 |
| Projects p95, 100 runs | 1.15 | 1.51 |
| Projects p95, 10,000 runs | 8.59 | 6.20 |
| Health p95 under four readers, 100 runs | 0.97 | 1.07 |
| Health p95 under four readers, 10,000 runs | 7.29 | 5.79 |
| Unfiltered history p95, 10,000 runs | 1.76 | 1.80 |
| Large v2 journal launch through first health response | 31.90 | 36.84 |
| Replay 2,003 events from large journal, 251 pages | 18.23 | 17.56 |
| Timeline for those events, 41 pages, sum of request times | 24.88 | 18.88 |

The 25 ms polling interval contributes to observed cancellation, startup and worker exit times. The two journals contained 100 projects each, with 100 runs and 2,300 events or 10,000 runs and 32,000 events. Most history rows were seeded directly in SQLite. The 200 start/cancel cycles per run were real IPC mutations on rehearsal jobs, in batches of four across 20 projects. This is a bounded stress test on one shared Mac. It does not establish sustained throughput, peak RSS or a release latency target.

| Daemon resource samples | Run 1 | Run 2 |
| --- | ---: | ---: |
| Churn RSS, first → last (KiB) | 6,304 → 6,480 | 6,000 → 6,256 |
| Churn CPU time delta (seconds) | 0.32 | 0.38 |
| Large read workload CPU time delta (seconds) | 1.78 | 1.60 |
| Large read workload RSS, first → last (KiB) | 7,952 → 7,472 | 7,984 → 7,872 |
| Open descriptors at each of six churn samples | 8 | 8 |

CPU is cumulative process time from ps, excluding child processes. RSS fluctuated. The short samples cannot rule out a slow leak. A longer soak with repeated idle intervals and allocation profiling belongs on a dedicated machine.

### Checks satisfied in both runs

- Four clients racing a keyed start received one run. Changed input, a simultaneous second run on that project, a fifth active job and stop during work were refused. Replay still worked at capacity. Five sets of concurrent pause/resume requests produced exactly five pairs of events. A paused approval and stale v1 approval failed. One of four v2 approvals won.
- Concurrent chat, a committed reply discarded after the first byte, and 12 immediate disconnects resulted in 14 distinct messages and 14 answers. In each sample one of the 12 immediate sends was already saved at retry. A client must preserve its key and payload until the outcome is known.
- After a crash at the recovery gate, four keyed recovery calls produced one child. A different key was rejected. Task A was reused, B was reassigned and the child recorded one fresh test pass and one review approval. The parent event cursor stayed unchanged. Refresh recovery status separately. Automatic quota recovery in another job kept A at one attempt and moved B from Frontend to Backend.
- Migration from v2 to v3 preserved full ordered run and event fingerprints. History and project cursors covered every seeded row without duplication. The large journal retained a note receipt across abrupt restart. A stopped SQLite backup restored into fresh state preserved one note, its receipt and both fingerprints. Integrity and foreign-key checks passed. Future schema v4 and an invalid file were rejected without modifying the files.
- No Critical or Low finding was identified in this scope. The restore check used the same release twice. An old-binary rollback, signed distribution, GUI behavior and accessibility remain outside this audit.

## Proposed P15C live preflight · pending separate authorization

1. Review the desktop offline report, resolve the two high-priority issues and repeat affected Rust, contract and application checks against matching digests. Preserve the offline baseline. Leave [P16](../../native/plans/P16-production-readiness.md) open.
2. Obtain explicit permission for one named subscription CLI, model, synthetic project and quota budget. Verify the billing mode and version first. Use private service state, a dedicated test profile and no API credentials, fallback providers, external tools or GitHub access.
3. Proposed scope is one interactive happy-path run with one worker, one reviewer and a five-minute wall-clock limit. Allow one plan approval. Stop on unexpected retries, extra requests, quota warnings, a billing mismatch or a timeout. A time limit does not enforce a token cap. If a hard provider budget is required, verify it before dispatch. Keep failure and quota simulations offline.
4. Record only build identities, elapsed time, attempt counts, terminal state and cleanup. Verify evidence and unchanged source before stopping the owned service. No integration, commit, push or publication. CLI evidence alone cannot close the desktop journey.
