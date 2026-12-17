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

- [ ] Reproduce the baseline refusal using 32 KiB + 1, 200 KiB and 2 MiB inputs. Include a long line, repeated code, Unicode, concurrent workers, a quota event and a mid-run restart.
- [ ] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [ ] Drive discovery, plan approval, scoped reads, patches, merged tests, independent review and a fresh human gate with CLI doubles. Include a disposable git archive of the pinned OmniKit revision. Verify the intended hunk and untouched files.
- [ ] Record CLI counts, latency, RSS, context bytes, disk growth, recovery and cleanup. Re-run legacy contracts with the identified pair. Keep desktop accessibility and signed-in checks separate.
- [ ] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_large
```

## Exit

Publish a reproducible report with candidate hashes, pass counts, exclusions, remaining risks and rollback steps. No source, credentials or private paths in the report.
