# W2 · Code navigation implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Find relevant code within the authorized snapshot and resolve Graphify locations without expanding access.

**Architecture** — Use literal search and lexical symbol candidates over verified text. A Graphify source location is a hint checked against the same selected file and declaration. Return positions for W1.

**Stack** — Rust 2024, Cargo offline, CLI fixtures.

## Entry and constraints

Start from W1 list and read. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Leave SwiftUI, IPC, live execution and storage formats unchanged.

## Files and interfaces

- Inspect `src/worker.rs`, `../scripts/graphify`, `../GRAPHIFY.md`.
- Deliver `src/worker/navigation.rs` and `tests/worker_preview.rs`.
- The exit condition below is the dependency for W3.

## Steps

- [x] Check repeated identifiers across files, a substring inside another word, a UTF-8 prefix, pagination, stale Graphify locations and paths outside the selected set.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Implement search, symbol and references. Keep literal matches distinct from lexical declarations and whole identifiers. Order by path and byte position. Return one-based lines and zero-based byte offsets.
- [x] Accept an optional Graphify source_file and source_location on symbol requests. Validate the named declaration from source, reject stale hints and allow direct search without an index. Never run graph commands from untrusted input.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test worker_preview navigation
```

## Exit

Search pages cover the expected positions without duplicates. The same positions can drive a bounded read. Document lexical false positives and missed syntax.

See the [offline results](../../HANDOFF.md#worker-preview) and [CLI examples and limits](../../WORKER-PREVIEW.md).
