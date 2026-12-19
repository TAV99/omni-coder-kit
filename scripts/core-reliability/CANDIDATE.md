# Release candidate audit · Core with extended screening · 2026-12-19

These runs pin the current P16 candidate. The audited binary is the release build of `c5228037` on `codex/worker-i4-integration`. It differs from the previous candidate `62985616` only by the extended credential screening in `native/src/context.rs`.

- Core 0.1.0, macOS arm64;
- SHA-256 `22d4effeecc6f7963ab30754f32ce4884fca775aa16ac81399eccf50c1fdc21d`.

The [audit runner](audit.py) is unchanged since `1237abe`, digest `99a5d4e4…`.

**Before the audit:**
- `cargo fmt --check` and Clippy with warnings denied passed.
- The full release suite passed 360 tests, with 0 failed and 8 ignored.
- A rebuild from the clean tree gave the same hash.

## Runs

| Run | File | Findings |
| --- | --- | --- |
| 1 | [candidate-1.json](candidate-1.json) | none |
| 2 | [candidate-2.json](candidate-2.json) | none |
| 3 | [candidate-3.json](candidate-3.json) | none |

The pin uses runs 1 and 2. Run 3 is kept as an extra sample.

## Observations

Each cell lists runs 1, 2 and 3. Values are milliseconds unless marked.

| Observation | `c9cf945` fixed runs | `62985616` | This candidate |
| --- | ---: | ---: | ---: |
| Worker exit after daemon kill | 1.33 / 1.31 | 1.34 / 4.03 | 1.41 / 1.34 / 3.94 |
| Worker exit after cancel | 26.6 / 28.5 | 33.59 / 33.89 | 29.08 / 31.42 / 59.86 |
| Health during SQLite contention | 0.25 / 0.31 | 0.62 / 0.68 | 0.60 / 0.82 / 0.53 |
| Health p95, 10,000-run history | 0.23 / 0.28 | 0.43 / 0.35 | 0.33 / 0.40 / 0.36 |
| Filtered history p95, 10,000-run history | 1.40 / 2.34 | 3.14 / 2.73 | 1.79 / 3.20 / 2.83 |
| Project list p95, 10,000-run history | 1.42 / 2.61 | 2.96 / 2.76 | 2.08 / 2.89 / 2.81 |
| Start through observed cancellation p95 | 62.65 / 65.44 | 67.05 / 67.40 | 68.19 / 66.53 / 66.32 |
| Daemon RSS after the large history (KiB) | 9,056 / 9,024 | 9,472 / 9,472 | 7,600 / 9,360 / 9,328 |

**Reading the table**
- The figures match `62985616` within the run-to-run spread, as expected for a change limited to text screening.
- Run 3's cancel exit at 59.86 ms is the slowest sample. The audit flags a worker only if it is still alive when the call returns or leaves scratch behind; neither happened in any run.

## Reproduction

```sh
cd native
cargo build --locked --offline --release
shasum -a 256 target/release/omni-core
/usr/bin/python3 -B ../scripts/core-reliability/audit.py --sha256 "$VERIFIED_SHA256"
```

## Previous candidate · `62985616` · 2026-12-19

These runs pinned the previous P16 candidate, `25071f4`. The audited binary is the release build of `2283af0c` on `codex/worker-i4-integration`. Its Core source is unchanged from `c9968f21`, and the I5B package and live trial 3 used the same executable:

- Core 0.1.0, macOS arm64;
- SHA-256 `62985616d4bca813498d2390880915d41f1ffbedca2c00ab6e3b40a44ef9441a`.

The [audit runner](audit.py) is unchanged since `1237abe`, digest `99a5d4e4…`.

**Before the audit:**
- `cargo fmt --check` and Clippy with warnings denied passed.
- The full release suite passed 358 tests, with 0 failed and 8 ignored.
- The binary hash was the same after the suite.

### Runs

| Run | File | Findings |
| --- | --- | --- |
| 1 | [candidate-1.json](candidate-62985616/candidate-1.json) | none |
| 2 | [candidate-flagged.json](candidate-62985616/candidate-flagged.json) | `worker_cleanup_crash` |
| 3 | [candidate-2.json](candidate-62985616/candidate-2.json) | none |

**Run 2.** The flag comes from a single sample taken immediately after SIGKILL of the daemon:
- The sleeping worker was still alive at that instant and exited 28.59 ms later.
- No scratch directory remained, and the run then recovered as `interrupted`.
- All other checks in run 2 passed.

That pin used runs 1 and 3. All three reports are archived unchanged in [candidate-62985616](candidate-62985616/).

**The flag reflects scheduling, not a regression.** To find out, the `worker_exit` case was repeated 30 times on each binary, in fresh daemons and alternating batches of 15 ([samples](candidate-62985616/crash-samples.json)):

| Binary | Alive at the first sample after SIGKILL | Slowest observed exit | Scratch left |
| --- | ---: | ---: | ---: |
| Candidate `62985616` | 3 of 30 | 31.53 ms | 0 |
| Pinned `c9cf945` (`0a751c29`) | 5 of 30 | 32.03 ms | 0 |

Both binaries show the same three exit times, at about 1.4, 4 and 30 ms. The two pinned `c9cf945` runs happened to sample the fast case. The baseline before the provider owner took 1.9 seconds. The [Rust regression](../../native/tests/support/reliability.rs) keeps its one-second teardown bound.

### Observations against `c9cf945`

Each cell lists run 1, then run 3. The `c9cf945` cells list its fixed runs 1 and 2. Values are milliseconds unless marked.

| Observation | `c9cf945` | Candidate |
| --- | ---: | ---: |
| Worker exit after daemon kill | 1.33 / 1.31 | 1.34 / 4.03 |
| Worker exit after cancel | 26.6 / 28.5 | 33.59 / 33.89 |
| Health during SQLite contention | 0.25 / 0.31 | 0.62 / 0.68 |
| Health p95, 10,000-run history | 0.23 / 0.28 | 0.43 / 0.35 |
| Filtered history p95, 10,000-run history | 1.40 / 2.34 | 3.14 / 2.73 |
| Project list p95, 10,000-run history | 1.42 / 2.61 | 2.96 / 2.76 |
| Start through observed cancellation p95 | 62.65 / 65.44 | 67.05 / 67.40 |
| Daemon RSS after the large history (KiB) | 9,056 / 9,024 | 9,472 / 9,472 |

**Reading the table:**
- Reads and contention are slower than `c9cf945`, about twice in the median of these samples. Every reading stays below 3.2 ms and far below the original baseline.
- The candidate adds run budgets, worker tools and CLI exit evidence. These observations come from one shared Mac and do not set a throughput target.
