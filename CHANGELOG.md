# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **`omni dual task reopen <task> --reason …` (O8).** Following Orca, where only the user reopens the same Task and a fresh series starts at zero, a person on a terminal (the task id typed back; no MCP tool) reopens a failed task whose automatic correction is refused. It grants one user-directed correction (`budget_class: user`) and restarts the attempt and budget series, while every earlier attempt stays in the ledger (`task.recovery.reopened`). `next_action` for an exhausted or unclassified failure is now `relay_failure_to_human` with the session left open, instead of blocking it.
- **`omni dual session unblock --reason …`.** A person on a terminal (the session id prefix typed back; no MCP tool, and the hook denies it to agents) lifts a block the controller took while EXECUTING, when no lease is active. The session returns to EXECUTING with every task's history intact (`session.unblocked`, bound to the lifted blocker code). As in Orca, only explicit human resolution unblocks (omni-p8-test LANDING-4: an omni bug made a valid correction look budget-exhausted).
- **One `omni ui` per project.** A second `omni ui` for the same project is refused while the first is alive (`.omni/runtime/ui/ui.lock`; a dead holder is taken over). Two orchestrators resumed the same conversation and drove one session at once.

### Fixed
- **A review that could not judge can be repeated.** A verdict on a binding stays immutable, except a review that reported BLOCKED/UNAVAILABLE with nothing FAILED: acceptance review prepare then issues a fresh execution, whose attestation supersedes the earlier gate. LANDING-4's production review was BLOCKED for a missing Lighthouse measurement, and the PASS review after the person supplied it was refused as `DUAL_ACCEPTANCE_EVIDENCE_CONFLICT` (omni-p8-test).
- **Test reports are not source.** `playwright-report/`, `test-results/`, `blob-report/`, `.lighthouseci/` and `.nyc_output/` join the runtime paths left out of source fingerprints and correction scope. Every daemon-owned E2E run rewrote them, so acceptance read its own validation output as `DUAL_QUALITY_SOURCE_DRIFT` and as `DUAL_ACCEPTANCE_CORRECTION_SCOPE_EXCEEDED`; ignoring them in `.gitignore` did not help, since ignored files count as source (omni-p8-test LANDING-4).
- **Status stays readable after many attempts.** Status responses summarize each task's replayed history (`previous_attempts` as attempt/status/code, `execution_count`) instead of carrying it whole; after seven LANDING-4 attempts the full history exceeded the client's 64 KiB cap and neither MCP nor the CLI could read the session (omni-p8-test).
- **A reopened task can be corrected past attempt three.** The omni dual MCP tools no longer cap task attempts (resume `expected_attempt` at 2, status and reject `attempt` at 3); the authority's correction policy bounds them, and a reopen starts a new series (omni-p8-test LANDING-4).
- **A carried-forward correction no longer fails on its own carried files.** A correction that starts from the previous candidate may leave the carried files it did not touch out of `modified_files`; any other mismatch with the measured changes is still refused (omni-p8-test LANDING-4 attempt 2).
- **An Antigravity (agy) worker now runs LANDING-4-sized tasks.**
  - **Worker CLI switch while the daemon runs.** Switching worker-1's CLI no longer starts the old CLI with the new model; the worker runtime is read from the binding on every run.
  - **Empty replies.** A worker reply that is empty or not a reply envelope, for example after the worker was denied a read outside its workspace, is nudged (at most twice) instead of failing the phase.
  - **Turn time.** A discussion turn may last up to 300 s, and agy turns default to 270 s, so a scout that reads the workspace and runs its checks is no longer cut off at 110 s.
  - **Timed-out turns settle.** A run that ends `OUTCOME_UNKNOWN` after its timed-out turns were killed now settles on the ledger's exit evidence and counts as a harness failure, instead of leaving the task stuck in `NEEDS_PROCESS_EVIDENCE`.
- **A review can no longer hang silently, and a running task can no longer be blocked into a dead end.**
  - **What happened.** In omni-p8-test, LANDING-4's review stalled after its fourth chunk. The daemon's I/O threadpool was wedged while its lease kept renewing, and the controller then blocked the session, losing the attempt.
  - **Less I/O.** The worker's private `node_modules` (313 MB) is now verified once after each worker run instead of about nine times per review chunk. That also removes a silent ~28 s pause after every chunk.
  - **Self-check.** A daemon whose own file-system probe stops answering logs `daemon.io.wedged` and stops, so the task fails into the normal harness retry instead of hanging.
  - **No block mid-run.** `session.block` is refused while a task holds an active lease.
