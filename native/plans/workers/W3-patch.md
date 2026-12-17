# W3 · Checked patches implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Build a complete candidate in memory from small edits to existing authorized files.

**Architecture** — Bind replacements to original byte coordinates and exact old text. Apply a batch atomically against one snapshot and return bounded unified diffs and digests. W4 will materialize candidates.

**Stack** — Rust 2024, Cargo offline, CLI fixtures.

## Entry and constraints

Start from W1 snapshot and W2 locations. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Leave SwiftUI, IPC, live execution and storage formats unchanged.

## Files and interfaces

- Inspect `src/worker.rs`, `src/integration.rs`, `src/graph.rs`.
- Deliver `src/worker/patch.rs` and `tests/worker_preview.rs`.
- The exit condition below is the dependency for W4.

## Steps

- [x] Try stale bases, incorrect old content, invalid UTF-8 boundaries, read-only paths, overlapping replacements, conflict markers and a mixed valid/invalid batch. Expect no partial candidate.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Validate sorted non-overlapping edits per file. Preserve all untouched bytes, recheck final content and sizes, and validate the full batch before emitting a reply. Use an anchored replacement for insertion. Verify compact output for a single 2 MiB line that cannot fit in a unified diff.
- [x] Exercise search → read → patch on a 2 MiB file. Apply the emitted diff in a disposable copy and compare its digest. Keep the project, journal, legacy response shape and test workspace unchanged.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test worker_preview patch
```

## Exit

Two files can change in one preview. Rejected batches print no candidate. The small edit works with no full-file response or provider.

See the [offline results](../../HANDOFF.md#worker-preview) and [CLI examples and limits](../../WORKER-PREVIEW.md).
