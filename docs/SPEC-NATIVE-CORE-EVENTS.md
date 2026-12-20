# Omni Native and Rust Core

The wire contract is **`native/IPC.md` in the Rust Core checkout**. This file documents the Swift presentation boundary. The original in-process Atlas Store scenario remains available for previews and tests. Its mock-only commands do not define RPCs.

## Production transport

The [Swift transport](../apps/macos/OmniKit/Sources/OmniCore/IPC/RustCoreClient.swift) uses newline-delimited JSON-RPC 2.0 over `$OMNI_NATIVE_HOME/core.sock`, defaulting to `$HOME/.omni-native/core.sock`. One request and one response use each connection. Swift verifies protocol 1, checks capabilities from `v1.health` and decodes snake_case keys and Unix seconds. A client session cannot enable paid submissions. Core validates every operation.

```swift
let client = try await RustCoreClient.connect()
let snapshot = try await client.snapshot(runID)
let cursor = CoreIPC.Cursor(runID: runID, after: lastApplied)
let events = try await client.events(after: cursor, through: snapshot)
let activity = events.map { $0.activity(in: snapshot.run) }
// Apply the complete batch before saving snapshot.throughSeq.
```

Use signed integer run IDs, scoped task strings and one cursor per run. Database sequences are global and survive service restarts. Keep those cursors out of the mock store's contiguous sequence counter. The snapshot is authoritative for state. Reconnection never starts work. Use the real reviewer from the team and the graph executor for activity. Keep revision, workspace attempt and task attempt separate.

| Presentation intent | Rust v1 |
| --- | --- |
| Open project | File > Mở dự án… opens a real window per folder (`RustWindow(project:)`). The sidebar lists `v1.history` pages grouped by canonical project and restores the last run shown for that folder. Selecting a row attaches to that run; a refresh started for another run is discarded. |
| Create run | `CoreNewRunSheet` loads a saved team, then `RunDraft` collects one of rehearse, live, develop or coordinate, the test file, exact edit, create and shared grants, fallback workers and manual recovery. Invalid drafts stay editable. A rehearsal strips file and skill grants. Launch variables remain for development. |
| Plan | `DesktopState.plan` carries the version, changes since the previous version, dependency waves and the named reviewer. Approval and change requests send the version on screen. |
| Lead | send_lead_message queues advisory text. `DesktopState.lead` tracks queued, delivered, answered, failed and undelivered by message_id. Chat never approves or revises a plan. |
| Progress | RustSession folds snapshot and bounded pages into one local desktop event. RunStore replaces the visible state and appends only the log delta. |
| Task | Turn controls target the displayed task_id and turn_id. Run controls pause, resume and cancel the run. `DesktopState.graph` and `recovery` show owner, executor, wave, task attempt, checkpoint reuse, shared paths, replans and selections. Recovery offers only the gate's workers, bound to its version. |
| Retry run | Offered for failed, interrupted and cancelled runs, including failures before planning. New key and parent ID. Sharing the prior handoff requires a preview and confirmation. |
| Review | The correction gate binds finding_ids, task_id, note and version. Selections are validated against the displayed task. `DesktopState.validation` clears build and test evidence on a correction and shows revalidation until the next review. A general finding has no path or line. |
| Export | `DesktopState.candidate` is run-level: one row per manifest path with owners and merge method, plus tested and reviewed digests. decide_candidate accepts or rejects the whole candidate by the digest on screen. Copy and Save fetch fresh patch bytes; a Core error discards the preview. Integration still requires the terminal. |

Both app entry points open a RustWindow for a chosen folder, and also when OMNI_NATIVE_PROJECT or OMNI_NATIVE_RUN_ID is present. See native/DESKTOP.md in the Rust checkout. Other launches retain the Atlas preview. Run `bash native/test-swift-contract.sh /path/to/apps/macos/OmniKit` from the Rust checkout to verify both paths through the real socket.

## In-process mock encoding

The following encoding applies only to local CoreEvent fixtures. Do not send it over the socket.

The Swift types use the default synthesized `Codable`, which gives these shapes:

