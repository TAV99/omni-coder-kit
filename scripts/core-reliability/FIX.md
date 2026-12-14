# Rust Core reliability fixes · offline verification · 2026-12-15

The isolated candidate cleared all three [baseline findings](README.md) in [run 1](fixed-1.json) and [run 2](fixed-2.json). Both used the unchanged [audit runner](audit.py) from `1237abe`. Its digest and the release binary digest are recorded in each result. The original P15C checkout, binary and SwiftUI worktree were kept separate.

## Changes

- A [provider owner](../../native/src/provider/guard.rs) holds the CLI process group and disposable directory. Losing its daemon pipe triggers cleanup. It can stop descendants without trusting a saved PID. In an additional two-daemon drill, both ran the slow worker fixture. Killing A interrupted its run and cleaned its worker and scratch in under a second. B stayed alive and finished with a fresh review.
- [Settlement](../../native/src/service.rs#L193) retries a failed terminal transaction outside the execution path. Controls close before retries. A persistent failure leads to an atomic interruption record, or a [restart signal](../../native/IPC.md#service-health-and-final-writes) if even that transaction fails. The trigger in the original benchmark rejected cancellation but permitted interruption. The separate Rust tests also reject both writes and check recovery.
- Health no longer waits for the database mutex. SQLite writer waits are bounded. [Project and history reads](../../native/src/store/activity.rs) use the existing indexes with separate filtered history queries and a paged active-run lookup. Protocol v1 and schema v3 remain in place.

## Results

Each column reports two observations in milliseconds. The history workload used 10,000 runs, 32,000 events and 100 projects. The four-reader test opened a new socket per request. Each churn workload used 200 start/cancel cycles on 20 projects.

| Observation | Baseline | Candidate |
| --- | ---: | ---: |
| Worker exit after daemon kill | 1,898.58 / 1,907.17 | 1.33 / 1.31 |
| Health during SQLite contention | 410.74 / 312.30 | 0.25 / 0.31 |
| Four-reader health p95 | 7.29 / 5.79 | 0.23 / 0.28 |
| Project list p95 | 8.59 / 6.20 | 1.16 / 2.40 |
| Filtered history p95 | 4.79 / 4.22 | 1.83 / 0.98 |
| Start through observed cancellation p95 | 66.67 / 68.27 | 62.65 / 65.44 |

Both candidate runs left zero worker scratch directories and admitted a new job on the same project after the injected settlement failure, before restart. Both passed checkpoint reuse, quota reassignment, journal migration, restore, pagination and lost-reply checks. Eight descriptors were observed at each churn sample. These timings are observations from one shared Mac. Some release tests ran concurrently. Scheduling can affect the first PID sample after SIGKILL, so the [Rust regression](../../native/tests/support/reliability.rs) also checks a one-second teardown bound.

## Reproduction

Use an isolated checkout with the existing offline dependencies, including the pinned TypeScript toolchain. Use the freshly built digest after verifying the artifact. This candidate was Core 0.1.0 for macOS arm64 with SHA-256 `0a751c29e2de8536f8a63ba11e75f12344f4b24e8cf4db229fa20c11920ede7d`.

```sh
cd native
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline --release --no-fail-fast -- --test-threads=2
cargo test --locked --offline --release --test e2e -- --test-threads=2
shasum -a 256 target/release/omni-core
/usr/bin/python3 -B ../scripts/core-reliability/audit.py --sha256 "$VERIFIED_SHA256"
```

Formatting and Clippy passed. The full release suite passed 193 tests (117 unit, 18 E2E, 50 lifecycle, 8 policy). One opt-in check of locally installed CLI versions remained ignored. The 18 E2E cases passed in all three runs, including the six new reliability cases.

This verification covers the Rust candidate and offline CLI doubles. The provider owner covers CLI turns and probes. It does not supervise API, tool or build subprocesses, or protect against simultaneous loss of the daemon and its owner. The health fast path still depends on a free IPC worker. No live service, Swift suite or GUI was exercised here. Repeat the matching P15B and P15C checks before adopting the new binary in the desktop app.
