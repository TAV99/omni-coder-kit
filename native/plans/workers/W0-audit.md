# W0 · Architecture audit implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Identify every boundary between permission selection and durable delivery that depends on whole files.

**Architecture** — Trace the old path first. Keep those behavior tests as compatibility fences while adding a separate local path.

**Stack** — Rust 2024, Cargo offline, CLI fixtures.

## Entry and constraints

Start from 4aea4e52 on codex/lead-hardening. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Leave SwiftUI, IPC, live execution and storage formats unchanged.

## Files and interfaces

- Inspect `src/context.rs`, `src/workspace.rs`, `src/engine_session.rs`, `src/graph.rs`, `src/graph/manager.rs`, `src/store.rs`, `src/integration.rs`.
- Deliver `src/workspace/worker_limits.rs` and `plans/workers/AUDIT.md`.
- The exit condition below is the dependency for W1.

## Steps

- [x] Build a disposable editor and exercise 32,768 bytes, one extra byte, a two-file overflow and an oversized response. Check that narrow task context cannot repair a failure during preparation.
- [x] Run the focused command below. Record the existing behavior as the baseline.
- [x] Trace preparation, CLI input, task output, merge, review, journal, diff and retry. Record units and whether limits are per call, file, role or event. Count large Rust sources on the base revision.
- [x] Map every unsafe shortcut to its replacement phase. Keep the old scope, permissions, journal and truncation behavior intact.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --lib worker_limits
```

## Exit

Boundary cases pass on the legacy path. An independent reviewer can trace why a 2 MiB file needs a different transport.

See the [offline results](../../HANDOFF.md#worker-preview) and [limit audit](AUDIT.md).
