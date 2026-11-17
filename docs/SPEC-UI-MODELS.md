# SPEC — models in omni ui: true names, real scans, change at any time

Status: draft for review (2026-11-16). The user decided the open questions:
1. The orchestrator waits for its turn to finish before the change applies.
2. A worker may change model between attempts of one task.
3. Claude aliases are resolved when the catalog is scanned.
4. The last pick is suggested, with a warning when the scan no longer lists it.

Grounded in Orca (`stablyai/orca` `3036ed0d`):
- `shared/claude-model-list-probe.ts`;
- `main/text-generation/models/codex-model-list-discovery.ts`;
- `main/native-chat/agent-model-catalog/*`.

## 1. Problems seen

- **Role code names read as models.** The discussion roles are `astra` (the asking side, running Codex `gpt-6.1-sol`) and `argon` (the worker side). Codex really has a model `gpt-6-astra`, so `astra codex gpt-6.1-sol` misleads (`lib/dual/discussion/session.js:41-47`).
- **The worker slot is labelled `agy`.** Bindings say `provider: 'agy'` and phase meta says `agy_version` even when the worker is Claude Code `sonnet`.
- **Claude shows only aliases.** `sonnet` runs `claude-sonnet-5-5`, but omni saw that only in `modelUsage` after a run.
- **Codex's list comes from `~/.codex/models_cache.json`.** That cache is stale when Codex has not run recently.
- **Hard-coded defaults.** `gpt-4o` is hard-coded in `lib/ui/static/workspace/binding-editor.mjs:30` and three times in `lib/ui/single-session.js`.
- **No change without stopping everything.** A binding applies only while the orchestrator is stopped and no task runs (`lib/dual/binding-coordinator.js:128-145`). The worker's capability is bound once at bootstrap, and a changed model then fails `Verified capability model differs from configured worker model` (`lib/dual/isolated-runner.js:162`).

## 2. M1 — true names everywhere a person looks

- **Display form.** Every pane header, timeline row, transcript header, status line and phase meta shows `role · CLI · model (effort)`, with any alias resolution. Examples:
  - `orchestrator · Codex · gpt-6.1-sol (high)`;
  - `worker-1 · Claude Code · sonnet → claude-sonnet-5-5 (low)`;
  - `reviewer · Codex · gpt-6.1-sol (high)`.
- **CLI names.** Codex, Claude Code, Antigravity CLI, each with the probed version.
- **Discussion sides** are displayed as `orchestrator-side` and `worker-side`. The wire roles `astra`/`argon` stay only inside the discussion protocol, for journal compatibility, and never reach UI text, logs or meta.
- **Real runtime in bindings and meta.**
  - The worker-side binding records the real runtime (`claude`, `codex` or `agy`) instead of the slot name `agy`.
  - Phase meta adds `runtime` and keeps `agy_version` only as a legacy alias.
  - Readers accept both forms, so old journals still replay.

## 3. M2 — scan the real catalog of each CLI

| CLI | Primary source | Fallback | Fields kept |
|---|---|---|---|
| Codex | short-lived read-only `codex app-server`, JSON-RPC `model/list` (`includeHidden: true`, paged); args as Orca's `CODEX_SHORT_LIVED_PROBE_APP_SERVER_ARGS` | `~/.codex/models_cache.json` | id, display name, hidden, supported/default reasoning effort |
| Claude Code | `claude -p --input-format stream-json --output-format stream-json --verbose` with one `control_request {subtype: list_models}` on stdin: the picker without an API turn | `claude -p /model` aliases, then a static list | id (`--model` value), label, description, effort levels, **resolvedModel**, isDefault |
| Antigravity CLI | `agy models` | — | id, label, family; note when a model belongs to another provider (for example `claude-sonnet-4-6` via agy) |

