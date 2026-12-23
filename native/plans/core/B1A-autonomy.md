# B1a · Autonomy profiles in Core

**Goal:** a run can carry a frozen profile, `strict`, `balanced` or `trusted_local`, that lets Core take a few bounded routine decisions and record that it took them.

**Design:** [B1-autonomy-profiles](../B1-autonomy-profiles.md), approved on 2026-12-20. Sections 4, 5 and 7 are the contract. This plan adds what the code at `9d689439` requires. If they conflict, stop and report.

**Scope:** Rust Core and its docs. No Swift.

## What the code requires

Paths are relative to `native/`.

1. **The correction limit is already two.** In `src/engine.rs`, `limit` is 2 when a workspace exists. Failed tests and review corrections share it, and a later NEEDS_FIX ends the run. `src/graph/replay.rs` also requires `attempt < 3`. "Two automatic rounds, then ask" therefore needs one more round, open only to a person.
2. **A correction names one task.** `v1.send_correction` takes one `task_id`, and `Round.correction_target` is an `Option<String>`. Sending every `must_fix` finding needs several targets.
3. **Replay checks the author.** `src/graph/replan_replay.rs` accepts a structural decision only from `Human` with a `key_digest`. A decision by Core must be valid only when the frozen policy allows it.
4. **`Policy::fresh` changes the request.** It always sets isolated workspaces for new editing runs, after the request digest is taken. Check `trusted_local` isolation on the resulting policy.
5. **Conversation runs always allow Lead questions.** `src/store/discovery.rs` sets `interactive_questions: true`. Keep that for every profile. The "Off" in the design table applies to New Run.
6. **`v1.recover` creates a child run** from the saved job (`Store::recover` in `src/store/session.rs`). The owner decided on 2026-12-23 that this child carries no profile, as section 7 of the design says. It then behaves as a run without a profile. The flags that `strict` turned on stay on, because recovery must never relax a run. A retry through `v1.start` uses only what the request names.

## Contract

- `execution_policy.autonomy` is optional and left out when absent. Null, unknown or malformed values fail validation.
- `v1.health` adds `autonomy_capabilities`: `{"version":1,"profiles":["strict","balanced","trusted_local"],"auto_correction_rounds":2}`.
- The value appears in the assembly, plan gate, job and `v1.execution_report`.
- `strict` turns on `manual_recovery` and `interactive_questions`. Compute this after the request digest, so repeating the same request still returns the same run. An explicit stricter flag stays on in every profile.
- `trusted_local` adds no quota field. The desktop sends the person's limit through `v1.set_quota_policy`.

**Automatic correction, `balanced` and `trusted_local`:**
- On NEEDS_FIX, Core selects every `must_fix` finding across tasks. If there is none, it opens the normal gate.
- Failed-test retries and automatic corrections together use at most two rounds. The next NEEDS_FIX opens the human gate for one last round. After that round, a failed test or NEEDS_FIX ends the run as today.
- Core saves `correction_requested` before acting, authored by `Core`, with `decided_by: "profile"`, `profile`, `round`, `version`, `task_ids` and `finding_ids`. It does not open a gate for that round.
- With a `run_budget`, each automatic round uses one `max_auto_retries`. If none is left, open the human gate.

**Automatic replan, `trusted_local` only:** accept when the workers and reviewer are unchanged, the union of write paths is the same or smaller, and the proposal does not ask for a new run. Otherwise ask. Take the decision under the same lock as `v1.decide_replan`, so a person and Core cannot both decide.

## Files

- **Policy and expansion:** `src/graph/schedule.rs`, `src/store.rs`, `src/store/discovery.rs`
- **Decisions:** `src/engine.rs`, `src/interaction.rs`, `src/graph.rs`, `src/graph/checkpoint.rs`, `src/graph/replan.rs`
- **Replay and projections:** `src/graph/replay.rs`, `src/graph/replan_replay.rs`, `src/store/activity.rs`, `src/store/session.rs`, `src/store/replan.rs`, `src/usage.rs`
- **Capability:** the `Method::Health` branch in `src/service.rs`, and nothing else there. D2 owns that file.
- **Tests:** new `tests/e2e/autonomy.rs`, registered in `tests/e2e.rs`
- **Docs:** `IPC.md`, `LEAD-EXECUTION.md`

