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

- [x] Reorder two disjoint patches on a shared base and inject overlapping edits, missing artifacts, tampered hashes and stale dependencies. Kill the service before and after checkpoint publication.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Stage artifacts privately, publish content hashes and recover only complete receipts. Merge non-overlap deterministically. Route ambiguity to a reviewed resolution. Prevent duplicate completion and retain valid siblings.
- [x] Re-run scoped tests and independent review against the exact merged candidate. Exercise garbage collection, old journal replay, human approval and stale base refusal. Verify legacy clients and migration rollback.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_merge
```

## Exit

Disjoint results are order-independent. Conflicts cannot pass silently. Restart reuses only verified tasks and delivery requires a fresh verified decision.

## Verification · 2026-12-18

The initial two service tests failed at start with unknown field `worker_artifacts`. The final focused run selected seven cases and passed all seven. The service uses temporary projects and CLI doubles. The shared-edit fixture runs a real Node assertion on the merged file. See [private artifact format and rollback](../../WORKER-ARTIFACTS.md) and the [handoff](../../HANDOFF.md).

| Scenario | Observation |
| --- | --- |
| Explicit policy | Missing worker tools rejected at start. Without W7, oversized editor inputs fail before a turn. |
| Private receipts | Two UTF-8 files over 200 KiB yield four receipts. No padding in events or the final handoff. Reopening preserves the candidate. Export requires approval, an unchanged base and intact private bytes. |
| Shared edits | Swapping the order of disjoint same-line edits preserves the candidate digest. A contested byte requires resolution, merged tests and reviewer approval. |
| Resolver refusal | The first out-of-range test timed out in cook. Out-of-range changes and copying one side now stop with `worker_tool_denied` before merged review. |
| Crash before and after publication | Restart before any checkpoint reuses zero tasks. Restart after tests reuses two. Repeated recovery with the same key returns one child. Each child completes both tasks once and repeats tests and approval gates. |
| Invalid receipts | A missing body and a tampered header each preserve an independent sibling. The initial recovery list incorrectly offered a dependent task. Pruning all descendants before reporting reusable tasks fixed that case. |
| Transaction and migration | An injected insert failure rolls back the event. An empty-table rollback and recreation preserve a legacy candidate. Startup removes an injected orphan while keeping four referenced bodies. |

This proves the offline merge and recovery path. [W8](W8-e2e.md) still requires a pinned revision, exported project trial and resource measurements. No live account or desktop was exercised.