- **No more orphaned dual daemons.** In omni-p8-test, a daemon lived on for two days beside its successor:
  - It had no lock, no discovery file and no port, so `omni dual daemon stop` could not reach it.
  - It could still append to the ledger.

  Now:
  - A daemon that no longer holds its workspace lock refuses every ledger append, logs `daemon.lock.lost` and shuts down. It checks every 5 s.
  - The daemon process exits once it has stopped, or 60 s after a shutdown that hangs.
  - `omni dual daemon stop` also stops any other omni daemon of the same workspace: SIGTERM, then SIGKILL after 3 s.

### Changed
- **Role Binding editor: roles follow the binding, workers can be added and removed, and Apply really applies.**
  - **Tabs.** The editor shows a tab for every role the project has, instead of the fixed Orchestrator / Worker 01 / Reviewer tabs.
  - **Workers.** "+ Thêm worker" adds the next worker-N with nothing pre-filled, up to the preset's limit (squad 8, dual 1). The last worker can be removed. Workers stay worker-1..N.
  - **Áp dụng** (`POST /api/bindings/apply` used to answer 503) does two things. Adding or removing workers, or switching a role to another CLI, re-runs the same setup as `omni squad setup`: binding and mounts, existing pipeline kept, nothing displaced. A model or effort change on a role becomes a change request applied at that role's safe point.
  - **Refused, with the reason:**
    - while a task runs;
    - removing a worker, or switching its CLI, while unfinished tasks of the current session use it;
    - switching the running orchestrator to another CLI;
    - a model the CLI does not list.
  - **Preset.** The preset stays: switching dual/squad changes the pipeline, which only `omni squad setup` rewrites.
- **Models in omni ui (SPEC-UI-MODELS M4).** Each role in the sidebar shows a chip `CLI · model · effort`; clicking it opens a Models view that lists only the models the role's CLI scan found, with aliases resolved and hidden or default models marked. From there you can request a model and effort, see the change waiting for its safe point, or cancel it. The same view has "Runtimes & models": per CLI its version, login, catalog source, scan time and "Quét lại". Requested and settled changes also appear in the timeline. In the Role Binding editor, Model is now a list of the chosen CLI's scanned models instead of free text, so a model from another CLI (Codex with `opus`) can no longer be picked; changing the CLI clears the model, and Effort lists only what the chosen model takes. The hard-coded `gpt-4o`, `gemini-1.5-pro` and `claude-3-5-sonnet` defaults are gone: setup suggests only your last pick, with a warning when it no longer fits, and pre-fills nothing else.
- **Change model or effort at any time (SPEC-UI-MODELS M3).** omni ui can request a new model or effort for the orchestrator, any worker or the reviewer (`POST /api/binding-changes`, list, cancel). The request is checked against the scanned catalog and applies at that role's next safe point; nothing changes under a running turn. A worker switches at its next attempt, a correction of the same task included: the new model is reprobed, the change is recorded in the ledger as `binding.change.applied`, and its capability replaces the old one, while handoffs from earlier attempts still verify against what they ran. A reviewer switches at its next review. The orchestrator waits for its turn to end, then restarts and resumes the same conversation on the new model. Without a resumable session it waits for the user instead of starting a new one. A failed reprobe or restart keeps the old model. The browser controls for this come in M4.
- **omni ui scans the real model catalog of each CLI (SPEC-UI-MODELS M2).** Codex models come from a short-lived read-only `codex app-server` (`model/list`, paged, hidden rows marked), with `~/.codex/models_cache.json` as the fallback. Claude Code models come from one stream-json `list_models` control request, which reads the picker without a model turn and resolves aliases (`sonnet → claude-sonnet-5-5`); the `/model` alias list and the static list stay as fallbacks. Antigravity CLI keeps `agy models`. Each catalog is cached in `~/.omni/catalog/<runtime>.json` with `scanned_at`, `source` and the CLI version, and rescanned on "Dò lại", a CLI version change or after 24 h; a failed or weaker rescan keeps the last real scan and reports why. The daemon and `omni squad` keep the fast cache path. Phase meta records `resolved_model`, the versioned model a Claude worker turn reports in `modelUsage`.
- **True names for who runs what (SPEC-UI-MODELS M1).** Roles show as `role · CLI · model (effort)`, for example `worker-1 · Claude Code · sonnet → claude-sonnet-5-5 (low)`, and CLIs are named Codex, Claude Code and Antigravity CLI. Discussion bindings now record the real CLI in `runtime`, with `provider` kept as the adapter slot; older bindings and refs still validate. The timeline labels discussion messages `orchestrator-side · …` / `worker-side · …` instead of the wire roles `astra`/`argon`, which read like Codex's model `gpt-6-astra`. Phase meta adds `worker_runtime` beside the legacy `agy_version`. The setup page and pane headers show CLI names instead of ids.
- **A host loss no longer spends the quality budget (O7).** A watchdog stall (`DUAL_TURN_STALLED`, `DUAL_NO_WRITE_PROGRESS`) on a run whose lease expired under it is classified harness `lease_lost` once settlement is proven, like the other lease-loss codes. The default recovery policy is now worker 2, harness 2, total 4, so harness faults never use up the two worker corrections. In omni-p8-test the battery ran out mid-review, and the stall at wake was unclassified with no harness recovery left.
- **Review in chat, automatic integration (user decision 2026-11-12).** The shipped squad/dual pipelines no longer declare approval gates. The orchestrator stops after writing the spec and again after the plan, and continues only after the user's explicit reply in its chat; a task integrates as soon as QC passes. A project can opt back in by adding `gate: human` / `gate: human-always` to a phase in `.omni/squad/pipeline.yaml`; projects without a pipeline (legacy dual) still wait at the integrate gate. Existing projects keep their current `pipeline.yaml`.
- **A quality correction continues the previous candidate (O6).** After a worker-quality failure (QC findings, a worker review NEEDS_FIX, a malformed result), the next attempt's workspace starts from the previous attempt's allowed files instead of the baseline, and the worker is told so (`correction_context.carried_from_attempt`, `carried_files`). The carried files are still candidate changes against the source baseline: reviewed in full, fenced, and integrated only through QC. Harness and unknown failures still start clean.

