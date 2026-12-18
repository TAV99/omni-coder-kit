# W4 · Isolated execution workspaces implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Give each approved task an independent private editing surface with a verifiable base.

**Architecture** — Extend the existing Git staging and snapshot evidence paths. Materialize authorized inputs in private storage with a synthetic Git history and keep the original repository outside the worker view.

**Stack** — Rust 2024, Cargo offline, CLI fixtures, Git and the native service.

## Entry and constraints

Start from W3 candidate and a reviewed opt-in execution policy. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Review any new contract before enabling it. Preserve legacy behavior for clients that omit it. Keep desktop work separate.

## Files and interfaces

- Inspect `src/graph/worktree.rs`, `src/graph/checkpoint.rs`, `src/workspace.rs`, `src/graph/schedule.rs`, `LEAD-WORKTREES.md`.
- Deliver `src/worker/isolation.rs` and `tests/e2e/worker_isolation.rs` registered in `tests/e2e.rs`.
- The exit condition below is the dependency for W5.

## Steps

- [x] Run two workers with distinct grants on a dirty project. Plant a denied sibling, a link and a path outside each workspace. Interrupt one during staging and restart.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Bind a private workspace to run, task, attempt, provider and approved grant digest. Copy only eligible files. Restrict writes, validate paths again on import and refuse unexpected creates, deletes, links, modes or generated files.
- [x] Compare base and post-run trees before accepting a W3 candidate. Tear down only owned state on cancellation. Exercise restart recovery without inheriting approval. Define retention for crash artifacts.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_isolation
```

## Exit

Both workers see exactly their grants. No project, user Git index, hooks, remotes or sibling state change. Document unsupported sandbox environments.

## Offline evidence · 2026-12-18

The original service refused the new policy in all five initial cases. The sixth case reproduced removal of a replacement directory on cancellation. The [six focused E2E cases](../../tests/e2e/worker_isolation.rs) passed after checking the pinned root identity. They cover two paused workers on dirty Git input, unexpected contents and links, cancellation, interrupted staging, checkpoint reuse with a new gate, W3 patch normalization and rejection of cross-run evidence. See [lifetime and limits](../../WORKER-ISOLATION.md#lifetime-and-limits) before proceeding to W5.
