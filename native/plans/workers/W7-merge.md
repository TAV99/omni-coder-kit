# W7 · Multi-agent merge and recovery implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Merge independent patches and recover verified work after interruption.

**Architecture** — Store large private artifacts outside bounded event bodies. Bind receipts to the original base, grants, model, dependencies, patch and resulting tree. Revalidate before every reuse.

**Stack** — Rust 2024, Cargo offline, CLI fixtures, Git and the native service.

## Entry and constraints

Start from W4–W6 and a reviewed artifact retention and migration design. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Review any new contract before enabling it. Preserve legacy behavior for clients that omit it. Keep desktop work separate.

## Files and interfaces

- Inspect `src/graph/manager.rs`, `src/graph/checkpoint.rs`, `src/store/session.rs`, `src/integration.rs`, `src/store.rs`, `IPC.md`.
- Deliver `src/worker/artifacts.rs` and `tests/e2e/worker_merge.rs` registered in `tests/e2e.rs`.
- The exit condition below is the dependency for W8.

## Steps

- [ ] Reorder two disjoint patches on a shared base and inject overlapping edits, missing artifacts, tampered hashes and stale dependencies. Kill the service before and after checkpoint publication.
- [ ] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [ ] Stage artifacts privately, publish content hashes and recover only complete receipts. Merge non-overlap deterministically. Route ambiguity to a reviewed resolution. Prevent duplicate completion and retain valid siblings.
- [ ] Re-run scoped tests and independent review against the exact merged candidate. Exercise garbage collection, old journal replay, human approval and stale base refusal. Verify legacy clients and migration rollback.
- [ ] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_merge
```

## Exit

Disjoint results are order-independent. Conflicts cannot pass silently. Restart reuses only verified tasks and delivery requires a fresh verified decision.