### Added
- **The daemon measures the UI gate itself (F17 phase 1).** A daemon-owned runner drives the project's own Playwright in a child process under the source-write fence. It serves the workspace read-only on 127.0.0.1 (no transforms, so the no-JS state; `.omni`, `.git` and `node_modules` are not served). It measures horizontal overflow and page errors at each policy viewport, checks that nothing animates forever under reduced motion, and writes one screenshot per viewport into a fresh run directory. `omni_dual_completion` takes `ui_measure: true`: the daemon measures once and records its own evidence. A required UI gate used to be always `UNAVAILABLE`, so a UI session could not finish. A missing Playwright or browser is reported with its exact remedy.

### Fixed
- **A chunked review sends its brief once (F6).** Every chunk repeated about 25 KB of prompt, task contract and coverage, which left 4–6 KB of diff per chunk; LANDING-3 needed ten chunks, about 15–20 minutes, per review. Only chunk 1 now carries the brief, and later chunks of the same conversation carry a short continuation naming the task and baseline. A failed review restarts from chunk 1, so the brief is always in view. In a 25 KB-brief, 40 KB-diff case the review goes from 62 chunks to 5.
- **A harness failure can be corrected (F20).** A harness correction needs a finite recovery policy, a recorded classification and a single-use grant. No tool exposed those steps, so the request was refused with `DUAL_CORRECTION_POLICY_REQUIRED`. Following Orca, which retries a technical failure itself under its breaker, the orchestrator's correction request now prepares this authority from the daemon's own evidence. It applies the candidate policy (worker 2, harness 1, total 3) when none exists, records the classification, and issues one grant bound to that failure. Unknown failures still get nothing, and a repeated request replays its first grant.
- **The review input no longer fills its envelope with approval sources (F19).** Each coverage row quoted the whole approval (the bootstrap message), about 600 bytes times 17 rows, so the review's fixed overhead left no chunk budget (`LIMIT_EXCEEDED`). The review now gets the task's rows without per-row sources (14.8 KB down to 4.3 KB); the approved receipt keeps them. This exact budget refusal is classified as a harness failure, so a bounded correction is allowed; any other `LIMIT_EXCEEDED` stays unknown.
- **Session acceptance checks of kind command can pass (F18b).** Nothing ran or recorded them, so they always showed `SESSION_ACCEPTANCE_MISSING` even when the same command exited 0. Every quality cycle now plans them, and recording a cycle writes `acceptance-<id>` from that command's result. A result only counts for the source fingerprint it ran on.
- `omni_dual_quality` records the cycle it executes, as `omni dual qc` does (F18a). Executing alone left completion reporting the cycle missing.
- **A discussion question no longer expires in the daemon queue.** Phase questions live 900 s (the existing ceiling) instead of 300 s; a question that still expires is asked once more, and a second expiry fails as `DUAL_DISCUSSION_MESSAGE_EXPIRED`, a harness failure. A review chunk whose reply landed one second late was reported as `RESULT_MALFORMED` and spent the last attempt, and a scout question expired before it ever dispatched.
- Each chunk of a chunked review is told its position ("Review chunk i of N", the last one marked) and that a file not shown yet arrives later: its absence is a risk, never a finding or a NEEDS_FIX. A chunk that had not yet seen the stylesheet returned NEEDS_FIX on six "not verified" warnings and spent a correction.
- A detached daemon's stderr now goes to `.omni/runtime/dual/daemon.log` (one previous log kept past 4 MiB) instead of `/dev/null`, so its diagnostics survive.
- A turn watchdog abort (`DUAL_NO_WRITE_PROGRESS`, `DUAL_TURN_STALLED`) now settles the run and records its outcome when every tracked child has exited, even if the discussion could not prove its own close. The lease expired instead, recovery answered `NEEDS_PROCESS_EVIDENCE` and the session blocked.
- **Preserved attempts no longer exhaust the worker write fence.** The fence inspected every file under the project, including each preserved attempt's private workspace and its `node_modules` (~17k entries apiece), and refused every launch with `DUAL_WORKER_WRITE_FENCE_UNAVAILABLE` once the tree passed 200,000 entries. Other attempts' workspaces are no longer inspected: the fence denies writes to them, and a hardlink between one of them and the worker root is still found in the worker root.
- A correction after a rejected handoff gives the worker the rejection findings verbatim in `correction_context.findings`; the worker was told to address findings it could not see.
- **A host sleep no longer strands a worker task.** When a lid close froze the daemon past the 120 s worker lease, the run failed its authority check (`CAPABILITY_BLOCKED`) and its operation could never settle, leaving the task in `NEEDS_PROCESS_EVIDENCE`. The live controller now settles its own failed run once every tracked child has exited, so the finalization releases the lease; a daemon restarted after the old behaviour recovers the orphaned operation through task recovery. The failure is classified as harness `lease_lost`, so the controller can request a bounded correction. Handoff, QC and integration stay fenced.
- The review brief now lists the exact coverage checks and constraint findings a task's review must return, for every chunk of a chunked review, and asks for violations as ERROR findings rather than `satisfied: false` so chunks never contradict. A chunked review that skipped pinned rows failed with `DUAL_COVERAGE_REVIEW_INVALID`.
- Chunk reviews that contradict each other (or mix schema versions) now fail as `REVIEW_COVERAGE_CONTRADICTORY`, a worker result failure that allows a bounded correction; it was the unclassified `REVIEW_COVERAGE_INVALID`, which blocked correction.
- Failures name their cause: an MCP tool error keeps a masked daemon code as `details.cause_code`, isolated QC errors carry their path-free reason, a failed worker run records its validation errors in the outcome summary, seed failures keep their message, and `DUAL_DISCOVERY_MISSING` says to run `omni dual daemon start`.
- A discussion seed that fails outright (rate limit, auth, CLI exit) is recorded as `DUAL_DISCUSSION_SEED_FAILED`, a harness launch failure eligible for a bounded harness correction; a kill mid-seed keeps its automatic recovery. Failure summaries redact paths and tokens instead of dropping the cause.
- `next_action` is `relay_failure_to_human` for a failure the correction policy cannot classify, instead of a `request_correction` it would refuse; the controller workflow says to report the code and summary to the user and keep the session open.
- Review chunk prompts follow the Review coverage contract instead of telling the reviewer to skip checks for unseen code, and a file cut across chunks is labelled "Part i of n" so the cut is not reported as a defect.
- `omni dual bootstrap` no longer reports `DUAL_CLIENT_TIMEOUT` for a session it started: session resume waits up to 35 s for the daemon to dispatch the next task instead of the 500 ms discovery timeout.
- `omni dual bootstrap` rejects `context_files` under control-plane paths (`.claude/`, `.codex/`, `.omni/runs/`…) with `DUAL_BOOTSTRAP_PLAN_INVALID`, since a worker snapshot never contains them (seen as `DUAL_TASK_CONTEXT_UNAVAILABLE` after plan approval).

