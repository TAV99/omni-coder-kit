# Lead reliability K–P · offline verification and integration handoff

**2026-12-17 · codex/lead-hardening · base 99b76d60.** This work extends the [A–F audit](HARDENING.md) and [G–J fixes](HARDENING-FIX.md). The [P5B handoff](../../LEAD-E2E.md) remains on its frozen candidate. No SwiftUI source, RPC shape, database migration, paid provider or live account is involved. The [T3 Code design comparison](../lead-design-and-delegation.md) informed the checks for child identity, bounded permissions and the difference between waiting and completion.

## Reproduce from the repository root

Use the local Rust dependency cache, macOS command line tools, Node and the locked TypeScript tools described in [A–F](HARDENING.md#reproduce). Use this worktree's own target and run one suite at a time.

```sh
mkdir -p native/target
bash native/test-lead-reliability.sh > native/target/lead-reliability.json
/usr/bin/python3 -B -m unittest discover -s native/tests/support -p 'test_*.py'
cd native
cargo fmt --all -- --check
nice -n 15 cargo clippy --locked --offline --release --all-features --all-targets -j 2 -- -D warnings
nice -n 15 cargo test --locked --offline --release -j 2 -- --test-threads=1
```

Check the runner exit code and JSON status. The [runner](../../scripts/lead_reliability.py) checks the fixture digest before running Cargo, requires named tests, checks both session sizes and rejects an unexpected skip or missing, duplicate or malformed receipt. It compares the Core hash before and after the E2E cases and checks the fixture digest again. The `offline_core` report breaks down the total into routing, quota lifecycle, profiles and E2E. Only instrumented fixtures contribute to `probe_cli_calls`. Their cleanup checks run before emitting scalar measurements. Keep raw test failures local.

## K · Four workers and competing actions

The [four-worker fixture](../../tests/e2e/coordination.rs) puts Backend, Data, Frontend and Docs in one wave with three CLI doubles. Data and Frontend hit quota. Docs asks a required question. Backend completes independently. The Lead must wait for the decision before replanning. Killing the service during replanning preserves the prior answer receipt. Four simultaneous starts with one retry key yield one child. The child obtains a fresh plan approval and asks Docs again. Backend's original task incurs zero new calls. The two failed tasks each have one failure and one successful replacement. A second restart preserves both the events and the usage report.

A separate barrier races the human answer against cancellation. Either action may arrive first. The journal must agree with the receipt, keep the previously completed result, stop replacement dispatch and remain cancelled after restart.

## L · Evidence and interruption boundaries

The [checkpoint cases](../../tests/e2e/execution.rs) interrupt real disposable services at the plan and manual recovery gates. For adjacent events they truncate only a stopped fixture's journal to the durable prefix ending at `workspace_opened` or `task_reused`. These deterministic simulations avoid timing a process kill between adjacent writes. They do not simulate storage hardware faults.

- The latest child reconstructs the original Git evidence through successive interruptions with a single original worker launch. A mismatched digest before republication excludes the ancestor result.
- Removing or changing a republished checkpoint, its content, its Git evidence digest or the manifest digest causes recovery to fail closed. The tests restore each edited fixture row.
- A legacy completion without a checkpoint forces that task and its descendant to rerun. The independent task remains reusable. Treat `recovery_status.checkpoint_tasks` as candidates and use `execution_report.reused_tasks` for actual reuse.
- Changing the reviewer read grant, worker model or selected skill content invalidates the tested sibling. Existing graph tests cover shared outputs and their descendants. The sampled Git staging case checks for leftover scratch directories. A hard kill inside Git staging can still leave private temporary files.

## M · Routing, sign-in and quota

| Reproduced behavior | Current behavior |
| --- | --- |
| A Claude error with HTTP 401 and quota wording could be classified as quota. A typed rate-limit field could override the sign-in error. | A rejected sign-in takes precedence for the tested JSON results with exit status zero or one. |
| The post-reset worker probe mapped a login rejection to a generic worker failure. The run then reported `no_authorized_worker`. | The [same failure classifier](../../src/graph.rs) handles first attempts and [quota probes](../../src/graph/quota.rs). The run reports `auth_required`, keeps the completed sibling and stops replanning. |
| Replay used the wait ID alone for a claim and could count another retry under a different ID. | [Route replay](../../src/routes.rs) checks the original wait payload, including provider, role, task and reset. It rejects duplicate IDs, cross-provider endings, success without a claim and second claims for that provider in one run. An abort before a claim does not spend the retry. |

A passive registry read at the reset boundary removes the time block while leaving login and remaining quota unknown. The routing tests cover timeout, unavailable model, exact write grants, all providers exhausted, skipped providers across roles and the existing pause and restart paths. A failed role selection does not partly publish a roster.

## N · Long sessions

The [long-session probe](../../tests/e2e/hardening.rs) seeds 200 chat steps per primary thread, below the 256-version limit. The two sizes use 25 and 100 primary threads, plus a matching 200-step control thread in another project. Each size walks every primary timeline forward and each private history backward. It checks project separation, page boundaries, case-insensitive Vietnamese text, restart and replay of a lost receipt. A fork supplies the Lead with eight large recent pairs. The ninth would exceed the 32 KiB history budget. The CLI double verifies inclusion and exclusion in the actual prompt. No real provider is invoked.

| Primary steps | Hit p95 | Miss p95 | Timeline page p95 | History page p95 | Retry receipt p95 | RSS KiB | Database / WAL bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5,000 | 12.589 ms | 13.009 ms | 0.744 ms | 0.270 ms | 0.758 ms | 7,632 | 3,678,208 / 4,120,032 |
| 20,000 | 81.231 ms | 81.643 ms | 0.827 ms | 0.274 ms | 0.682 ms | 7,600 | 13,717,504 / 15,285,232 |

The final run above uses seven samples each for hit, miss and retry, so their nearest-rank p95 is the maximum. Page times cover all 50 or 200 timeline pages and all 500 or 2,000 history pages, including IPC and fixture checks. RSS is one daemon sample before shutdown. File lengths include the control thread and fork. The 20,000-step run had median hit and miss times of 52.173 and 52.735 ms. An earlier standalone profile measured p95 of 50.729 and 49.722 ms. Treat these as local observations.

Both sizes supplied the same 32,422 serialized history bytes, about 8,106 tokens for history alone using the byte estimator. Replaying the receipt seven times after restart did not increase the single synthetic Lead call. Paging and bounded history stayed small. Unicode search still scans bodies and lowercases matching candidates. Prioritize measuring an index or a bounded query cache against this profile before changing storage. Any such design must handle project isolation, content changes, archive and restore, and the privacy cost of another searchable copy.

## O · Lead decision audit

Five deliberately invalid [recovery decisions](../../tests/fixtures/p15.h) attempt to edit completed work, omit a failed task, introduce a cycle, add an unauthorized write or suggest a split when disabled. Each falls back to two scoped manual choices. An unauthorized reviewer cannot be selected. Dispatch stays blocked through the first valid choice. Only the final valid batch creates a revision.

The structural case checks both outcomes of a Lead-initiated split. Rejection retains the original graph. Acceptance replaces the blocked task and rewires its successor. Both preserve the completed task. Existing worker dialogue cases cover valid goal excerpts, peer veto and unresolved questions. These probes evaluate Core enforcement under scripted model replies. They do not measure a live model's judgment.

## P · Integration criteria

A local export of pre-hardening Core `221bc0ad` passed `p15_compatibility`, `p15_recover`, `lead_wire_contracts` and `from_discovery_to_human_decision`. The new runner requires these same four cases, all ten P15 scenarios and the three unchanged Lead wire fixture files. Its fixture digest is SHA-256 of sorted relative paths, each followed by a null byte and the binary SHA-256 of that file. Changing the baseline requires a deliberate contract review.

Keep the current P5B walkthrough on the frozen pair. When evaluating a new combined candidate, identify its hashes, rerun P5A with the exact desktop revision and rerun the affected P5B rows below. Never transfer a desktop pass to a different binary pair.

| P5B rows | Desktop verification on a new pair |
| --- | --- |
| L03, L06, L11 | Verify routing around quota, expired reset, failed sign-in messaging and the absence of a spurious worker reassignment. Retain L11 layout and accessibility checks. |
| L04, L05, L08 | Verify a single child for competing retries, independent completion during a pending question, a fresh gate and rejection of expired answers. |
| L07, L09 | Verify retained input limits, the blocked prompt, usage after reuse and on-demand diff evidence after restart. |
| L10 | Check Vietnamese search, project switching, a pinned timeline and no extra message on replay. |

L01 keyboard focus and the remaining visible checks belong to the desktop owner. No live P5C, delivery approval, merge or release decision follows from this report.

## Results on macOS arm64

- The final release suite passed 290 tests with zero failures and eight opt-in exclusions. The A–O runner passed 99 cases in 239.227 seconds. Four routing tests, two quota lifecycle tests and 91 E2E tests overlap the release suite. The two profile tests are additional. Ten instrumented fixtures recorded 92 synthetic launches and passed cleanup, SQLite integrity and foreign key checks.
- The full runner retained the G–J editor sample of 15,976 input bytes in task mode versus 28,679 in full mode. Its five rounds of competing retries still yielded 15 replay receipts, three reused tasks and three sibling launches.
- Formatting, release Clippy with warnings denied, 20 Python tests and the Graphify regression passed. All four comparison cases passed on both the old export and the current source. All 12 frozen P5B checksums matched. This is offline evidence only.
- Local release Core SHA-256 `de5a8683c91e5c22d97c7d7d4068c028d268de64600de06239cde80500f4d8c4`. Fixture digest `bd9ef3083a7e39ec1ac396715cc465a6c5eab72241fa86716892a080cb358eaa`. These identities are specific to the hardening checks and do not replace the P5B pair.
