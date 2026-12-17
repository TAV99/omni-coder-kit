# Lead reliability · Core changes after the offline audit

**2026-12-17 · `codex/lead-hardening`**. The [A–F baseline](HARDENING.md) is commit `9eece563`. Reproduce the follow-up with the [same CLI runner](../../test-lead-reliability.sh) in the hardening worktree. Use disposable fixtures only. The P5B desktop handoff stays on its existing build. The RPC names, payload shapes and SQLite schema version stay the same.

## G · Keep an independent sibling's output

The regression started with two workers. A waited for a single-choice answer while B returned a valid file. On the baseline the open wave produced no completion for B. The regression timed out waiting for that event.

With worker questions enabled, each parallel worker reads the same frozen wave inputs. After output validation and optional isolated Git staging, the [scheduler](../../src/graph.rs) serializes independent merges into a separate workspace. A committed `task_completed` can therefore precede the answer. A finished provider turn alone proves nothing about its files. A task writing any shared destination still waits for ordered conflict resolution. Later waves, failure handling, tests and review wait for the current wave to finish.

### Retry contract

1. After interruption, `v1.recovery_status` still reports `retry_required` for worker dialogue. Its list of directly recoverable tasks stays empty. `v1.recover` and late answers cannot resume the old request.
2. Start a child with `v1.start`, a fresh key, the interrupted run as `parent` and matching settings. [Store](../../src/store/session.rs) considers incomplete first attempts only. Require the same goal, project, test, team, grants, notes, policy and question and recovery settings. Exclude handoff sharing, local tools, paid execution, cancellation, steering, planning questions, requested plan changes and applied graph revisions.
3. The Lead plans again. Core compares the full ordered task list and workspace base. A fresh planning clarification or a subsequent plan revision drops the candidates. The new approval gate still precedes dispatch.
4. [Checkpoint selection](../../src/graph/checkpoint.rs) excludes every task that asked a question, even if it received an answer. Shared writers, reassigned executors and descendants of excluded tasks also run again. Reuse still requires matching input fingerprints and reused prerequisites. A checkpoint in the opening manifest is a candidate. Count actual reuse from `task_reused` or `execution_report.reused_tasks`.
5. Git workspaces are staged again. The child has its own task evidence, tests, reviewer and human decision. No stale answer, private dialogue, scratch directory or approval is carried forward.

The [Git case](../../tests/e2e/hardening.rs) checks a new Lead call, one B launch across both runs, equal tree and file evidence, zero B calls in the child's report, fresh review and a second restart. A separate case answers A before interrupting B and requires both workers to ask again on retry.

## H · Search Vietnamese text

The [discovery query](../../src/store/discovery.rs) keeps the project identity, active or archived filter, descending ID cursor, 50-row limit and 200-byte input bound. A connection-local SQLite function uses Rust lowercase for non-ASCII queries, including titles, stored discovery chat and design JSON. The search term remains a bound parameter. ASCII queries keep the SQLite fast path. Matching is literal and accent-sensitive. There is no normalization across composed and decomposed representations.

The baseline returned no title for `điều PHỐI 100%_api`. The new case finds both titles, pages through them, archives one and checks the separation after restart. Long-transcript probes also test uppercase and lowercase matches in the oldest message and reject an unaccented substitution.

## I · Reduce task-specific worker input

The [snapshot filter](../../src/graph/schedule.rs) consumes the in-memory JSON value directly. Editing workers in `worker_context: "task"` omit empty dispatch failure, dependency, prior attempt and feedback sections. Nonempty sections, skill material, ownership and output restrictions remain. Full context, read-only tasks and default settings retain their existing prompt format.

| Three worker calls | Input bytes | Estimated input tokens | Removed snapshot bytes |
| --- | ---: | ---: | ---: |
| Full | 28,679 | 7,171 | 0 |
| Task on A–F | 16,344 | 4,087 | 12,335 |
| Task on G–J | 15,976 | 3,996 | 12,335 |

The 368 additional bytes saved come from empty prompt sections. The separate [execution regression](../../tests/e2e/execution.rs) verifies this exact difference. The downstream fixture still needs its prerequisite contract. The meter counts actual prompt bytes, retains per-call token rounding and refuses an oversized input before launch. These estimates apply to the synthetic workload only.

## J · Competing retries across restarts

The stress case sends four concurrent same-key starts in each of five rounds. Every round has exactly one new child and three replay receipts. The first two rounds reuse B. A changed byte limit forces a new call in round three. Round four reuses the new result. A source edit forces another call in round five. The final cancellation and sixth restart leave no live answer or approval. The test verifies the external edit before restoring its own fixture. It checks usage, launch counts, SQLite integrity, foreign keys and fixture removal.

The [report allowlist](../../scripts/lead_reliability.py) requires both retry cases, the Git case, the Unicode case and the original probes. The `stress` receipt contains only integer restart, replay, reuse and sibling call counts in addition to standard resource measurements.

## Verification on macOS arm64

The release test run passed 276 tests with seven opt-in exclusions. Formatting, Clippy with warnings denied, 18 Python checks and the Graphify regression passed. The Node runs before the A–F commit each passed 3,425 tests with 12 skips.

The offline reliability runner passed 82 cases in 150.899 seconds. Of these, 81 also ran in the release suite. The separate long-transcript case adds two measurements. The eight reporting fixtures recorded 90 synthetic CLI launches, passed database integrity and foreign key checks and removed their temporary directories. Core SHA-256 was `003396e13de298334c99c893811871d83481ca77ee7afc0ad69c65d99003b110`. The 12 checksums on the separate P5B handoff still matched. These checks cover Core and local doubles only.

| Transcript steps | Hit p95 | Miss p95 | Concurrent miss p95 | Slower writer p95 |
| ---: | ---: | ---: | ---: | ---: |
| 200 | 0.301 ms | 0.880 ms | 1.254 ms | 1.610 ms |
| 2,000 | 0.276 ms | 6.056 ms | 6.607 ms | 6.815 ms |

Each row uses 21 samples. The hit uses Vietnamese text in the oldest message. The miss uses an ASCII query. A miss still scans stored bodies and takes longer on larger transcripts. These timings do not estimate a full Unicode miss or establish a latency guarantee. The six replacement calls used 7,869 input bytes and the two calls in the linked recovery used 2,630 bytes. The stress receipt recorded 15 replayed starts, three reuses and three B launches including the original.
