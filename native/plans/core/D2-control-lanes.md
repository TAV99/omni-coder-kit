# D2 · Control lanes in Core

**Goal:** Stop, Cancel, Pause, health and snapshots answer in under 500 ms while CLIs, dialogs or other clients are stalled.

**Source:** research roadmap item D2, first half. The warm-session study is separate.

**Scope:** `native/src/service.rs`, its tests and docs. No change to the wire format and no Swift.

## Problem

`serve` in `src/service.rs` starts six responder threads behind a queue of 12. A thread is held from reading the request until the reply is written. Three things can use them all:

1. **Silent clients.** Each blocking read may wait 4 seconds, and a client that sends slowly can hold a thread for longer.
2. **Slow methods.** `v1.probe`, `v1.cli_status` and `v1.models` run CLIs, with timeouts of 10 seconds for a status and 20 for a scan. `v1.git_delivery` and `v1.mcp_configure` wait for a macOS dialog, up to 95 seconds for Git. Starting an editing run checks CLI versions.
3. **Overflow.** When the queue is full, `try_send` fails and the connection closes without an answer.

Measured on 2026-12-22 with release Core `e67b7558`, a throwaway data folder and no CLI calls. `v1.cancel` was sent for a run that does not exist, so this measures waiting only.

| Silent clients | `v1.cancel` answered in |
| --- | --- |
| 0 | 0.1–0.2 ms, 4.9 ms on the first call |
| 5 | 0.6 ms |
| 6 | 3,798 ms |
| 20 | connection dropped |

`Cancel` also takes the shared state lock and writes to SQLite, so a slow write can delay it. That part has not been measured.

## Required behaviour

- **Control methods:** `health`, `snapshot`, `events`, `cancel`, `pause`, `resume`, `stop`, `stop_turn`, `cancel_task`, `pause_task`, `resume_task`. No slow method or silent client may use up the capacity they need.
- **Slow methods** run in their own bounded lane. When it is full, answer with the existing `service_busy` reason. Never drop the connection silently.
- **Reading a request** has one total deadline, not one per read. Open connections are bounded. When the bound is reached, close the oldest connection that has not sent a full request.
- **Meaning stays the same.** Cancel is still saved before it is signalled. Replays, receipts, error texts and the `delivery` lock keep their behaviour.
- **State lock:** no provider process, dialog or network call runs while holding it. List every method you checked in the report.

**Suggested shape:** one `poll`-based intake thread reads frames without blocking, then hands each complete request to a control lane or a slow lane by `Method`. `libc` is already a dependency. Another design is fine if it passes the tests and adds no dependency.

## Steps

Write each test first in a new `tests/e2e/control_lanes.rs`, registered in `tests/e2e.rs`, and confirm it fails.

- [ ] **1. Silent clients.** With 20 silent connections and an active run on a CLI double, `cancel`, `snapshot` and `health` each answer in under 500 ms.
- [ ] **2. Slow drip.** Clients that send one byte per second do not delay control methods and are closed at the deadline.
- [ ] **3. Stalled CLIs.** With every slow slot held by a CLI double that never answers, control methods stay under 500 ms and the next slow request gets `service_busy`.
- [ ] **4. Open dialog.** `Delivery::confirm` runs `osascript` directly and has no test seam. Use a unit test in `src/service.rs` that holds the `delivery` lock and the slow slot a dialog would use, then check that control methods stay under 500 ms. Do not add an environment variable or request field that answers a confirmation, because that would bypass consent.
- [ ] **5. Real cancel.** Cancel a run whose provider ignores the request. Record the acknowledgement time and the time until its process group is gone as two numbers. No process remains.
- [ ] **6. Shutdown.** `v1.stop` still finishes cleanly with silent clients connected, and leaves no thread, socket or child behind.
- [ ] **7. Measure.** Record p50, p95 and maximum over at least 200 control calls for steps 1 and 3, before and after. Update `ARCHITECTURE.md`.

If a test is unstable near 500 ms on a loaded machine, report the numbers. Do not raise the limit.

## Must not change

- The writer lock with `O_CLOFORK`, process-group cleanup in `src/provider/guard.rs`, and crash recovery.
- Private socket permissions, frame size limits and strict JSON parsing.
- The four-run limit and one active run per project.

## Checks

```sh
cd native
bash setup.sh
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline --test e2e control_lanes
cargo test --locked --offline --no-fail-fast -- --test-threads=4
cd .. && bash native/test-swift-contract.sh --require-i4b
git diff --check
```

## Prompt for the coding agent

> Make the control requests of the Omni Native Rust Core independent of stalled clients, CLIs and dialogs.
>
> Work in your own Git worktree on a new branch `codex/d2-control-lanes`, created from the commit that contains `native/plans/core/D2-control-lanes.md`. Read `AGENTS.md`, `native/ARCHITECTURE.md`, `native/IPC.md` and that plan first. Then read all of `native/src/service.rs`. Reproduce the plan's silent-client measurement on a throwaway `OMNI_NATIVE_HOME` before you change anything.
>
> Follow the plan's steps in order. For each step, write the test first, see it fail for the expected reason, then write the smallest change that passes. Keep the wire format, error texts and receipts as they are. Add no dependency.
>
> Limits:
> - Change only `native/src/service.rs`, its tests, `native/ARCHITECTURE.md` and, if needed, `native/IPC.md`. If you need another file, say why in your report.
> - Do not change the fields in the health response. Another agent is adding a capability there.
> - Do not edit Swift, `native/scripts/release.py`, `native/scripts/diagnostics.py`, `native/evidence/` or `scripts/core-reliability/`.
> - Use CLI doubles only. Do not call a real Claude, Codex or Antigravity CLI, sign in, or open a real macOS dialog.
> - Do not touch `~/.omni-native`, `~/.omni-native-dev` or any running Omni app. Stop only processes you started.
> - Do not commit or push. Leave the changes in the worktree for review.
>
> Finish by running every command under "Checks". Report in English: the design you chose and why, the before and after latency numbers, the result of each check with test counts, every method you checked for work done under the state lock, any departure from the plan, and what is still unverified. If a safety rule and the latency target conflict, stop and ask.