| Swift shape | JSON | serde equivalent |
|---|---|---|
| struct | object with camelCase keys | `#[serde(rename_all = "camelCase")]` |
| enum without values, `String` raw value | string, e.g. `"cook"` | unit variants, `rename_all = "camelCase"` |
| enum case without values, inside an enum that has values elsewhere | `{"connected":{}}` | struct variant with no fields, `Connected {}` |
| enum case with labelled values | `{"running":{"step":"draft"}}` | externally tagged struct variant |
| `Date` | ISO 8601 string, UTC | `chrono::DateTime<Utc>` with RFC 3339 |
| optional | key left out when `nil` | `#[serde(skip_serializing_if = "Option::is_none")]` |

Every enum case that carries data has labelled values. That way the synthesized JSON never has positional `_0` keys.

## CoreEvent

```json
{"at":"2027-01-15T08:00:00Z","payload":{...},"seq":42}
```

- `seq` (`u64`) increases by one per event on a connection. The app drops duplicates and never reorders the visible log.
- `payload` is exactly one of:

| Key | Value | Meaning |
|---|---|---|
| `connection` | `{"state": ConnectionState}` | Link state changed |
| `runUpdated` | `{"run": Run}` | A run's goal, stage, plan version or task list changed |
| `taskUpdated` | `{"task": SquadTask}` | A task changed state, attempt, files or draft |
| `log` | `{"entry": LogEntry}` | One activity line |
| `attention` | `{"attention": Attention}` | Something needs the person |
| `reviewFinished` | `{"review": Review}` | The reviewer finished |
| `coreRestarted` | `{"at": Date, "interruptedTaskIDs": [String]}` | Core restarted. These turns were cut off, and nothing restarts on its own |

### ConnectionState
```json
{"connected":{}}
{"reconnecting":{"attempt":3,"snapshotAt":"2027-01-15T08:00:00Z"}}
{"offline":{"reason":"socket closed"}}
```
Only `connected` accepts commands. While reconnecting, the app keeps showing the snapshot taken at `snapshotAt`.

### Run
```json
{"goal":"…","id":"R1","mode":"real","planVersion":2,"projectID":"atlas","stage":"cook","startedAt":"…","taskIDs":["T1"]}
```
- `mode` is one of `rehearsal` or `real`.
- `stage` is one of `think`, `skill`, `plan`, `cook`, `check`, `fix`, `accept` or `ship`. The person decides at `plan`, `accept` and `ship`.

### SquadTask
```json
{"attempt":1,"draft":{"applied":false,"files":[{"added":42,"diff":"…","path":"src/auth/providers/apple.ts","removed":0}]},
 "filesRead":["src/auth/session.ts"],"id":"T1","model":"claude-sonnet","role":"Auth","runtime":"claude",
 "scope":{"denied":[".env*"],"propose":["src/auth/**"],"read":["src/auth/**"]},"state":{"running":{"step":"draft"}},"title":"…"}
```
- `runtime` is one of `codex`, `claude` or `agy`.
- `state` is one of these: `{"waiting":{}}`, `{"running":{"step":String}}`, `{"interrupted":{"reason":String}}`, `{"needsYou":{}}`, `{"proposed":{}}`, `{"reviewPassed":{}}`, `{"reviewFailed":{}}`, `{"accepted":{}}`, `{"rejected":{}}` or `{"cancelled":{}}`.
- `draft.applied` is always `false` in this phase. This fixture only simulates proposals. Production build, test and integration states come from Rust.

### LogEntry
```json
{"actor":{"role":{"name":"UI"}},"at":"…","kind":"error","raw":"status: 503","seq":7,"text":"…"}
```
- `actor` is one of `{"you":{}}`, `{"lead":{}}`, `{"omni":{}}` or `{"role":{"name":String}}`.
- `kind` is one of `run`, `plan`, `approval`, `dispatch`, `command`, `fileRead`, `skill`, `proposal`, `error`, `attention`, `note`, `quota` or `check`.

### Attention, Review
```json
{"detail":"503","id":"A1","taskID":"T2","title":"T2 dừng"}
{"correctionAttempt":1,"findings":[{"id":"F1","line":58,"path":"src/auth/providers/apple.ts","severity":"mustFix","title":"…"}],"taskID":"T1","verdict":"fail"}
```
- `severity` is either `mustFix` or `suggestion`.
- `verdict` is either `pass` or `fail`.
- The correction limit is 2. Core refuses a third correction attempt.

