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

- [ ] Send a prompt just below and above each effective ceiling, with multibyte text, escaped JSON, dependency summaries and long tool histories. Test a required segment that cannot fit.
- [ ] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [ ] Reserve instructions, goal, permissions, pending questions and patch anchors. Evict optional context deterministically, retain digest-bound handles and allow bounded rereads. Never silently enlarge the approved budget.
- [ ] Compare provider switches, compacted and uncompressed calls. Record byte counts, omitted ranges and blocked attempts without source. Reject compaction that removes a required decision or changes authority.
- [ ] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_budget
```

## Exit

The same inputs produce the same selection. Over-budget mandatory content blocks dispatch without a quota retry. Usage totals reconcile after restart.