## Steps

Write each test first and confirm it fails for the expected reason.

The checks below track implementation and test coverage. Socket/CLI-double execution and the whole-run acceptance result still require reviewer verification outside the agent sandbox.

- [x] **1. Contract.** Accept the three values. Refuse null, unknown and malformed values. A job without a profile serializes to the same bytes as before. The health capability is present.
- [x] **2. Expansion.** `strict` turns on both flags. Sending the same request twice returns the same run. `trusted_local` is checked against the resulting policy after fresh expansion; a non-isolated result is refused.
- [x] **3. Automatic correction.** Findings on two tasks are corrected in one round with no human command. Two automatic rounds are followed by a human gate, and a third correction needs `v1.send_correction`. One failed test plus one correction also uses up the two rounds. Suggestions alone open the gate.
- [x] **4. Replay.** Refuse a Core-authored decision when the job has no profile, the profile does not allow it, the round is out of order or above two, or a replan adds a write path.
- [x] **5. Automatic replan.** Inside the grants it is accepted. One new write path makes it ask. A person's decision racing with Core produces exactly one recorded decision.
- [x] **6. Restart.** Kill Core after the decision is saved and before the round starts. After restart the decision exists once, and no provider call starts until the person acts.
- [x] **7. Whole run.** Three workers under `balanced` on CLI doubles, with one round of findings, reach the final candidate with exactly two human decisions: plan and candidate.
- [x] **8. Docs.** Update the IPC contract and the execution guide.

## Must not change

- Design and team, plan, final candidate, tool calls, Git delivery and paid API use still need a person in every profile.
- A run without a profile keeps its exact behaviour, digests and correction limit. `strict` keeps the current correction limit.
- Chat, worker output and project files cannot set or change a profile.
- No default run budget.

## Checks

```sh
cd native
bash setup.sh
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline --test e2e autonomy
cargo test --locked --offline --no-fail-fast -- --test-threads=4
cd .. && bash native/test-swift-contract.sh --require-i4b
git diff --check
```

## Prompt for the coding agent

> Implement B1a, autonomy profiles, in the Rust Core of Omni Native.
>
> Work in your own Git worktree on a new branch `codex/b1a-autonomy`, created from the commit that contains `native/plans/core/B1A-autonomy.md`. Read `AGENTS.md`, `native/ARCHITECTURE.md`, `native/plans/B1-autonomy-profiles.md` and that plan first. The plan's "What the code requires" section lists six facts about the current code. Confirm each one before you design, and tell me if any is wrong.
>
> Follow the plan's steps in order. For each step, write the test first, see it fail for the expected reason, then write the smallest change that passes. Keep existing names and patterns. Do not refactor outside the listed files. If you need another file, say why in your report.
>
> Limits:
> - Change only `native/`. Do not edit Swift, `native/scripts/release.py`, `native/scripts/diagnostics.py`, `native/evidence/` or `scripts/core-reliability/`. The release pins rotate later, once for the whole batch.
> - In `native/src/service.rs`, touch only the health response. Another agent is changing the rest of that file.
> - Use CLI doubles only. Do not call a real Claude, Codex or Antigravity CLI, sign in, or change credentials.
> - Do not touch `~/.omni-native`, `~/.omni-native-dev` or any running Omni app. Stop only processes you started.
> - Do not commit or push. Leave the changes in the worktree for review.
>
> Finish by running every command under "Checks". Report in English: what changed in each file, the result of each check with test counts, any test you could not make fail first, any departure from the plan, and what is still unverified. If a security rule and a requirement conflict, stop and ask.