## [3.2.0] — 2026-11-12

### Changed
- **Behaviour change — integrate waits for a person.** Isolated QC that passes no longer writes into the source by itself: it stops at `AWAITING_HUMAN_APPROVAL` until someone runs `omni squad approve integrate-<task>` on a terminal and types the code shown. This applies to every dual project, squad or not; AUTO never skips it. Revision promotion uses the same gate. Projects with `.omni/squad/pipeline.yaml` also gate spec coverage and the plan (AUTO may skip those when marked `auto_ok`).
- Codex–AGY workflows share a controller reference across native entrypoints, with exact isolated QC, context-reply, correction and dependency contracts. Generated integration text respects the selected pairing and configured worker model.

### Removed
- **Breaking — the old SDLC harness is gone.** `omni run` and its `gate`, `log`, `stats` and `accept` subcommands, `lib/harness/` and the harness-only debate prompt were removed; squad (`omni squad`, `omni ui`) is the only orchestration path. Chat workflows (`>om-*`) are unchanged.

### Fixed
- First real-project runs (DemoOm): nested daemon CLI turns skip omni hooks; recovery ignores omni state on a git baseline; Stop returns to the user before a plan exists; the write fence accepts in-tree dangling symlinks, never turns a pre-launch refusal into a terminal failure, and classifies it as a harness launch failure; an undelivered context reply is re-dispatched; the implement brief states the decision-log contract; quoted validation commands match their registered argv; a project without `package.json` has no npm audit gate; large MCP responses degrade to compact JSON.
- Isolated finalization preserves failure evidence after lease expiry and settles only the current execution with verified tracked-child close evidence; stale owner/revision/lease results cannot overwrite a newer attempt. Unmanaged dependencies fail before result collection scans them.
- Fresh unborn Git repositories use verified snapshot bootstrap, and pre-authority interview stops no longer force premature continuation; safe task-status diagnostics retain full process-handle guidance.
- Isolated dispatch no longer inherits the source AGY project binding. Private dependency fingerprints use bounded reads for native binaries, with readiness checks before dispatch and explicit resource limits.
- Exact opt-in Stitch operation grants are preserved through MCP and authority replay; durable reservations prevent automatic duplicate mutations. Failed preparation no longer loops AUTO continuation when no independent work can run.
- Authority task metadata survives replay; `run`/`resume` recognize authority tasks rather than fabricating legacy transactions.
- Standalone Codex cook preserves uncommitted changes without requiring automatic commit/stash or undeclared dependency installation.

