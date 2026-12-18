# W8 · Large project acceptance implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Prove the complete path on large files and an exported OmniKit tree.

**Architecture** — Use deterministic offline fixtures and a disposable source export. Compare exact output hashes, resource use and compatibility before any separate desktop or live check.

**Stack** — Rust 2024, Cargo offline, CLI fixtures, Git and the native service.

## Entry and constraints

Start from W7 recovery and a pinned candidate revision. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Review any new contract before enabling it. Preserve legacy behavior for clients that omit it. Keep desktop work separate.

## Files and interfaces

- Inspect `tests/e2e.rs`, `tests/support/reliability.rs`, `scripts/lead_reliability.py`, `LEAD-E2E.md`, `HANDOFF.md`.
- Deliver `tests/e2e/worker_large.rs` registered in `tests/e2e.rs` and `plans/workers/ACCEPTANCE.md`.
- The exit condition below is the dependency for integration review.

## Steps

- [x] Reproduce the baseline refusal using 32 KiB + 1, 200 KiB and 2 MiB inputs. Include a long line, repeated code, Unicode, concurrent workers, a quota event and a mid-run restart.
- [x] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [x] Drive discovery, plan approval, scoped reads, patches, merged tests, independent review and a fresh human gate with CLI doubles. Include a disposable git archive of the pinned OmniKit revision. Verify the intended hunk and untouched files.
- [x] Record CLI counts, latency, RSS, context bytes, disk growth, recovery and cleanup. Re-run legacy contracts with the identified pair. Keep desktop accessibility and signed-in checks separate.
- [x] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_large
```

## Exit

Publish a reproducible report with candidate hashes, pass counts, exclusions, remaining risks and rollback steps. No source, credentials or private paths in the report.

## Verification · 2026-12-18

Read the [acceptance report](ACCEPTANCE.md) for candidate identities, measurements, exact result hashes, exclusions and rollback. Core commit `df910129` supplied the full repository archive and the unchanged release binary. The Swift contract client came from a separate disposable export of `269b96df`.

The first focused run reproduced the legacy budget refusal and reached human review with W7 enabled at all three sizes. The archive discovery assertion failed because the old CLI fixture always returned the sample sum design. Adding an archive-specific design, graph, scoped operations and reviewer response fixed that gap without a production change.

Both final release measurements selected four tests and emitted five successful trial records each. The results were stable across repeats and after quota recovery. The legacy client passed 78 contract tests including all ten historical scenarios. The offline track is ready for integration review. Desktop activation and signed-in testing require their own evidence.