## Rust Core P1 and P2 reads in the SwiftUI app

Each method is used only when `v1.health` lists it. Without it the app keeps the older behavior.

| Method or field | Where it appears | Rule the app keeps |
| --- | --- | --- |
| `v1.projects`, `v1.history {project, before}` | Sidebar: the open project's runs, then "Dự án khác" | Separate exclusive cursors. Selecting another project opens its latest run and nothing is dispatched. |
| `v1.timeline` | Activity tab | Pinned `through`, `next_after` cursor kept apart from the event cursor. Text is built from selected fields only. Chat text stays in the AI Lead tab. Unknown kinds show their name. |
| `snapshot.roles`, `snapshot.skill_manifest` | Tasks tab, "Lead và reviewer" | The effective CLI next to the original team. A manifest records preparation, not use. |
| `graph.waves`, `graph.edges`, `blocked_by` | Graph layout | Core's waves win over waves derived from `depends_on`. |
| `v1.providers {id}` | Nhà cung cấp | Auth and quota are what one run observed. No balance, reset time or login check is inferred. |
| `v1.extensions` | Skills, MCP & plugin | Read-only. Inventory `skill_pins` are current digests. Saved pins live on the preset. A mismatch is never replaced in one step. |
| `fallback_clis`, `skill_pins` | Team editor and every team round trip | Carried through unchanged. A partial pin map blocks save and submit. |
| `v1.ship`, `v1.export_patch` | Ship inspector and stale notice | The tested digest is shown apart from the candidate digest. Decisions and export use the candidate digest. Export requires `ready` and a matching SHA-256 over the exact UTF-8 bytes. |
| `v1.git_status` (P3) | Ship inspector, "Nhánh Git cục bộ" | Read on each new snapshot, after a reconnect, when the candidate changes and on "Đọc lại". The selected candidate, local branch, integrated checkout and release are shown as four separate outcomes. Show a selectable terminal command when ready without native delivery. |
| `v1.git_delivery` | Local branch confirmation sheet | Send the exact ready status fields after review. Core asks the human separately on macOS. Refresh Git status on success, cancellation or uncertain transport. Never infer checkout integration from a branch receipt. |
| `v1.ship_draft` (P3) | Ship inspector, "Bản nháp PR và phát hành" | Requested only for a `ready` Ship digest. A response for another run or digest is dropped. A response claiming publication is rejected. Text is shown as untrusted plain text with copy actions and nothing is posted. |
| `v1.github_status` (P4) | Ship inspector, "Bản nháp trên GitHub" | Local receipts only, read with Git status and again after `github_pending` or `github_verified` events and on reconnect. PR and release slots are separate: an empty slot means no recorded attempt, pending means uncertain, verified means a draft observed at the recorded time. A reply for another run or with a slot under the wrong kind is refused. Pending slots show the `github-check` command as selectable text. The URL is selectable text, never opened by the app. Merges and published releases are never inferred. |
| `v1.github_tracking` (P5) | Ship inspector, under each GitHub receipt | Cached observations only, read with the receipts and again after `github_observed` or `github_refresh_failed` events and on reconnect. A reply for another run, or with a slot whose kind or sequence is inconsistent, is refused. PR and release are shown separately: no observation, a failed latest refresh (older data labeled "Dữ liệu cũ" with its own time), CI counts, review decision, target movement, merge state, reviewed commit and merge commit. Only a `passed` CI summary reads as passing. A published prerelease counts as published. Verified receipts show the `github-refresh` command as selectable text. |
| `v1.recovery_status`, `v1.recover` (P6) | Tasks inspector "Chạy lại run": a "Khôi phục phiên" section for interrupted runs; a banner in the AI Lead tab points there | Each method is negotiated on its own. Status is read only for interrupted runs, with the other run reads; it shows the phase, the pending gate as history and checkpoint IDs as candidates. Only `available` offers "Khôi phục phiên…", behind a confirmation that explains the fresh checks and CLI quota; `recovered` opens `recovered_id`; other and unknown states are explained and offer nothing. The request key is saved per Core home and parent before sending and reused until a child is opened; a refusal rereads the status and follows an existing child. Opening the child resets cursors, turns, gates, chat and cards, and commands bound to the parent are refused. Older daemons keep the ordinary retry, which never starts by itself. |
| `v1.reply_preview`, `v1.steer`, `v1.decide_steering` (P10) | AI Lead thread rows show a live draft under an unanswered question; Tasks inspector "Đổi chỉ dẫn" on unstarted tasks; a separate steering inspector for the proposal | Each method is negotiated on its own. Previews are polled only for unanswered rows of a running run, replaced by generation and revision (generation zero after a restart reads as fresh), dropped on discarded, unavailable, cancellation or run change, and never shown once the saved answer exists. Steering is offered only for IDs in `steering_tasks` with no pending request or open gate; one key and the exact text are kept for a manual resend after a lost reply. The proposal shows before and after in full; Accept (⌘↩) and Reject send a key fixed by run, request, version and choice, so a resend replays and a decision Core already saved is never sent again. Outcomes, including expiry, come from the filtered timeline without instruction text. An interrupted steered run reports `retry_required`. |
| `v1.quota`, `v1.set_quota_policy` (P11) | "Hạn mức CLI" in the plan inspector, the run inspector with no task selected and the retry inspector; waits for one task in its task inspector | Each method is negotiated on its own. Quota is read with the other run reads and again on reconnect. The toggle and maximum wait default off and are sent only by "Lưu chính sách chờ"; one key and value per run are saved per Core home before sending and reused only for the same value, and the shown policy is always read back, so a replayed older receipt changes nothing. The configured value and `active` are shown separately. Waits show provider, role or task, state, the absolute reset with a local countdown, and the retry left only while open; a missing reset reads as no reliable deadline. Paused, disabled, cancelled and interrupted waits are explained and never start a timer in the app. Recovered children start off. |
| `v1.tools`, `v1.tool_request`, `v1.decide_tool` (P12) | "Lead được xin tra cứu bằng công cụ cục bộ" in the new run sheet; one tool gate inline in the AI Lead thread; "Công cụ cục bộ" in the plan and run inspectors | All three methods are negotiated before the option appears. It is off by default, refused for rehearsal, sent as `local_tools: true` only when on, and not carried into a retry. The inspector separates the owner registry (absent, blocked, ok), each adapter (trusted, unavailable, blocked, eligible for the current Lead) and passive project MCP and plugin declarations. The live gate shows the private preview: adapter, operation, transport, read-only access, time limit, exact arguments, file paths, executable SHA-256, input and request digests. Allow once and Deny have no default; each decision uses one retained key, resent only by the person with the same choice. Reconnect rereads the snapshot, tools and timeline and matches run, request and version; stale, paused and closed gates disable both actions. Receipts and plan provenance show digests only; activity text never carries arguments, paths, output or stderr. Swift never runs an adapter or edits tools.json. |
| `v1.propose_replan`, `v1.replan`, `v1.decide_replan` (P13) | "Lead được đề xuất đổi cấu trúc đồ thị giữa các đợt" in the new run sheet; "Đề xuất đổi cấu trúc…" above the AI Lead composer; one structural card per request inline in the thread; a review sheet with a diff list and a before/after wave graph | All three methods are negotiated before the option appears. It is off by default, allowed only for interactive coordination, sent as `structural_replans: true` only when on, and not carried into a retry. The action is enabled only while `snapshot.can_propose_replan` is true; it is separate from chat and P10 steering. Each proposal and decision saves its key and exact payload per Core home before sending; an unknown outcome is resent only by the person with the same payload, and Core's replayed receipt settles it, also after a restart. Cards from the person and from the Lead's recovery suggestion sit at the request's first timeline position and show queued, pending, applied, rejected and expired states. The sheet shows reason, owners, file sets, executor overrides, before and after edges, retained checkpoints, invalidations, replacements and remaining waves from `v1.replan` only. Accept and Reject have no default and are enabled only for the matching live gate, run, request and version while the run is running; `requires_new_run` allows rejection only and offers a separate new-run sheet. After a decision the snapshot, graph and agent pages are reread; agent cards keep replaced history and link `replaces` and `replaced_by` both ways. Activity text carries IDs, versions and counts only. Swift never applies a graph or broadens grants. |
| `v1.memory`, `v1.save_note`, `v1.forget_note`, `v1.context_budget` (P14) | "Ghi chú dự án" in the sidebar (paged list, origin links, explicit Save, Edit and Forget, 2048-byte UTF-8 counter, credential warning); "Ghi chú cho Lead" in the new run sheet; "Nháp ghi chú từ hội thoại" above the AI Lead composer and "Sửa và lưu thành ghi chú…" under the draft answer; "Ngữ cảnh của Lead" in the plan and run inspectors | All four methods are negotiated before anything appears. Notes belong to the canonical (realpath) project directory; switching projects starts a new list and two same-named folders never share notes. Every save and forget saves its key and exact payload per Core home and project before sending; an unknown outcome is resent only by the person, and Core's replayed receipt settles it, also after a restart or deletion. A Core refusal, including a stale version, refreshes the list and leaves the editor's text untouched; the editor offers to rebase on the newer version. Selection starts empty on every new run, holds at most eight exact `id,version,digest` references in priority order, is sent as `lead_notes` only for non-rehearsal jobs and is not carried into a retry. The draft action sends one fixed request through ordinary keyed P7 chat; nothing is saved until the person edits and presses Save. The budget section shows status (unavailable, ready, mandatory_overflow, selection_changed), bytes by section, the labeled byte/4 estimate, included note and message IDs and omission reasons, and offers a fresh run when the selection changed or recovery reports changed inputs. Forget explains that earlier conversations and provider transmissions cannot be retracted. Swift never opens SQLite, logs note bodies or saves model output by itself. |
| `v1.chat`, `v1.conversation` (P7) | AI Lead tab, the default surface of an interactive run | History is read on selection, reconnect and every run event; older pages use `next_before` with the first page's `through_seq`. Rows merge by message ID and the higher `updated_seq` wins; unresolved rows outside the latest page are reread one by one. Replies for another run or a stale selection are dropped. A send keeps one key and the exact text until Core answers; a lost reply keeps them for "Gửi lại" and blocks other sends, while a Core refusal clears them. Delivery state is shown apart from the answer. The composer is multiline, follows `can_send` and the UTF-8 `max_text_bytes`. A recovered child links to its parent's thread. Older daemons keep the legacy inbox. Chat text never reaches Activity or its export. |
| `v1.questions`, `v1.answer_questions` (P8) | AI Lead tab, inline in the thread; "Lead được hỏi lại" in the new-run sheet | `interactive_questions` is sent only when health offers both methods; retries keep the run's flag. History is read with the P7 thread and interleaved with chat by `opened_seq` and `answered_seq`. Only a live `clarification` gate with the same question ID and version, on a running run, enables the form: radio buttons, checkboxes and text with an explicit Submit, optional omissions, marked (never preselected) recommendations and free text when `allow_other`. Drafts are kept per run, question ID and version. Answers are normalized to question and declared choice order; a lost receipt keeps one key and payload for "Gửi lại", a refusal clears it and rereads the snapshot. Plan approval keeps its own gate and version. Restart shows unanswered groups as interrupted; a recovered child has its own history. Question text stays out of Activity. |
| `v1.agents` (P9) | AI Lead tab: one "Lead đã giao việc" group in the thread (also above the legacy inbox) | Read with the P7 thread on every refresh and reconnect: page one fixes `through_seq`, later pages send `next_after` with it; cards merge by run ID and `card_id`, ordered by `first_seq`, and a page for another run or an older bound is ignored. Run changes clear the deck. Each card shows owner and executor, state, wave, dependency links and checkpoint reuse; expanded, every attempt shows its configured route, the observed route or "chưa ghi nhận", skipped calls as "không chạy CLI", whole-turn time or "không rõ thời gian", and no time for reused work. Reviewer provider observations stay inside the review attempt. Expansion is kept per run and card across refreshes. Links open Tasks, the graph layout or Activity; cards carry no commands. Older daemons show no cards. |
