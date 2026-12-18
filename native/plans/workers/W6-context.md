# W6 · Adaptive worker context implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Keep useful task context within the approved provider budget over repeated calls.

**Architecture** — Build a deterministic prompt from required instructions, approved selections, verified source ranges and compact history. Meter the actual CLI envelope and use existing usage reporting.

**Stack** — Rust 2024, Cargo offline, CLI fixtures, Git and the native service.

## Entry and constraints

Start from W5 bounded provider loop. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Review any new contract before enabling it. Preserve legacy behavior for clients that omit it. Keep desktop work separate.

## Files and interfaces

- Inspect `src/usage.rs`, `src/memory.rs`, `src/graph/schedule.rs`, `src/graph.rs`, `LEAD-EXECUTION.md`.
- Deliver `src/worker/budget.rs` and `tests/e2e/worker_budget.rs` registered in `tests/e2e.rs`.
- The exit condition below is the dependency for W7.

## Steps

- [x] Send a prompt just below and above each effective ceiling, with multibyte text, escaped JSON, dependency summaries and long tool histories. Test a required segment that cannot fit.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Reserve instructions, goal, permissions, pending questions and patch anchors. Evict optional context deterministically, retain digest-bound handles and allow bounded rereads. Never silently enlarge the approved budget.
- [x] Compare provider switches, compacted and uncompressed calls. Record byte counts, omitted ranges and blocked attempts without source. Reject compaction that removes a required decision or changes authority.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_budget
```

## Exit

The same inputs produce the same selection. Over-budget mandatory content blocks dispatch without a quota retry. Usage totals reconcile after restart.

## Verification · 2026-12-18

The first focused run reproduced two context failures on W5. The single-read refusal already worked. The final run selected five E2E cases. Three unit tests cover deterministic selection, exact envelope boundaries at 1,024, 8,192 and 262,144 bytes and retention of decisions, anchors and grant data. Run \`cargo test --locked --offline --lib worker_budget\` as well as the E2E command above.

The offline comparison used two 3,072-byte UTF-8 pages containing quotes and backslashes, a reread and a final patch. Both runs completed six calls per worker. The reduced limit was 9,622 bytes per call. The control allowed 65,536 bytes.

| Fixture | Full serialized input across six calls | Compact serialized input across six calls | Reduction |
| --- | ---: | ---: | ---: |
| Claude | 48,631 | 27,477 | 43.5% |
| agy | 68,302 | 36,858 | 46.0% |

These measurements apply to this fixture. They describe CLI input bytes and do not estimate an account balance or billing. The same tests verify per-call limits, an agy-to-Claude quota switch, a required dependency summary, replayed answers, blocked attempts and identical reports after service restart. See the [report contract](../../LEAD-EXECUTION.md#report-contract) and [handoff](../../HANDOFF.md).