- **Catalog cache.** Results are stored per runtime in `~/.omni/catalog/<runtime>.json` with `scanned_at`, `source` (`app-server`, `list_models`, `cli`, `cache` or `static`) and the CLI version. They are rescanned on demand ("Quét lại"), when the CLI version changes, or after 24 h. A failed scan keeps the last good catalog and shows the error.
- **Resolution recorded at run time too.** Each attempt records the model the CLI reports (`modelUsage` for Claude, the turn's model for Codex) as `resolved_model` in phase meta. A catalog resolution that differs from it is flagged.

### As built (M2, 2026-11-17)

- **Where it runs.** The live scans run only when a probe asks for the catalog (`ctx.catalog`): omni ui's setup page and binding editor. The daemon, `omni squad runtimes` and the capability preflight keep today's fast path (the Codex models cache, `claude -p /model`), so a dual run never waits on an app-server.
- **Line probe.** `lib/squad/runtimes/line-probe.js` is a bounded NDJSON exchange over stdin and stdout: deadline, 1 MiB output budget, stdin closed on settle and SIGKILL after a 1.5 s grace.
- **Codex.** It requests `model/list` with `includeHidden: true` and the catalog keeps every row, with `hidden: true` on hidden ones. Callers see hidden rows only with `includeHidden`. Live on this machine (codex-cli 0.169.0): 10 rows, 8 visible, `gpt-6.1-sol` is the default.
- **Claude Code.** No user message is written, so no model turn runs. Rows keep the `--model` value as `id`, with `resolvedModel` beside it, and `isDefault` marks the row that the `default` entry resolves to. Live (2.1.322): 13 rows, `opus → claude-opus-5-5` is the default.
- **Cache.** `lib/squad/runtimes/catalog-cache.js` writes files with mode 0600 into a directory with mode 0700. A `static` or `none` answer never replaces a cached real scan. omni ui passes its own home directory, so tests never touch `~/.omni`.
- **resolved_model.** Claude records the `modelUsage` key with the most output tokens, so haiku side calls are not taken for the turn's model. Codex `exec --json` and agy report no model per turn yet, so their attempts carry none, and comparing against the catalog resolution is left for M3.

## 4. M3 — change model or effort at any time; it applies at the role's next safe point

- **Request.** The UI posts a change for one role; omni never hot-swaps a running process. The daemon records it in the ledger as `binding.change.requested`, with role, from, to, by and reason. It applies at the role's next safe point:

| Role | Applies at | Notes |
|---|---|---|
| worker-N | the next attempt it starts: a new task, a correction or a context resume | Before that attempt the daemon reprobes the new model (version, login, model accepted) and records a new capability for that worker. The capability check compares against the capability recorded for the attempt's binding, not the bootstrap one. Changing between attempts of one task is allowed (decision 2). |
| reviewer | the next independent QC review | Already reads the binding per review; the change is recorded in the review's meta. |
| orchestrator | after its current turn ends (decision 1) | The pane waits for the turn to end (the Stop hook or transcript turn-end), then restarts with resume and the new model: `codex resume <id> -m …` or `claude --resume <id> --model …`. The conversation is kept. If the runtime cannot resume onto a different model, the UI says so and asks before starting a new conversation. |
| orchestrator-side of discussion | its next discussion turn | Shown and editable as its own row. |

- **Validation before accepting a change.** The model must be in that runtime's current catalog (or match `fullIdPrefix` for Claude). The effort must be one the model lists. A runtime switch reprobes availability and login.
- **Applied changes** append `binding.change.applied`, with the attempt or turn it first governs. Every attempt's meta carries the role, runtime, model, effort and resolved model it actually ran, so history says exactly which model produced which result.
- **Coordinator.** `binding-coordinator.js` keeps its transaction and journal, but drops the "orchestrator stopped and no task running" precondition for model and effort changes. Topology changes (adding or removing workers, switching preset) keep it.

### As built (M3, 2026-11-17)

- **One request file instead of a daemon RPC.** omni ui validates a request against the M2 catalog and writes it to `.omni/runtime/binding-changes.json` (mode 0600, guarded by a short `wx` lock file). The request has role, from, to, by and reason. Whoever owns the role applies it, so the binding file changes only at a safe point. A newer request for a role supersedes the waiting one, and a pending request can be cancelled. Only model and effort change this way; a CLI switch or a topology change keeps the stopped-orchestrator binding apply in `binding-coordinator.js`, which is unchanged.
- **Ledger.** `binding.change.applied` is a session event, so a request made before any plan exists stays in the request file until a role applies it. There is no `binding.change.requested` ledger event.
- **Workers** (`lib/dual/binding-change-apply.js`). The change applies in `executeIsolatedAuthorityTask` before the attempt takes its lease, and only when no attempt of the same worker holds an active lease. The new model is reprobed (CLI version, and the model in its list).
  - On success the daemon writes the binding and the legacy manifest fields, then appends `binding.change.applied` with the capability.
  - The reducer replaces that worker's proven capability and moves the routed `model`/`effort` of every unfinished task of that worker. Routing pins a model per task at plan registration, so without this move the plan would always win.
  - Every proven capability stays in `capability.details.proven_history`. A handoff from an attempt that ran the old model still verifies, through `contractCapabilityProven`.
  - A failed reprobe marks the request failed and keeps the old model. A refused ledger append puts the binding back.
- **Reviewer.** The change applies inside the serialized review loop, before the next review reads its config. The verdict already records the reviewer's runtime and model.
- **Orchestrator** (`lib/ui/orchestrator-switch.js`, every 2 s).
  - A stopped pane takes the new model at its next start.
  - A running pane waits until the transcript shows the turn ended. Codex marks it with `event_msg` `task_complete` or `turn_aborted` after `task_started`; Claude with an assistant message whose `stop_reason` is `end_turn`.
  - Then the pane restarts with resume (`pty-host.restart`): `codex resume <id> -m <model>` or `claude --resume <id> --model <model>`.
  - Without a session id the change waits (`no_resume`). Starting a new conversation is left to the user, in M4.
  - A failed restart goes back to the old model.
- **Not covered.** Process-transport (non-isolated) worker tasks have no hook, so their changes apply only at the next session. The discussion's orchestrator-side model still comes from the Codex default, not from the binding. Not run live yet: Codex is out of quota.

## 5. M4 — UI

- A **model chip** in each pane header shows CLI · model · effort. Clicking it opens a menu with only the scanned models of that CLI. Each row shows label, id, resolution, hidden badge and effort choices.
- A **pending state** on the chip: `→ claude-opus-5-5 (high) · áp dụng ở attempt tiếp theo của worker-1`. Before it applies it can be cancelled.
- **Timeline rows** for requested and applied changes.
- **Setup and binding editor.** The hard-coded defaults go. The last pick is suggested (decision 4), with a warning when the scan no longer lists it. Nothing else is pre-filled.
- A **"Runtimes & models" panel**: per CLI its version, login, catalog source, `scanned_at` and the Quét lại button.

### As built (M4, 2026-11-17)

- **Chip.** Each role in the sidebar shows a chip `CLI · model · effort` (`models.mjs` `chipText`). Clicking it opens the **Models** view in the right panel for that role. The view can also be opened from the panel's "+" menu. A waiting change shows under the role as `→ opus (high) · áp dụng ở attempt tiếp theo của worker-1`; a failed one shows `⚠ không đổi được …`.
- **The sidebar is too narrow for a menu,** so the "menu" is that Models view. It shows:
  - a role picker;
  - only the scanned models of the role's CLI, each with label, id, the resolution (`→ claude-sonnet-5-5`), and `ẩn` / `mặc định` badges;
  - effort choices from the model, or else the CLI;
  - "Đổi" and "Huỷ" buttons.
- **Runtimes & models,** at the foot of the same view. Per CLI it shows version, login, catalog source, the scan time in the viewer's time zone and the model count. A stale scan shows its error, and "Quét lại" rescans.
  - Served by `GET /api/catalog[?refresh=1]`: one `probeAll` through the M2 cache with hidden rows included, cached in the server for 60 s.
  - `/api/state` now carries `binding_changes` (the last 20).
- **Timeline.** Requested and settled changes become rows, merged into the feed by time; the feed's own rows never move.
- **Defaults.** `gpt-4o`, `gemini-1.5-pro` and `claude-3-5-sonnet-20241022` are gone:
  - Without a binding, the binding editor starts empty, and its CLI select gets a "— chọn CLI —" option.
  - The single launcher refuses to start without a slot or a last pick (`UI_SINGLE_NO_SLOT`).
  - Setup suggests only the last pick. It warns when that pick's CLI is not ready or the scan no longer lists its model, shows such a model as "(không còn trong bản quét)", and pre-fills nothing else, not even after a CLI change.
- **Browser check** (a temporary project, no PTY, the real CLIs):
  - Claude's 13 models were shown with aliases resolved, and Codex's 10 with 2 hidden.
  - A request showed as pending in the sidebar, the view and the timeline; cancelling it showed "Đã huỷ đổi model".
  - Times appear in local time.
- **Binding editor** (fixed after review, 2026-11-17).
  - The Model field was free text, so Codex with `opus` could be typed and was caught only at preflight. It is now a select filled from `/api/catalog` with the chosen CLI's models (`editorChoices`).
  - Changing the CLI clears the model and the effort.
  - Effort lists only what the chosen model takes, or the CLI's own efforts when the model has no list (`keptEffort` keeps a still-valid effort across a model change).
  - A binding model that the scan no longer lists stays visible and marked.
  - CLIs that are not ready are disabled.
  - The preflight banner now builds its messages with `textContent`; the only `innerHTML` left is the static template.
- **Roles in the binding editor** (2026-11-17, user request "linh hoạt các vai"). This builds on the M3 rule that only model/effort changes skip the stopped-orchestrator apply.
  - **Tabs and limits.** The tabs come from the candidate (`roleIds`). Workers are added at the end and removed from the end, within `PRESETS` (`workerLimits`; `/api/state` carries `presets`).
  - **Apply** (`lib/ui/binding-apply.js`) is wired to `POST /api/bindings/apply`, which until now answered 503 for lack of a coordinator. It splits the candidate against the binding in force:
    - **Topology** (added or removed workers, a CLI switch) re-runs `runSetup` with `displace: false`. Roles whose model changes keep their current slot in that run.
    - **Model and effort** changes become M3 requests.
  - **Topology guards:**
    - no active lease;
    - no unfinished task of the session on a removed or CLI-switched worker (a task without a worker counts as worker-1);
    - the orchestrator pane stopped before its CLI is switched;
    - new and switched slots must be listed by their CLI's scan.
  - **Preset locked.** The preset is locked in the editor: the pipeline file is never rewritten by setup.
  - **Engine role types.** The engine still has exactly three role types (orchestrator, worker, reviewer in `.omni/squad/roles`). A new kind of role would need the pipeline and the daemon to know it, and is not part of this change.

## 6. Order of work and tests

Each step is its own commit, has `node:test` cases that fail before the change, and must be green in both the normal and the loaded `npm test`.

1. **M1 names.** Display helper, real runtime in bindings and meta, legacy readers. Tests: no `astra`/`argon`/`agy`-as-worker text in rendered UI or meta; old journals replay.
2. **M2 discovery.** Codex `model/list`, Claude `list_models`, agy unchanged, catalog cache. Tests: parsers against recorded fixtures, fallbacks, staleness and version-change rescan. A live check on this machine is listed in the PR, not run in CI.
3. **M3 apply.** Ledger events, per-attempt capability reprobe, reviewer meta, orchestrator restart-after-turn. Tests:
   - a worker model changed between attempts runs attempt 2 on the new model with a new capability;
   - a change requested mid-turn waits;
   - an invalid model or effort is refused;
   - the coordinator still refuses topology changes while busy.
4. **M4 UI.** Chip, menu, pending state, timeline, panel, defaults removed. Tests: server routes and store reducers; the browser check uses the existing UI test harness.

## 7. Not in scope

Per-task model overrides in the plan file, automatic model escalation on NEEDS_FIX, and cost display.
