# W1 · Large file snapshots implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Read selected bytes from large UTF-8 files without sending whole files to a model.

**Architecture** — Open only explicit paths and verify complete content locally. Pin the project, grant set and every source hash in one snapshot digest. Recompute it at each call.

**Stack** — Rust 2024, Cargo offline, CLI fixtures.

## Entry and constraints

Start from W0 audit. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Leave SwiftUI, IPC, live execution and storage formats unchanged.

## Files and interfaces

- Inspect `src/bin/core.rs`, `src/lib.rs`, `src/context.rs`, `src/workspace.rs`.
- Deliver `src/worker.rs` and `tests/worker_preview.rs`.
- The exit condition below is the dependency for W2.

## Steps

- [x] Request a late page of a 2 MiB source. Include multibyte offsets, CRLF, a credential beyond the requested range, an ungranted file, links and a stale sibling.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Add worker-preview before the service client initializes. Keep trusted --read and --edit arguments outside strict JSON stdin. Implement list and read with SHA-256, byte offsets, bounded UTF-8 pages and a next offset.
- [x] Limit selected source to 4 MiB per file, 16 MiB total, 32 paths and 12 edit paths. Reject an oversized request, invalid start or stale snapshot without partial output.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test worker_preview ranges
```

## Exit

A late page fits in 16 KiB of text. The original hash is unchanged and no home, socket, journal or provider is needed.

See the [offline results](../../HANDOFF.md#worker-preview) and [CLI examples and limits](../../WORKER-PREVIEW.md).
