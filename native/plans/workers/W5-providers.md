# W5 · Native CLI execution implementation plan

> Follow the [worker roadmap](../../ROADMAP.md#worker-workspaces-w0w8) in order using the executing-plans workflow. Mark a step complete only with recorded evidence.

**Goal** — Run worker operations through reviewed capabilities for Codex, Claude and agy.

**Architecture** — Probe each CLI in isolation with fixtures. Bind the tool loop to the W4 workspace and existing provider owner. Keep the snapshot route available for clients and CLI versions that lack the capability.

**Stack** — Rust 2024, Cargo offline, CLI fixtures, Git and the native service.

## Entry and constraints

Start from [W4 isolation](../../WORKER-ISOLATION.md) and a reviewed per-provider capability matrix. The W4 view stays private to Core. Keep the provider sandbox and mediate tool requests through the approved task instead of passing an unrestricted workspace path. Paths below are relative to `native/`. Use a separate worktree, private test data and CLI doubles. Keep the frozen P5B pair untouched. Review any new contract before enabling it. Preserve legacy behavior for clients that omit it. Keep desktop work separate.

## Files and interfaces

- Inspect `src/provider.rs`, `src/provider/guard.rs`, `src/graph.rs`, `src/routes.rs`, `src/usage.rs`, `IPC.md`.
- Deliver `src/worker/providers.rs` and `tests/e2e/worker_providers.rs` registered in `tests/e2e.rs`.
- The exit condition below is the dependency for W6.

## Steps

- [ ] Use offline doubles for all three providers. Request an unknown tool, an unauthorized read, a stale patch and an attempted network action. Verify denial before effects.
- [ ] Run the focused command below. Confirm the missing behavior fails for the expected reason.
- [ ] Document verified invocation modes, configuration, tool permissions and cancellation per version. Translate calls to W1–W3 operations. Enable only proven combinations. Fail closed when required capabilities are missing.
- [ ] Exercise quota reset, sign-in failure, partial output, timeout, cancellation and worker replacement. Preserve receipts and grants across failover. Keep live calls separately authorized.
- [ ] Repeat the focused command, check that the filter selected tests and record outcomes in the handoff.

```sh
cd native
cargo test --locked --offline --test e2e worker_providers
```

## Exit

Each supported adapter completes a bounded edit under its explicit policy. Unsupported adapters return actionable errors with zero authority expansion. No silent paid fallback.
