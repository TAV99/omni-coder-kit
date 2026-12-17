# Lead reliability · offline Rust audit

**2026-12-17.** The `codex/lead-hardening` worktree starts at `221bc0ad`. The [P5B pair](../../LEAD-E2E.md) remains in its own checkout. This audit changes tests, the synthetic provider, reporting and documentation. It keeps the existing RPCs, SQLite schema, execution policy and desktop code. The results do not certify the visible app, signed-in CLIs or distribution.

The findings below describe commit `9eece563`. See [G–J](HARDENING-FIX.md) for subsequent changes to recovery, search, prompts and probe counts.

## Reproduce

Use macOS with the locked Rust dependencies, Apple command line tools and Node available locally. The P15 delivery case needs the locked TypeScript tools. From this worktree's root run these commands.

```sh
npm ci --prefix native/tools --offline --ignore-scripts --no-audit --no-fund
bash native/test-lead-reliability.sh
/usr/bin/python3 -B -m unittest discover -s native/tests/support -p 'test_*.py'
```

The [shell entry point](../../test-lead-reliability.sh) calls the [runner](../../scripts/lead_reliability.py), which writes one JSON object to stdout. Check both the exit code and `status`. A missing or duplicate receipt, an unexpected skip, a failed test or a Core hash change fails the run. It discards raw Cargo output. For local diagnosis rerun an individual test with Cargo from `native/`. Keep raw failure messages local.

```sh
cargo test --locked --offline --release -j 2 --test e2e -- readiness::hardening:: --include-ignored --test-threads=1 --show-output
```

The wrapper uses this checkout's target, two build jobs, reduced priority and one Rust test thread. It removes inherited `OMNI_*` overrides, including fixture export and sample capture. Each [probe](../../tests/e2e/hardening.rs) uses a [private service](../../tests/support/mod.rs), a disposable project and verified CLI doubles. The ordinary E2E suite also covers P15, Lead wire samples, worker dialogue, fault injection and the continuous journey. The interactive sandbox and the earlier short-thread benchmark stay opt-in.

## Results and limits

The macOS arm64 release suite passed 271 tests with seven opt-in exclusions. The final reliability run passed 78 E2E cases, including 77 that overlap the ordinary suite and the separate long-transcript profile. All seven probe homes were removed. The probes recorded 75 synthetic CLI launches. The runner took 152.463 seconds including build time. Core SHA-256 was `c24affc9f72de5d34e035123972c06e618550f0a9553d45c3706934c6d161fcc`. These numbers apply to this separate local build. Keep the frozen P5B hashes in the original report.

### A · Long conversations

| Transcript steps | Hit p95 | Miss p95 | Concurrent miss p95 | Slower writer p95 | RSS sample | DB / WAL bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 200 | 0.208 ms | 0.705 ms | 1.075 ms | 1.203 ms | 6,576 KiB | 4,096 / 2,018,832 |
| 2,000 | 0.222 ms | 5.492 ms | 5.765 ms | 5.832 ms | 8,592 KiB | 4,386,816 / 4,474,352 |

Each size uses a fresh synthetic transcript and 21 samples per operation. The hit is in the oldest message. A miss scans the body. Each concurrent sample starts one miss and two renames on different threads at a barrier. Writer latency uses the slower of the two calls per sample. Timings include fixture preflight, IPC and local decoding. The timeline traverses a fixed cursor bound while new references arrive, then reads all 21 later updates once.

SQLite's current ASCII folding matched a case change in API. Changing uppercase Vietnamese Đ to lowercase đ did not match. Keep this limitation visible when interpreting search results. Compare against the [short conversations](READINESS.md#d--page-threads-and-measure-a-local-library) only with equivalent workloads. A single local profile gives no production latency guarantee.

### B · Bounded replanning

Three parallel or serial runs exhausted the worker recovery budget. Each recorded one completion for task A. Task B hit synthetic quota, moved to Backend and returned invalid output twice. The run stopped at `recovery_exhausted` after two revisions. Three further cancellations interrupted the Lead during replanning. No replacement or review ran after cancellation. Reopening the journal preserved the events and usage without another dispatch. The [coordination tests](../../tests/e2e/coordination.rs) separately cover simultaneous failures and competing answers. [Continuity](../../tests/e2e/continuity.rs) checks expired questions after a worker transfer.

### C · Crash boundaries

The two restart cases cover four restarts across design, team preview and the plan gate plus eight across a worker question, an active replan, review and the final human decision. Replaying a committed start returned the existing run. A stale approval or answer could not advance it. An interrupted active run acquired one interruption event. A reviewed candidate stayed at `awaiting_human`.

**Recovery boundary.** [Graph execution](../../src/graph.rs) joins the wave before [merge records a checkpoint](../../src/graph/manager.rs). A sibling can finish a CLI turn while another worker waits for input. Killing the daemon then left one `turn_finished` and zero `task_completed` events. [Recovery](../../src/store/session.rs) marks runs with worker questions `retry_required`. Budget for a repeated call on explicit retry. A finished turn alone cannot safely restore files. The same audit found one durable checkpoint during replanning and two during review. Preserving pre-merge outputs across a crash would require a separate design for validation, grants, pending questions and shared-file conflicts.

### D · Context and usage

Task context reduced worker input from 28,679 to 16,344 bytes, a 43.0% reduction for this workload. Estimated input fell from 7,171 to 4,087 tokens. In B, six replacement calls used 8,187 bytes in total. In E, the two worker calls after recovery used 2,824 bytes. The restored task contributed zero new calls.

The profile grants two files to an editor and adds 4,096 multibyte characters to one file. It compares the same three tasks using full and task-specific context. It reconstructs totals by role, provider and literal task ID from individual recorded attempts, including failed replacements. Each input estimate rounds UTF-8 bytes up to groups of four per call. Estimates are neither billed tokens nor remaining quota. A 1,024-byte cap blocked dispatch without charging a worker call. Replaying either start after restart did not trigger a new CLI invocation.

### E · Integrity and privacy

Four competing recoveries of one interrupted linked run produced one child. It required a new plan approval and reused task A's validated Git tree and file evidence. Only B generated worker calls in the child. A completion sequence from the parent failed in the child's diff request. The second project had neither a search hit nor feed items from the first. A reader pinned the timeline before approval, traversed the fixed pages during execution and caught up after restart. Its complete cursor list matched SQLite in order. The test also checked feed links, project ownership, private markers, terminal run states and workspace cleanup. Each measured fixture passed SQLite integrity and foreign key checks after the service stopped. The ordinary suite also rejects tampered workspace evidence and changed bases.

No temporary worktree directories remained after the sampled replan interruption. A crash during a Git staging operation can leave private scratch files as described in [worktree isolation](../../LEAD-WORKTREES.md#isolation-boundary). This test kills the daemon during replanning. It records the post-crash scratch count, rejects increases on normal recovery, verifies unchanged source digests and removes the entire fixture. It never cleans another service's files.

### F · Reading the report

The six new cases emit seven receipts, including two transcript sizes. `probe_cli_calls` counts recorded double launches across those seven fixtures only. Reported RSS is a single daemon sample per fixture before final shutdown. The database and WAL byte fields are file lengths then, not logical content sizes. Usage samples exclude pre-run chat and calls interrupted before accounting. They may differ from logged process launches. The [report tests](../../tests/support/test_lead_reliability.py) verify rejection of empty, skipped, duplicated, malformed, private or incomplete results.