### Added
- **omni squad.** Role-based agent team: a runtime registry (claude, codex, agy), role files with CLI/model/effort bindings, a declared pipeline with human gates (`omni squad approve` on a terminal), per-role skill mounts, and reviewer/worker roles. `omni dual` stays as the dual preset.
- **omni ui.** Local web page for a squad project: roles, tasks, gates, timeline and the orchestrator terminal.
- Orchestrator receipts carry a typed `next_action`; `omni skills doctor` and `omni ui` warn when the orchestrator CLI does not trust the project yet; a macOS sleep guard holds `caffeinate` while a worker lease is held.
- Opt-in isolated worker snapshots, hash-bound handoffs, controller QC/integration journals, dependency waits, durable scout questions/replies, and bounded correction attempts. Live-host and release qualification remain pending; these entries do not announce a published release.

## [3.1.1] — 2026-09-03

### Added
- **Configurable AGY Worker Model in Dual Flow (`omni dual`)**:
  - Full support for configuring custom Antigravity (`agy`) models and reasoning efforts for the worker role in Dual Flow.
  - Deterministic 4-level precedence resolution: CLI option (`--worker-model`, `--worker-effort`) > Environment variables (`OMNI_DUAL_WORKER_MODEL`, `OMNI_DUAL_WORKER_EFFORT`) > Manifest configuration (`.omni/manifest.json` -> `workerModel`, `workerEffort`) > Safe default (`gemini-3.7-flash-high`, effort `high`).
  - Added dedicated test suite `test/dual-custom-model.test.js` covering dynamic model resolution, preflight checks, and execution isolation.

### Fixed
- **Stale Workflow Template Command Cleanup**:
  - Replaced legacy `omni auto-equip` and `omni equip` commands with canonical `omni skills -y` and `omni skills add` across local `.omni/workflows/skill-manager.md` and candidate overlays.
  - Added regression test guard in `test/workflow-command-contracts.test.js` enforcing zero stale command references in `.omni/workflows/`.
- **Daemon Orchestrator Scoping & Evidence Validation**:
  - Resolved variable scope leak in `daemon-server.js` handoff evaluation to ensure clean task verification.
  - Hardened capability evidence validation in `capability-preflight.js` and `orchestrator.js` against forged worker models.

## [3.1.0] — 2026-08-28

### Added
- **Dual AUTO Authority Daemon (`omni dual`)**:
  - Full cross-platform orchestration coordinating **Codex** (Architect, Router, Final QC) and **Gemini 3.7 Flash High** via `agy` (Fast Worker).
  - Authority Ledger with hash-chain receipts for durable task ownership, lease-based concurrency locking, and immutable audit logs.
  - Native Codex Hook Bridge (`.codex/hooks.json`) and bidirectional stdio MCP Server for token-efficient summaries, context briefing, and quality gating.
  - Idempotent Setup Runner (`setup.json`) automating pre-task environment and dependency initialization.
  - Baseline Snapshot Store & Git Promotion Protocol protecting source tree integrity until final QC verification.
  - 3-tier Adaptive Visual QA & UI Quality Gate integration.
- **Dual CLI Subcommands**:
  - `omni dual daemon start|status|stop` — Daemon lifecycle and health management.
  - `omni dual bootstrap --json` — Bootstrap authority session from planning graphs.
  - `omni dual setup run` — Idempotent environment setup execution.
  - `omni dual baseline promote` — Safe git promotion after verified QC completion.
- **Dual Test Suite**:
  - 24 dedicated test suites in `test/dual-*.test.js` covering authority store, hook bridge, MCP server, quality ledger, snapshot baseline, daemon orchestrator, and adversarial review.
- **Updated Documentation**:
  - Comprehensive documentation for Dual AUTO mode and `omni dual` workflows in `README.md`.

### Changed
- `package.json` version bumped to `3.1.0`.
- Fresh release suite: 1,595 passed, 2 platform-conditional skipped, 0 failed (1,597 tests total).

## [3.0.0] — 2026-07-20

### Breaking
- Removed deprecated **hidden CLI aliases** that printed a deprecation hint in 2.7.x. Use the canonical commands instead:
  - `omni equip` → `omni skills add`
  - `omni auto-equip` / `omni status` → `omni skills`
  - `omni skills:doctor` → `omni skills doctor`
  - `omni gate` → `omni run gate`
  - `omni trace` → `omni run log`
  - `omni stats` → `omni run stats`
  - `omni onboard` → `omni init --onboard`
- Chat workflows (`>om-*`) are unchanged.

### Changed
- CLI entry (`bin/omni.js`) no longer depends on `chalk` for deprecation wrappers.
- `.gitignore` blocks accidental Next.js / OS artifacts (`.next/`, `out/`, `next-env.d.ts`, `.DS_Store`, `.agents_backup/`).
- Internal: drop unused public export of `detectMcpServers` from `lib/init/strategies.js` (still used privately).

### Added
- `CHANGELOG.md` and `RELEASE.md` for maintainers.
- README migration table 2.x → 3.0.
- Release prep: branch audit + website-extract runbook (CLI package stays free of the Next marketing app).

### Notes
- Git tags lagged package versions in the 2.7.x line (package reached 2.7.2 while latest tag was `v2.6.1`). From 3.0.0 onward, every npm publish should have a matching `vX.Y.Z` tag.
- Marketing website remains on branch `website` and is **not** part of the npm package; extract to a separate repo before merging anything into `main`.

## [2.7.2] — prior

### Added
- `omni agent-files` hide/show via `.gitignore` (documented in README).

### Notes
- Lineage includes harness Phase 0–4 (acceptance loop), simplified 5-group CLI, Antigravity overlay, multi-IDE init. See git history for full detail.

## [2.6.2] — prior
### Added
- Phase-4 ACCEPTANCE loop, simplified CLI surface, `--yolo` host-cli permissions flag.

## [2.6.1] — prior
### Changed
- Antigravity overlay rewritten to verified `agy` schema + CLI-aware init map.

## [2.6.0] — prior
### Added
- Agent harness Phases 0–3 and skills upgrades.

[Unreleased]: https://github.com/TAV99/omni-coder-kit/compare/v3.2.0...HEAD
[3.2.0]: https://github.com/TAV99/omni-coder-kit/compare/v3.1.1...v3.2.0
[3.1.1]: https://github.com/TAV99/omni-coder-kit/compare/v3.1.0...v3.1.1
[3.1.0]: https://github.com/TAV99/omni-coder-kit/compare/v3.0.0...v3.1.0
[3.0.0]: https://github.com/TAV99/omni-coder-kit/releases/tag/v3.0.0
