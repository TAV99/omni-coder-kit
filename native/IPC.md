# Omni Core local protocol v1

This document defines the v1 wire contract for Rust Core, the terminal client and the Swift OmniCore module. Rust owns scheduling, authorization, review evidence and persisted state. The app connects through `RustCoreClient`. The Swift `OmniCore` protocol and `CoreEvent` describe presentation intents and mock scenarios. Their synthesized Codable shapes stay inside the app.

The [P15A scenario observations](P15.md#scenario-observations-for-p15b) describe expected results for client comparisons. The fixture files are test data. All requests use the existing v1 wire format.

## Discovery and compatibility

- Resolve the private service directory from the absolute `OMNI_NATIVE_HOME` override or `$HOME/.omni-native`. Core creates it with mode 0700. The macOS client verifies the directory owner, permissions and socket peer UID. Keep blocking I/O and JSON decoding off the main actor.
- Start `omni-core up` on demand. Connect with `v1.health`, require integer `protocol == 1` and check the fully qualified names in `methods`. Availability of a method says nothing about whether it is valid for this run. Reconnect and negotiate again after a transport failure. No command runs automatically on reconnect.
- A pre-discovery v1 daemon can omit `methods`. The Swift client treats missing capabilities as unavailable. Restart an older service when idle before using the desktop client. Existing CLI requests still work.
- New fields and event kinds are additive. Ignore unknown result fields, preserve unfamiliar phase/status strings and display unknown event kinds without inferring success. Breaking changes require a new protocol major and method prefix.
- Only Core and the local human integration CLI open SQLite. Detaching a client does not stop a run. The desktop client exposes CLI-only submissions and no remote service shutdown, integration or publishing operation.

### Fresh editing on Phase A Core

Negotiate `isolated_default` and the [worker capabilities](WORKER-IPC.md) before creating an editing run. Core normalizes fresh develop and coordinate requests to interactive isolated task editing with checked patches and private artifacts. A fresh preflight checks selected CLI availability and sign-in and pins eligible editor versions before planning. Scope grants remain mandatory. Historical policy defaults below describe older services and archived jobs.

### Lead conversation before a run

[Lead Discovery, Design Review and Dynamic Team Assembly](LEAD-DISCOVERY.md#wire-contract) are additive on `codex/lead-design`. Negotiate `v1.discovery_open`, `v1.discovery_list`, `v1.discovery_read`, `v1.discovery_send`, `v1.discovery_cancel`, `v1.design_propose`, `v1.design_edit`, `v1.design_decide`, `v1.team_propose` and `v1.design_start_plan`. A discovery thread ID and a run ID belong to separate namespaces. Only the last command creates a run. Its receipt has the existing start shape. Approving the displayed plan remains a separate run decision.

[Thread continuity, routing and worker dialogue](LEAD-CONTINUITY.md) add `v1.thread_timeline`, `v1.thread_rename`, `v1.thread_archive`, `v1.thread_fork`, `v1.provider_registry`, `v1.team_route`, `v1.worker_dialogue` and `v1.worker_answer`. Require the thread capabilities before using `query` and `archived` on `v1.discovery_list`. Require both worker methods before offering `worker_questions` on a start or assembly request. Use live `snapshot.worker_questions` for pending input. The thread cursor, discovery version, task turn ID and run event sequence serve different purposes.

[Execution policy and usage](LEAD-EXECUTION.md) add `v1.execution_report` with `id`. Negotiate this capability before sending `execution_policy` on `v1.start`, `v1.team_route` or `v1.team_propose`. The policy appears in the assembly, plan gate and graph. The job keeps it through recovery. `worker_context_limit` indicates a local prompt refusal. See the [report fields and accounting limits](LEAD-EXECUTION.md#report-contract).

[Run budgets](LEAD-EXECUTION.md#run-budget) require `v1.execution_report` and `v1.health.run_budget_capabilities` version 1 on the current connection. Validate `max_calls` and `max_auto_retries` against the reported bounds before writing `execution_policy.run_budget`. An older client must preserve the reviewed policy and decline unsupported writes. Read `run_budget` in the execution report for reserved and remaining counts. Required work may end with `run_call_limit` or `auto_retry_limit`. These local decisions give no evidence about account quota or sign-in.

[Worker capability negotiation](WORKER-IPC.md) uses optional `v1.health.worker_capabilities` alongside the method checks. Require version 1, the corresponding features and valid limits for new writes. Renegotiate on reconnect. Missing support leaves legacy policies available. Decode historical results independently.

[W5 worker operations](WORKER-PROVIDERS.md) add optional `execution_policy.worker_tools` to W4 isolated task execution. The object requires `versions` (a nonempty map of CLI names to exact version strings), `max_calls` (2–8 per dispatch) and `timeout_seconds` (1–180 per model call). The assembly, gate, graph and recovery retain the policy. Require the `worker_tools` and `isolated_workspace` features. Only use explicitly approved, eligible CLI pins. No new RPC executes worker operations.

[W6 context selection](LEAD-EXECUTION.md#w6-adaptive-worker-context) adds optional numeric `attempts[].compaction` to `v1.execution_report` when an editing call omits old results. The report retains byte counts and range coordinates without source. The request and policy are unchanged. Old records remain readable. Use a compatible Core to reopen runs with compacted samples because older strict journal decoders may reject the extra field.

[W7 private artifacts](WORKER-ARTIFACTS.md) add optional boolean `execution_policy.worker_artifacts`. Send true only with the `worker_artifacts` feature and a valid `worker_tools` policy. Omitted or false keeps the inline journal format. The private BLOB stays in Core. Use a compatible build to reopen opted-in state.

[W4 isolated execution](WORKER-ISOLATION.md) adds the opt-in policy value `workspace: "isolated"` with required `worker_context: "task"` on a W4-capable Core. Only isolated task workspace items include `isolation_digest`, a SHA-256 binding to the current run and attempt. The original method shapes remain available. Require the `isolated_workspace` feature and both task workspace methods before enabling this option.

[Task worktrees](LEAD-WORKTREES.md#read-contract-and-desktop-handoff) add `v1.task_workspaces` with `{id}` and `v1.task_diff` with `{id, seq, path}`. Check both methods before sending `execution_policy.workspace` set to `git_worktree`. Only the diff response includes source. Each sequence refers to one completed submission before shared-file resolution. The default `snapshot` workspace leaves existing policies and events unchanged.

### Service health and final writes

`v1.health` reads service counters independently of the SQLite writer. Treat `running` as occupied execution slots, including pending Lead discovery turns and slots reserved for final database retries. A run can temporarily retain its last journal status while its execution controls are closed. Refresh the snapshot after a rejected control. The final status and its event commit together. A failed final write can leave the run `interrupted` even when the daemon stays up.

If neither the final write nor the interruption record can commit, health adds `"restart_required":true`. Missing means no such signal. Core refuses new execution slots, including recovery children. Existing receipts can still replay. Allow outstanding work to drain, resolve the storage issue and restart the service from the terminal. Recheck history and recovery eligibility. Never automatically retry a prompt or infer completion from a zero running count.

### Terminal error codes

`v1.run` and `v1.snapshot.run` can include the same optional `error_code` string. The existing `error` message remains available. Display localized text from the code. For an absent or unfamiliar code, show a generic message appropriate to the status and keep technical details behind an explicit action. Never infer authorization to retry, reassign or recover from a code. Consult the current gate and recovery status.

| Code | Status | Meaning |
| --- | --- | --- |
| `service_interrupted` | `interrupted` | The service reopened an unfinished run. Review history before any explicit recovery. |
| `settlement_failed` | `interrupted` | Saving the final result failed. The interruption itself was recorded. |
| `quota_exhausted` | `failed` | A required CLI hit its limit or the affected task ran out of permitted executors after a quota failure. Inspect `v1.quota` for any known reset. |
| `worker_tools_unavailable` | `failed` | Check the approved CLI version and handshake. Review the transport before starting another job. |
| `worker_tool_denied` | `failed` | Core rejected the operation or final patch. Inspect the task grant, snapshot and required anchors. |
| `worker_tool_limit` | `failed` | The worker consumed its approved model calls before producing a final patch. Review task size and budget. |
| `workspace_failed` | `failed` | Core could not verify a private task worktree. Check system Git and temporary storage before retrying. |
| `no_authorized_worker` | `failed` | No eligible executor remains for a required task. Check grants and team configuration. |
| `recovery_exhausted` | `failed` | The worker recovery revision budget was consumed. |
| `auth_required` | `failed` | A required CLI rejected sign-in. Show the affected executor from task attempts where available. Sign in outside the app before considering a manual retry. |

SQLite v3 stores the terminal message. Core derives the optional field on read from known terminal forms, including existing records. Unknown errors and other statuses omit it. This projection never scans old task attempts to infer the final outcome. A successful run can contain earlier quota failures. No schema migration, additional event or cursor change is required.

A refused `v1.start` or `v1.recover` due to execution capacity can also include `error.data.reason`. This is a JSON-RPC error, independent of a stored run's `error_code`. Preserve the existing numeric `code` and `message`.

```json
{"jsonrpc":"2.0","id":7,"error":{"code":-32000,"message":"Service is busy","data":{"reason":"restart_required"}}}
```

- `service_busy` means all slots are occupied. Wait for capacity and request a fresh user decision.
- `restart_required` means the service could not record a final write or its interruption. Refresh health and follow [service recovery](#service-health-and-final-writes). A previously committed receipt can still replay. An unrelated refusal need not carry a reason.
- Older Core versions can omit `data`. Ignore unknown data fields and reason strings. Refresh health after a refusal or reconnect instead of relying solely on connection-time counters.

## Wire format

One JSON-RPC 2.0 request per connection to `<home>/core.sock`. Send a UTF-8 JSON object on one line with a final LF. Read one response line. Limits including LF are 256 KiB inbound and 4 MiB outbound. Always send object params and a signed integer ID or a string ID up to 128 bytes. Batch requests and notifications are unsupported.

```json
{"jsonrpc":"2.0","id":7,"method":"v1.events","params":{"id":1,"after":14}}
```

An example final page for a rehearsal follows.

```json
{"jsonrpc":"2.0","id":7,"result":[{"seq":15,"agent":"Core","phase":"accept","kind":"awaiting_human","message":"awaiting_human","at":1797178763}]}
```

On error expect `error.code` and `error.message`. Codes are -32700 for parsing or framing, -32600 for invalid envelopes, and -32000 for method, state or validation errors. A broken connection can leave submission outcome unknown. Retain the key and original payload before the first send. Replay that exact submission if needed. Transport IDs only correlate requests.

## Methods

The table omits the wire prefix `v1.`. A question mark denotes an optional parameter.

| Method | Parameters | Result |
| --- | --- | --- |
| health | {} | protocol, version, pid, running count, supported wire names in `methods`, optional `worker_capabilities`, `run_budget_capabilities` and `restart_required` |
| probe | {} | Array of provider, version, available, detail and optional `worker_pin_eligible`. Availability means the CLI printed a version |
| teams | {} | Up to 500 preset names sorted by name |
| team | name | Agent array |
| save_team | name, team | saved preset name in `saved` |
| start | Job fields below | id and replayed flag |
| memory | project, before?, limit? | [P14](#p14-project-memory-and-context-budgets) private project notes |
| save_note | project, key, body, origin_run?, id?, version? | Create or replace one reviewed note |
| forget_note | project, id, version, key | Versioned deletion receipt |
| context_budget | id | Latest Lead prompt budget and omissions |
| propose_replan | id, key, text | [P13](#p13-structural-replans) keyed change request |
| replan | id, request_id | Private proposal and current state |
| decide_replan | id, request_id, version, decision, key | Keyed accept or reject receipt and effective graph version |
| tools | id | [P12](#p12-local-tool-grants) registry, passive declarations and run requests |
| tool_request | id, request_id | Private preview of a single scoped lookup |
| decide_tool | id, request_id, version, key, decision | Keyed allow_once or deny receipt |
| quota | id | Policy, normalized observations and historical waits |
| set_quota_policy | id, key, max_wait_seconds | Keyed policy receipt, zero disables |
| reply_preview | id, message_id | Transient Lead text or committed final reply |
| steer | id, key, task_id, text | Keyed queued instruction-change request |
| decide_steering | id, key, request_id, version, decision | Keyed accept or reject receipt |
| agents | id, through?, after?, limit? | Source-free delegated cards and attempts |
| questions | id, through? | Private clarification history |
| answer_questions | id, question_id, version, key, answers | Keyed answer receipt |
| chat | id, key, text | [P7](#p7-ai-lead-conversations) durable, replay-safe message receipt |
| conversation | id, before?, through?, limit? | Paged Lead exchanges and current send availability |
| recovery_status | id | [P6](#p6-crash-recovery) local eligibility, checkpoint IDs and prior gate |
| recover | id, key | Child id and replayed flag for an interrupted CLI session |
| projects | before?, limit? | Canonical project paths grouped by latest run ID, newest first |
| history | before?, project?, limit? | Runs in descending ID order. Each has id, project, status, phase, started, finished, rehearsal, mode, parent, through_seq and a goal excerpt |
| timeline | id, after?, through?, limit? | Filtered run activity with a stable upper bound and cursor, including role and task recovery |
| providers | id? | CLI versions plus observed outcomes from the selected run. Omit id for discovery only |
| run | id | All job fields plus id, status, phase, started, finished, output and error. The last three may be null. Optional [error_code](#terminal-error-codes) |
| graph | id | Coordinated run status, current attempt, tasks, shared_files and workspace_digest |
| snapshot | id | Consistent `{run, graph, through_seq, roles}` as of one SQLite read transaction. Graph is null outside coordinate mode |
| events | id, after?, through? | Up to eight rows ordered by seq in the interval `after < seq <= through`. Defaults are zero and the largest signed 64-bit integer |
| pause, resume, cancel | id | id and current requested status. Cancellation is asynchronous |
| handoff | id | Text excerpt from the last 12 eligible events excluding chat, internal checkpoints and task completions, up to 380 characters per message, bounded to 8 KiB |
| stop | {} | stopping flag. Refused during active work |
| mcp_inventory | project | [Phase C](#phase-c-project-mcp-gateway) project servers, found declarations and the run limit |
| mcp_configure | project, action, id?, pin?, role?, operation?, enabled?, key?, value?, limit? | `{"ok":true}` after any required macOS confirmation |

## Reconnecting and polling

Timestamps are Unix seconds. A run ID is a positive signed 64-bit integer. A task ID is a string scoped to one run. Event `seq` is a persistent global SQLite integer. Gaps within one run are normal. Restarting the process does not reset it. Keep the cursor per service database and run. Keep local presentation sequence numbers separate.

1. Request `v1.snapshot` for the selected run. It includes the full `v1.run` result, the matching `v1.graph` view for coordinated jobs, and the last event sequence for that run.
2. Page `v1.events` from the last applied cursor up to the snapshot's `through_seq`. Ignore duplicates. Advance by the last returned sequence, never by the number of events. Discard a partial batch on transport failure and resume from the prior applied cursor.
3. Apply the snapshot as current state and use the ordered events for activity. Persist the new cursor only after applying the batch. Do not reapply old task transitions over a newer snapshot. Poll active runs roughly every 250 ms. Drain the last page at settlement and refresh on foreground entry after local integration.
4. A backwards cursor, mismatched run or missing final row requires resynchronization. Never resubmit a job just to rediscover state.

Example bounded activity request for a snapshot ending at 78

```json
{"jsonrpc":"2.0","id":"c-18","method":"v1.events","params":{"id":3,"after":42,"through":78}}
```

## Swift type mapping

| Swift | Wire semantics |
| --- | --- |
| `CoreIPC.Job` | Immutable submission. Use POSIX realpath, the complete preset snapshot and the same key and payload on transport retry. Swift creates CLI-only agents and sends `allow_paid: false`. |
| `CoreIPC.Mode` | Rehearse sets rehearsal. Live has no test. Develop supplies a test. Coordinate additionally sets coordinated. Only the last two accept edit grants. |
| `CoreIPC.Run` | Status is distinct from phase. Optional coordinated defaults to false. Resolve reviewer by role in the frozen team. The plan phase alone does not imply a human approval gate. |
| `CoreIPC.Graph` | Attempt is the workspace attempt. Revision counts worker recovery decisions. Neither is a human plan version. |
| `CoreIPC.Node` | Worker owns the grant. Executor identifies the current agent. Task attempt counts task starts within this run, including starts settled from checkpoint. It is not a count of provider calls. |
| `CoreIPC.Event` | Message is a string. Decode JSON only for the matching kind. Revision and test evidence have typed accessors. Activity summaries omit raw content. |
| `CoreIPC.Cursor` | Per-run durable position. Never interpret global cursor gaps as lost presentation events. |

## Job submitted to start

```json
{
  "key": "atlas-demo-1",
  "project": "/Users/example/Atlas",
  "goal": "Review the login flow",
  "rehearsal": true,
  "team": [
    {"name":"Lead","role":"lead","provider":"codex","connection":"cli","permission":"prompt"},
    {"name":"Backend","role":"worker","provider":"claude","connection":"cli","permission":"prompt"},
    {"name":"Frontend","role":"worker","provider":"agy","connection":"cli","permission":"prompt"},
    {"name":"Review","role":"reviewer","provider":"codex","connection":"cli","permission":"prompt"}
  ],
  "allow_paid": false,
  "parent": null,
  "share_handoff": false
}
```

Use an existing canonical absolute directory. The goal is 1–8192 bytes. Use a unique key per intentional submission. Keys and names allow letters, numbers, internal spaces, hyphens and underscores up to 80 bytes. Agent names are unique ignoring case and Core is reserved. Optional agent fields are model, scope and instructions (empty strings) and skills (empty string array). See [role and provider rules](README.md). Reject edits to an active snapshot in the UI.

The final three job fields default to the values shown. Live API use requires fresh consent on every attempt. For a retry, send a new key and parent run ID while preserving project, goal, rehearsal and test. Only failed, interrupted and cancelled parents qualify. Preview the handoff and ask before sharing it with a replacement Lead. Never submit credentials in job fields.

## Rendering progress

- Active statuses are `running`, `paused` and `cancelling`. Pause holds the next event. A current model request can complete.
- Terminal statuses are `failed`, `cancelled`, `interrupted`, `awaiting_human`, `rejected` and `integrated`. Always display rehearsal mode separately. A terminal proposal is ready for inspection. Plan approval and candidate selection never authorize integration or publishing.
- Phases include `think`, `skill`, `plan`, `cook`, optional `build` and `test`, `check`, `fix`, `accept` and `integrate`. Corrections repeat validation. A rehearsal is never test evidence.
- Events carry seq, phase, agent, kind, message and at. Kinds include `started`, `handoff`, `stage_started`, `assignments` (summary), `assignment` (one per worker), `proposal`, `worker_failed`, `needs_fix`, `review_approved`, `review_rejected`, `paused`, `resumed`, `cancelling` and terminal statuses. Render an unfamiliar kind by its name. Omit raw payloads from standard logs and clipboard actions. Treat all provider text as untrusted.
- Show one worker lane per agent name. Replace a proposal only when its corrected version arrives. Retain the previous version in history. Read the final result from `run.output`. A phase change or review event alone cannot authorize a result.

## Development mode

Supply the additional `test` field on start with one project-relative test file path. It is optional for existing clients and required if any worker has `permission: "edit"`. Set rehearsal and allow_paid to false. Every agent must use CLI. Each editor owns 1–12 explicit paths. The optional edit_files and create_files string arrays default to empty. Scope remains the primary existing path, optional for creation-only and list-only workers. The two lists grant additional existing files and new destinations respectively. Paths must be distinct unless both editors opt into a coordinated shared file. Editor proposals are JSON strings containing a files array of path/content objects. The original single path/content object is accepted for one target. Display it as untrusted source.

After workspace_ready, Rust and TypeScript enter the build phase. The build_passed event carries the SHA-256 candidate digest. On build_failed, display the compiler diagnostics and wait for fix or failure. No tests ran for that failed build. Other languages proceed directly to test. New destinations have the literal value "absent" in the base hash map. Render those entries as creations. The `test` phase finishes with `tests_failed` containing diagnostic text or `tests_passed` containing serialized JSON with base file hashes, candidate digest, test path and report. A failed test or a reviewer correction may return to fix twice in total. Each correction invalidates earlier evidence. The final checked replacement remains pending at awaiting_human. The final approval digest also binds the run and review, so it differs from the test candidate digest.

The local CLI exposes changes and integrate. Only the terminal challenge authorizes integration. A successful terminal decision appends an `integrated` event in the `integrate` phase and updates the run status to `integrated`. Refresh the run when the workspace regains focus. A declined prompt keeps the run pending and leaves the project untouched.

## Coordinated development

Set `coordinated` to true in `v1.start` with a test, an edit worker, CLI connections, rehearsal false and allow_paid false. Omission preserves the original scheduling mode. Retries retain the mode. Only coordinated jobs support `shared_files`, an optional list of existing file grants explicitly shared by exactly two editors. Creation grants are exclusive.

Call `v1.graph` with `{"id":3}` to reload the current state from events. See the [recorded response](examples/coordinate/graph.json). Before the plan arrives the tasks list is empty and attempt is zero. Task fields include id, worker, task, depends_on, writes, wave, status, summary and an optional failure reason. Task states are queued, running, completed, failed and blocked. A completed task can still belong to a failed run.

- `task_graph` contains the validated Lead plan. The message is serialized JSON, as are the workspace, task and file events below.
- `workspace_opened` starts a fresh numbered attempt. Reset current task states and resolution indicators. Retain the previous checkpoints for validation. Track each task by run, attempt and task ID. Follow `task_started`, `task_completed`, `task_failed` and `task_blocked`. With worker questions enabled, independent tasks may emit `task_completed` before the wave ends. Keep pending worker questions visible. Shared writes still merge in order at the wave boundary.
- `file_overlap` names the path and two tasks. An optional `conflict_detected` precedes a resolver turn. `file_merged` records method three_way or editor and the file digest. The graph maps each shared path to its last status of overlap, conflict or resolved.
- `workspace_merged` binds the sorted output file map. Build and test evidence additionally bind the base and test path. Each editor's proposal contains its final granted files, so the same merged bytes appear for both owners. Render shared files once. The app can export a reviewed patch. Only the local CLI can integrate it.
- With W7 enabled, `task_completed.message` holds the task metadata and an `artifact` receipt in place of the inline checkpoint. The `proposal` message contains only the receipt. Parse each JSON string as an object with `artifact.sha256` (hex SHA-256) and `artifact.bytes` (UTF-8 length of the private body). The worker sections of the final handoff show receipts. Continue to use the existing task diff, changes and decision methods. An export or diff that exceeds 4 MiB cannot fit a single reply.
- W7 review evidence includes `merged_tree`, anchored changes for each existing file, complete creations and both patches for a shared file. A conflicting pair may require another bounded editor dispatch. Review stops if complete evidence exceeds 192 KiB. Only recovery can skip a missing or corrupt receipt, which invalidates the task and dependent checkpoints.
- Without W7 the reviewer's graph evidence also carries `file_diffs`. Each merged file appears as a unified diff against the editors' starting inputs, read before any model call. A new file diffs against `/dev/null`, and an unchanged file has an empty diff. If diffs would push the evidence over 192 KiB, Core drops `file_diffs` and sets `file_diffs_omitted`. The candidate files are never trimmed, and evidence over the limit without diffs still stops the run. This only changes the review prompt; no method, event or digest changes.

### Recovery events in coordinated jobs

The optional worker array field `fallback_workers` lists unique names of other CLI workers with matching permission. It explicitly authorizes receiving the owner's task inputs. The owner retains the file grants and canonical proposal. Prompt workers without skills can also delegate to other prompt workers. Lead and reviewer roles cannot be fallbacks. All connections must remain CLI.

- For new workspaces, `workspace_opened.base` binds source, test and build inputs. A same-team retry of an incomplete initial workspace may emit `plan_restored` before the Lead plan. The opening event then includes a `restored` map of task IDs to authorized executor and checkpoint digest. Restart alone never dispatches work. After [worker dialogue](LEAD-CONTINUITY.md), an explicit retry always needs fresh planning. A matching plan may have a `restored` map without `plan_restored`. Count actual reuse from `task_reused`.
- The event actor for task execution is the executor. `task_failed.reason` is a short category such as `quota`, `timeout`, `invalid_output`, `auth_required` or `worker_error`. `auth_required` means the executor's CLI rejected its sign-in; Core then stops recovery without a replan and fails the run with `Check CLI sign-in for <providers>, then retry the run`. Core emits `replan_requested` when a decision is possible. The Lead's validated `graph_revised` contains `revision`, `retries_remaining` and `changes`. Each change gives a pending task ID, a worker to execute it and optionally replacement dependencies. Refresh `v1.graph` to obtain updated wave numbers. Revisions start at zero and are capped at two per run.
- After a failed build, failed test or NEEDS_FIX, `correction_plan.redo` lists the root tasks to rerun. Descendants also rerun. The workspace attempt count is separate from the recovery revision.
- `task_completed.checkpoint` contains the original submission and a key derived from its inputs. Treat it as private source. `task_reused` identifies a checkpoint loaded before a fresh merge. Never treat it as test or approval evidence.
- New graph views include `revision`, `retries_remaining`, `exhausted_providers` and per-task `executor`, `task_attempt` and `reused` after workspace opening. For legacy records, use `worker` as executor and false for reuse. Leave missing counters unknown. Task owners and the original assignment messages remain stable across revisions.

## Interactive desktop runs

All methods below use the `v1.` prefix. Set `interactive: true` on start for CLI-only runs. Both `interactive` and `manual_recovery` default to false and absent fields preserve old job keys. The second flag requires interactive coordinate mode. The original terminal start commands retain automatic scheduling. An interactive retry must request interactive mode again.

A waiting run keeps its active project lock and status `running`. Interpret a non-null `snapshot.gate` as a decision request. The UI label AWAITING_PLAN_APPROVAL corresponds to `gate.kind == "plan"`. The service commits the proposal as `awaiting_input` and persists each decision before waking the engine. One command wins. Stale versions, extra fields, paused runs and duplicate decisions fail. Mutations return `{id, accepted:true}`. A lost reply requires refreshing the snapshot. A socket disconnect leaves the gate open. A service restart marks the run interrupted. Use [explicit recovery](#p6-crash-recovery) or a separate retry.

| Method | Required parameters | Effect |
| --- | --- | --- |
| approve_plan | id, version | Release exactly the proposed plan. The gate includes reviewer and tasks with id, worker, task, depends_on, writes. Core emits task_graph and assignments only after approval. |
| request_plan_change | id, version, note | Ask the Lead to revise the previous proposal under unchanged grants. A new version requires fresh approval. Versions run from 1 to 8. |
| send_lead_message | id, text | Queue a question while chat_open is true. Up to 32 messages per run. Delivery happens at a safe boundary or while waiting. |
| pause_task, resume_task | id, task_id, turn_id | Hold or release publication of an active worker result. The running CLI can finish and consume quota. |
| stop_turn, cancel_task | id, task_id, turn_id | Interrupt this worker CLI. Stop offers recovery on a coordinated run when eligible. Cancellation makes the required task unavailable and prevents an incomplete candidate. |
| recovery_options | id, task_id | Read the current recovery gate with version, task_id, reason, executor and options. Options are worker names. |
| retry_task, reassign_task | id, task_id, version, worker | Pick the same or a different eligible executor at a recovery gate. Each required task gets a separate selection. All are validated as a single graph revision. |
| send_correction | id, version, task_id, finding_ids, note | Submit a nonempty unique subset of this task’s finding IDs at a correction gate. The note may be empty. A coordinated correction includes the selected task and invalidates descendants. |
| changes | id | Return id, reviewed digest and a sorted list of files with path and created. Each changed path occurs once. |
| diff | id, digest, path | Return id, digest, path and raw unified diff of one manifest entry. |
| evidence | id, digest | Return id, digest and evidence with base hashes, test, tested digest and report. |
| patch | id, digest | Return id, digest and Git patch text. The app chooses the destination locally. |
| decide_candidate | id, digest, accept | Record a single candidate_accepted or candidate_rejected event for the entire tested set. Acceptance selects export and keeps awaiting_human. Rejection settles as rejected and disables integration. |
| integration_status | id | Return id, status, can_preview and requires_terminal. Only integrated means that Core applied changes. |

Decision notes and legacy inbox messages are bounded to 2048 UTF-8 bytes. See [P7](#p7-ai-lead-conversations) for keyed messages. Messages use `lead_message`, `lead_delivered`, then `lead_answer` or `lead_answer_failed`, correlated by message_id. Delivery records an attempt. Messages are advisory. Plan edits use the dedicated change request. A cancelled or interrupted run can leave queued messages undelivered. Never forward queued messages on restart.

Snapshot turns contain task_id, turn_id, paused and stopping. A worker turn can start or end between events. Refresh turns even when through_seq stays constant. The `turn_finished` event describes provider, configured model, supplied input_files, skills and elapsed_ms including any hold. This is no evidence of model reads or quota remaining.

Automatic recovery remains the default. Forced manual recovery, a stopped worker or an unusable Lead replan can request intervention when choices exist. Record each selection as `recovery_selected`. A Human graph_revised must match those selections and preserve dependencies. Exhausted providers, unauthorized workers and completed tasks remain excluded. With no available route or no budget, settle as failed. Use an explicit parent retry after fixing the preset. No partial draft resumes.

Interactive `structured_review` carries verdict APPROVE, NEEDS_FIX or REJECT, notes and findings. Each finding includes id, task_id, severity (must_fix or suggestion), title, suggestion and nullable path and line. A supplied path must belong to the task. A legacy NEEDS_FIX without findings becomes a general finding on the first task. The correction gate version is the current workspace attempt. A terminal rejection or spent budget cannot be overridden. Always revalidate after corrections.

Preview and decision methods replay the reviewed result and check original contents, absent destinations, immutable tests and build inputs. Discard stale previews on error. A manifest digest binds the run, job, evidence and reviewed output. Only tested development runs have a manifest. Integrated and rejected runs remain in history. There is no RPC for applying, committing, merging or publishing.

## P1 additions for history, topology and recovery

All changes are additive to v1. Check `health.methods` for supported reads. An older Core will reject the new preset field. Treat absent optional response fields as unknown. Project, history and timeline queries take a limit of 1–50 with default 50.

### Project history

- `v1.projects` returns rows with project, last_id, run_count, active_id, status and started. Status and started refer to the latest run. Active ID is nullable. Use the last row's last_id as exclusive before on the next page. Grouping precedes pagination to prevent duplicates from older runs of the same project.
- `v1.history` accepts an exact absolute project path from projects. Omit it for all projects. Pass the last returned id as the exclusive before cursor. Mode is rehearse, live, develop or coordinate. Parent identifies an explicit retry. Finished is nullable. Each row has its own through_seq. Neither listing starts jobs or changes selection.
- `v1.graph` and snapshot.graph now include edges as `[{ "from":"a", "to":"b" }]`, waves as `[{ "wave":1, "tasks":["a","b"] }]` and per-task blocked_by arrays. Edges point from prerequisite to dependent. Waves also account for executor serialization. A task with no unfinished prerequisites may still be queued. The current graph reflects revised dependencies. Before approval use gate.tasks and gate.waves. Historical graphs recorded without a workspace base retain the legacy shape.

### Timeline

Request `v1.timeline` with `{"id":3,"after":0,"limit":20}`. The response includes id, parent, through_seq, next_after, has_more and items. Pin through to the returned through_seq on later pages and use next_after as after. The upper bound cannot exceed this run's latest sequence. At the end, next_after equals through_seq even if the last event was filtered out. The next refresh can omit through. Keep this cursor separate from the complete event stream.

Each item has seq, at, phase, agent, kind, plan_version, attempt, revision and data. Plan version is nullable without a human plan. Attempt counts workspace openings. Revision counts graph replans. Task attempts are scoped to a node and count starts including validated reuse. The service reconstructs preceding assignments before producing a later page.

- `graph_revised.data.changes[]` contains id, from_worker, worker, from_depends_on and depends_on. Actor identifies the Lead or the human decision. The item also includes retries_remaining in data.
- Task events include id, owner, executor and task_attempt, plus wave or reason where applicable. Corrections, reuse, file overlap, merge, validation, approval, cancellation and terminal events are represented by selected fields.
- Role changes and CLI outcomes carry the fields described below. Raw prompts, chat text, proposal bytes, summaries, checkpoints and diagnostics are omitted. Names, relative paths and skill identifiers can still be sensitive. Use bounded `v1.events` when the full local record is necessary.

### Lead and reviewer recovery

Only a CLI-only team may include the optional `fallback_clis` array on the lead or reviewer. Each entry accepts only provider and optional model. Empty model means the selected CLI's default. Example inside one agent object follows.

```json
{
  "name": "Review",
  "role": "reviewer",
  "permission": "prompt",
  "connection": "cli",
  "provider": "codex",
  "fallback_clis": [{"provider":"claude","model":"sonnet"},{"provider":"agy"}]
}
```

Saving this field explicitly authorizes each listed CLI to receive this role's prompt and scoped material, including the tested candidate for a reviewer. Providers must be distinct across the primary and fallback list. The role, agent name, instructions, grants and inputs remain frozen. Keep this field intact when saving teams or submitting and retrying jobs. A client unable to preserve the field should avoid overwriting such presets.

A failed CLI call can advance to the next listed provider for quota, timeout, authentication, missing binary, unavailable model, incomplete transport or provider failure. A successful route stays selected across later turns. The order never wraps. A known exhausted CLI is skipped across roles and workers in this run. Calls already in flight can finish. An explicit new run starts with fresh observations. Policy violations, cancellation, malformed plan/review content and negative review verdicts do not trigger provider selection. Worker delegation still requires the worker recovery policy. Switching a role consumes no graph revision or correction attempt.

- `snapshot.roles.lead` and `snapshot.roles.reviewer` include name, connection, provider, model, switches, remaining and nullable last_outcome. The original submitted team remains available in run.team.
- `cli_observation` carries role, provider, model, index, outcome, skipped and elapsed_ms. Index 0 is the primary. A skipped exhausted route has no provider call. A response records transport success only. Review evidence remains separate.
- A failed CLI call can add `exit` with these redacted fields:
  - `code` and `signal`. The provider owner reports a signal as code 128 plus the signal, as a shell does.
  - `stderr`, one of `empty`, `sign_in`, `quota`, `permission`, `model`, `timeout`, `other` or `unread`.
  - `stderr_bytes` and `stdout_bytes`.
  - `api_status`, a numeric HTTP status that the CLI reported in its own JSON, or null.

  Provider text is never copied. A Claude turn that exits 0 but reports `is_error` has code 0 and `stderr` `unread`.
- `role_switched` records role, from_provider, provider, model, index, reason and remaining. Replay validates the failed attempt, target and order against the stored job. A reviewer with configured fallback routes must have a fresh response for each verdict.
- `v1.providers` maps codex, claude and agy to available, version, observations, last_outcome, last_model, requested_models, auth and quota. Version probes run concurrently outside the database lock. Availability means a current version probe succeeded. All other evidence comes from the optional run ID. Observations exclude skips. Requested models are explicit IDs tried in the run, not a catalog. Empty last_model means CLI default. Null means unobserved. Auth is unknown, sign_in_required or response_observed. Quota is unknown or exhausted for this run. No login check, quota balance or reset time is inferred from a version or a successful response.

### CLI check and model catalog

Both methods run outside the service lock. They start CLIs only through the provider owner and sandbox, with fixed arguments and no caller text. Neither runs a model turn, and neither stores raw CLI output.

- `v1.cli_status {refresh}`:
  - Rows may include `executable` and `editor_issue`. Display the resolved path and editor eligibility separately from sign-in. Cached information cannot authorize a run. Unknown sign-in remains unverified.
  - With `refresh: false` (the default), it returns the last saved check without running anything.
  - With `refresh: true`, it checks codex, claude and agy in parallel. Each check is a 4 s version probe, then a 10 s sign-in command:
    - `codex login status`;
    - `claude auth status`, read from its `loggedIn` field;
    - `agy login --status`, which exits 0 when signed in and 1 when not.

    The result is saved as `cli_status.json` (mode 0600) in the data directory.

  The reply is `{has_checked, checked_at, rows[]}`. `has_checked` is false and `checked_at` null before the first check. Each row has:
  - `provider`;
  - `state`: `not_installed`, `signed_out`, `ready` or `unknown`;
  - `version`;
  - `worker_pin_eligible`;
  - `reason`: empty, or one of `timeout`, `keyring_locked`, `unrecognized_output`, `start_failed` and `interrupted`;
  - `sign_in_command`, the fixed argv the desktop may open in Terminal (`codex login`, `claude auth login` or `agy login`).

  A missing binary is `not_installed` and starts no process. In status mode the owner reports the CLI's exit 1 as 81 and other exits as 82. An owner failure, which exits 1, is therefore never read as signed out.
- `v1.models {provider, refresh}`:
  - **Reply:** `{provider, source, cli_version, scanned_at, models[], error}`.
  - **Sources:**
    - Codex uses a short-lived read-only `codex app-server`: `initialize`, then paged `model/list` with `includeHidden`, up to 20 pages. Hidden rows are dropped. The source is `app-server`.
    - Claude Code receives one `list_models` control request on stream-json stdin and no user message. The source is `list_models`.
    - agy uses `agy models`. The source is `cli`.
  - **Bounds:** each scan stops after 20 s or 1 MiB.
  - **Rows:** each row has `id`, the value passed as `--model`, plus `label`, `is_default`, `resolved_model` (Claude aliases only), `efforts[]` and `default_effort`. Rows are dropped when the id is not a valid model id or anything in them fails credential screening.

    Effort levels:
    - an agy id ending in a level such as `-high` has only that level;
    - an agy `claude-…` id has none;
    - other agy ids offer `low`, `medium`, `high`, `xhigh` and `max` with no default.
  - **Cache:** the catalog is stored as `catalog/<provider>.json` (directory 0700, file 0600). It is rescanned when `refresh` is true, when the probed CLI version differs from `cli_version`, or after 24 h.
  - **Errors:** a failed or empty scan keeps the last good catalog, and `error` is one of `timeout`, `output_limit`, `scan_failed` or `empty_catalog`. A missing CLI returns its cached catalog, if any, with `error` `not_installed`. `source` is `none` when no catalog was ever scanned.

**Choosing from the catalog.** A CLI agent and each of its `fallback_clis` may carry an optional `effort` beside `model`. It is omitted when empty, and empty means the CLI default. Core checks every choice against the cached catalog when it saves a team (`v1.save_team`), loads a preset for team assembly and starts a design plan:

- an empty `model` (the CLI default) must have an empty `effort`;
- a non-empty `model` must be a catalog id, otherwise `Unknown model for <agent>: <provider> <model>`;
- a non-empty `effort` must be one of that model's `efforts`, otherwise `Unsupported effort for <agent>: <model> <effort>` (or `default <effort>` for the CLI default).

`v1.discovery_open` takes an optional `effort` and checks the Lead the same way. `v1.discovery_read` and `v1.discovery_list` return `effort` only when one was chosen. A preset used for team assembly must keep the thread's Lead provider, model and effort, otherwise `Preset must retain the discovery Lead provider, model and effort`.

At invocation the owner passes the effort to the CLI: `-c model_reasoning_effort="<e>"` for Codex and `--effort <e>` for Claude Code and agy, except for an agy id whose suffix already fixes the level. Worker turn events, `roles` and the extension inventory add `effort` only when one was chosen.

## Cross-language verification

From the repository root, run `bash native/test-swift-contract.sh /path/to/apps/macos/OmniKit`. Omit the argument when both source trees share a checkout. The test builds the Rust binary and compiles three CLI doubles under a private temporary HOME. Swift starts a disposable service and exercises the real socket, idempotent submission, quota recovery, graph replay, test evidence, cursor bounds, reconnect and run controls. No subscription prompts or integration commands are sent.

## P2 extensions and Ship

Discover each method independently through `v1.health`. All new fields are additive. No request in this section can integrate, publish, start an extension process or change a running team.

### Project inventory

`v1.extensions` takes a canonical absolute `project` directory and an optional complete `team` array in the same shape as `v1.start`. The CLI resolves a preset name before making this request. Omit team for inventory only. Unknown request fields fail. This read runs outside the database lock.

| Result | Meaning |
| --- | --- |
| project | Canonical project directory |
| sources | skills, mcp and plugins each report ok, absent or blocked. A blocked source may be unreadable, malformed, linked, sensitive or over the limit. |
| skills | Object keyed by directory name. Available entries have status available, bytes and sha256. Other entries have status missing or blocked. Selected names are checked even when enumeration fails. |
| agents | Object keyed by agent name. Each value contains role, provider, model, skills, fallback_workers, fallback_clis, current skill_pins, readable bytes, ready and issues. Empty without a team. |
| policy | max_skills 10, skill_bytes 49152 per agent. Project-supplied mcp and plugin execution is unsupported. P12 uses a separate owner registry. |
| mcp | Server names from the mcpServers object in .mcp.json with access unsupported |
| plugins | Names from enabledPlugins in .claude/settings.json. The project flag is configured. Effective enabled is always false. |

Skill readiness concerns selected skills only. Issues are unavailable, over_budget and pin_mismatch. The report only includes hashes for readable files. Compare them with the submitted pins. Never adopt returned hashes on a mismatch automatically. The inventory visits at most 256 skill entries and accepts up to 256 entries per configuration section in files up to 128 KiB. It excludes skill bodies, configuration values other than plugin flags, commands, arguments, environment and diagnostics. Treat names and hashes as private project metadata.

The optional agent field `skill_pins` maps every selected skill to its lowercase 64-character SHA-256 over the exact UTF-8 file bytes. Omitted or empty means unpinned. Skill names use 1–80 ASCII letters, digits, underscores or hyphens and must be unique ignoring case within each new agent selection. A partial pin map is invalid. The service validates structure on save and submission. It validates actual bytes in the skill phase before contacting any provider. A mismatch fails the run. Replaying the same submission key returns the existing run.

After resolving a nonempty selection, Core emits one `skills_resolved` event. Its JSON message and `v1.snapshot.skill_manifest` map each agent with selected skills to its resolved name-to-hash object. The snapshot field is null without a manifest, including older runs. A manifest records preparation only. It cannot establish that a model used an instruction.

### Candidate handoff

`v1.ship` takes only id and returns id, persisted run status, state and can_export. It checks current project inputs against the recorded evidence. No patch or raw diagnostics are included.

| state | Meaning |
| --- | --- |
| unavailable | No tested candidate is awaiting a decision. Includes active, text-only and rehearsal runs. |
| pending_decision | Review evidence is valid. No export decision has been recorded. |
| ready | The current digest matches the recorded selection. Only this state has can_export true. |
| stale | Original files, evidence or the recorded selection could not be revalidated. Disable export. |
| rejected | The whole candidate was rejected. |
| integrated | Core has already recorded terminal integration. |

Only pending_decision and ready include test, file_count, tested_digest and digest. The tested digest identifies the workspace evidence. The reviewed candidate digest binds the run, job, evidence and output. Use the latter for `v1.decide_candidate` and `v1.export_patch`. Re-read Ship after any uncertain decision response. Selection keeps the run at awaiting_human.

`v1.export_patch` takes only id and digest. It revalidates the selected candidate and returns id, digest, patch and patch_sha256. Hash the returned patch as UTF-8 without normalization. No destination path crosses IPC. The older `v1.patch` remains available for reviewed previews before selection. Access to preview bytes does not establish a selection or prove an export. No method records a file save or Git operation.

## P3 local Git and draft handoff

Negotiate `v1.git_status` and `v1.ship_draft` independently. Both are read-only. Negotiate `v1.git_delivery` separately. The socket cannot supply consent, integrate a checkout, open a PR or publish a release. [P3 terminal instructions](P3.md) describe the separate local operation.

### Git readiness

`v1.git_delivery` accepts exactly `id`, `project`, `head`, `branch`, `digest` and `tested_digest` from the displayed ready status. Core checks all six before and after its macOS dialog. Only one dialog may be pending. Cancellation or timeout returns the run ID and `created: false`. Success returns the ID, `created: true`, branch and commit. Refresh status after any outcome including a lost response. Never replay automatically.

Call `v1.git_status` with only `{"id":3}`. Core loads candidate evidence and any Git receipt in one SQLite snapshot, then releases the service lock before invoking local Git. The result is a point-in-time observation. Refresh on demand, after returning from the terminal and after reconnecting. A ref can move without producing a Core event.

The result includes id, persisted run status, state and can_commit. Only ready sets can_commit true. This enables terminal delivery. Native delivery also requires the optional canonical `project` path, omitted for unsafe dialog text or paths over 512 bytes. It grants no permission to perform the operation. Use v1.ship separately for export. Optional fields include digest, tested_digest, test, file_count, head, branch, base_head, commit and recovered. The current head and the recorded parent base_head can differ.

| state | Interpretation |
| --- | --- |
| unavailable, pending_decision, stale, rejected, integrated | The candidate is in the corresponding Ship state. |
| project_active | Another run is active on the project. |
| not_repository | The selected directory has no Git worktree marker. |
| git_unavailable | The worktree or its HEAD could not be inspected. |
| identity_required | Git could not resolve a configured author or committer. |
| signing_required | Commit signing is enabled. Use the normal signed workflow. |
| base_mismatch | Core could not verify the tested files and expected absences against HEAD. |
| branch_exists | The proposed branch name is occupied. |
| ready | A person may review the CLI command for the displayed digest. |
| committed | The local branch points at the recorded commit. Recovered is true when this was established from the prepared object and matching ref after a missing receipt. |
| branch_changed | A recorded branch has moved or disappeared. Inspect it manually. |

Git receipt states describe the branch independently of the persisted run status. The timeline projects git_prepared and git_committed with head, branch, commit and digest. The first identifies an intended ref update. The second records successful creation. Use Git status for current branch evidence. A commit does not mark the checkout integrated.

### Draft text

Call `v1.ship_draft` with only id and the full reviewed candidate digest. As with v1.export_patch, the candidate must be selected, tested, reviewed and current. Git availability is optional. The response contains id, digest, tested_digest, suggested_branch, pull_request with title, body and draft true, release_notes and published false. The suggested branch is a name proposal. The published flag describes this local operation only. No remote state is queried. The copy excludes goal text, absolute project paths, source contents, model responses, credentials and raw diagnostics. Relative paths and hashes can still be sensitive.

## P4 GitHub draft receipts

Negotiate `v1.github_status` through health. Its only parameter is the integer run id. Unknown IDs and extra parameters fail. The method reads local SQLite history only. There is no network check, push, draft submission, confirmation or publication RPC.

A new run with no attempts has this result.

```json
{"id":3,"pr":null,"release":null}
```

Each non-null slot contains id, kind (pr or release), digest, repo, repo_id, visibility, reference, branch, base_head, commit, title_sha256, body_sha256, state, url and at. Reference is a PR base branch or release tag. Digest identifies the reviewed candidate. Commit and base_head identify the P3 commit and parent. The title hash covers the exact UTF-8 title. The body hash normalizes CRLF to LF and removes trailing LF characters. Times are local Unix seconds.

| State | Meaning |
| --- | --- |
| null slot | No local attempt recorded for this kind |
| pending | A human authorized a send. Its remote outcome is uncertain. The URL is null. |
| verified | A matching remote draft was observed at the recorded time. The URL identifies the draft on github.com. |

The two slots are independent. A verified receipt is historical evidence. It gives no current merge or publication status. Reconnect and re-read the selected run after github_pending or github_verified events. Their timeline data contains kind, repo, reference, commit, state and url. The outer event kind identifies the transition. The inner kind distinguishes pr from release. No draft text, CLI diagnostics, tokens or account login are stored in these receipts. Repository names and hashes may be sensitive.

[Terminal commands and recovery](P4.md) describe the separate GitHub workflow. The local v1.ship_draft response retains its original semantics, including published false. Use v1.ship and v1.git_status independently for patch selection and local Git evidence.

## P5 GitHub tracking

Discover `v1.github_tracking` in health. Send only the numeric run id, for example `{"id":3}`. Unknown runs and extra parameters are rejected. This is a local read. There is no refresh RPC. A person can run [the CLI refresh command](P5.md#cli-workflow) for one verified receipt at a time.

The result contains id and two independent nullable slots, pr and release. A null slot means no recorded attempt. Example after losing connectivity follows. The older observation is retained.

```json
{
  "id": 3,
  "pr": null,
  "release": {
    "seq": 89, "at": 1797200000, "outcome": "failed", "reason": "repository_unavailable",
    "last_success": {
      "seq": 83, "at": 1797199000, "kind": "release", "state": "draft",
      "commit": "2222222222222222222222222222222222222222",
      "release_id": 133, "prerelease": false,
      "url": "https://github.com/org/demo/releases/tag/v1.0"
    }
  }
}
```

Each slot has seq and at for its most recent recorded attempt, outcome (ok or failed), nullable reason and nullable last_success. Times are Unix seconds. Sequence numbers refer to the event journal. Compare them within the same run and target. A concurrent refresh whose snapshot was superseded cannot replace newer data. A failed first attempt leaves last_success null. An old success is historical when outcome is failed.

The last_success object always includes seq, at, kind, state, commit and url. Commit is the original reviewed commit. The additional fields depend on kind.

| Kind | State | Other fields |
| --- | --- | --- |
| pr | draft, open, closed, merged | number, review, merge_state, base_head, base_changed, nullable merge_commit and ci |
| release | draft, published | release_id and prerelease |

Review is approved, changes_requested, review_required or unknown. Merge state is behind, blocked, clean, dirty, draft, has_hooks, unstable or unknown. The PR base_head is the observed target tip. Compare it to the original receipt's base_head using base_changed. A different target branch is a refresh failure. The merge_commit is populated only for a verified merged PR.

The ci object contains state and integer counts for total, passed, failed, pending, skipped and unknown. The summary covers returned checks only. State precedence is failed, pending, unknown, none (empty list), skipped (only skipped or neutral), partial (skips and passes) and passed (all returned checks succeeded). Missing check data is unknown. Names, links and logs from checks are omitted.

Failures carry a bounded reason. The possible codes are repository_unavailable, repository_changed, pr_unverified, head_changed, base_retargeted, release_unverified, tag_changed and release_replaced. A failed read provides no evidence of deletion or publication. New verified P4 release receipts may include release_id. Existing receipt data remains unchanged.

Timeline entries github_observed and github_refresh_failed project kind plus applicable state, review, ci, base_changed, prerelease or reason. Re-read the cached slots on these events. No raw diagnostics or draft text enter the tracking events. Observations leave v1.github_status, v1.ship, local approval and integration decisions unchanged.

## P6 crash recovery

Discover both wire names through `v1.health.methods`. Both calls reject unknown parameters. These operations are separate from worker recovery inside a run and from `v1.resume` on a paused run.

`v1.recovery_status` accepts only `{"id":17}`. It reads local state and verifies scoped inputs without invoking providers. An example response follows.

```json
{
  "id": 17, "status": "interrupted", "phase": "cook",
  "state": "available", "recovered_id": null,
  "pending_gate": "recovery", "checkpoint_tasks": ["a"],
  "interactive": true, "manual_recovery": true
}
```

| State | Client behavior |
| --- | --- |
| available | Offer explicit recovery. A later submission can still fail if inputs, capacity or project availability change. |
| recovered | Open recovered_id. The child can itself be interrupted. |
| not_interrupted | Inspect the current snapshot. Active runs survive a client disconnect. |
| cancellation_requested | Core recorded cancellation before the daemon stopped. Do not resume. |
| no_checkpoint | No saved plan is usable, including an outstanding change request without a replacement plan. |
| inputs_changed | Scoped data changed or cannot be read or validated. Inspect inputs before trying again. |
| retry_required | Shared handoff, paid permission, non-CLI team or recorded reviewer rejection. Use a separately authorized new attempt if appropriate. |

A parent's event cursor covers its own journal. Creating a child can change `v1.recovery_status` without advancing the parent's `through_seq`. While displaying an interrupted run, recheck recovery status independently on refresh, including when the snapshot is unchanged. Update the available action when a child appears and keep the current selection until the user opens the child.

The nullable pending_gate names the last unanswered gate when available. It grants no action. The sorted checkpoint_tasks array contains candidate task IDs or independent worker names. The child reports actual reuse through task_reused or proposal_reused. Display unknown states as unavailable.

For an eligible interrupted isolated run, optional `waves` in recovery status lists verified points with `attempt`, `wave` and `digest`. Pass one complete point as optional `wave` in the recovery request. Core rechecks the private ref, plan, inputs and dependency-closed task outputs. A stale or inconsistent selection fails. Recovery reuses only the selected prefix in a child. No project ref or checkout is reset.

Without a wave selection, `v1.recover` accepts `{"id":17,"key":"recover-17-once"}`. It creates one child using the frozen job, records the parent and recovery reference atomically and returns `{"id":18,"replayed":false}`. A repeat with the same parent and key returns that child with replayed true even after restart. Another recovery key for that parent fails. Keys cannot alias ordinary start requests. Capacity and the single active run per project still apply.

Start the child cursor from its own snapshot. Interactive children require fresh plan approval beginning at version 1. Do not replay parent messages, turn IDs, gate versions or approval actions. Provider observations, tests, reviewer verdicts and human decisions are per run. The filtered timeline exposes session_recovered with parent and source IDs and proposal_reused with the agent name. The internal session_plan event contains task text and a fingerprint. Keep it out of ordinary logs. See [P6](P6.md) for the terminal flow and SwiftUI prompt.

## P7 AI Lead conversations

Negotiate `v1.chat` and `v1.conversation` through health. Both require an interactive run and reject unknown parameters. Each run has one thread. The goal is its opening request. P7 reuses the SQLite event journal, including older interactive inbox messages.

### Sending

```json
{"jsonrpc":"2.0","id":51,"method":"v1.chat","params":{"id":17,"key":"question-1","text":"Which worker covers validation?"}}
```

```json
{"jsonrpc":"2.0","id":51,"result":{"id":17,"accepted":true,"message_id":1,"replayed":false}}
```

The key is scoped to the run. Use 1–80 UTF-8 bytes of letters, numbers, internal spaces, underscores or hyphens. Use a new key for a new message. Repeating the exact key and text returns the same message_id with replayed true, including after settlement or restart. Changed text under that key fails. Only a digest of the key is journaled.

Text must be nonblank, contain no NUL, pass the credential filter and fit 8192 UTF-8 bytes. Up to 256 messages can be accepted per run across both methods, with up to 32 in the pending queue. New submissions require an active, unpaused, non-cancelling run with an open inbox. The original send_lead_message method still requires fewer than 32 messages accepted so far, has a 2048-byte limit and returns the original acknowledgment. The snapshot's chat_open field applies to that legacy method.

### History

`v1.conversation` takes `id` and optional `before` (exclusive positive message ID), `through` (inclusive event sequence) and `limit` (1–32, default 16). The first page contains the newest exchanges in chronological order. For older pages send next_before as before and pass the same through_seq as through. An example result follows.

```json
{
  "id":17,"parent":null,"goal":"Build a checkout form","lead":"Lead",
  "status":"running","can_send":true,"max_messages":256,"max_text_bytes":8192,
  "through_seq":23,"has_more":false,"next_before":null,
  "items":[
    {"message_id":1,"question":"Which worker covers validation?",
     "answer":"The plan assigns validation to Frontend.","state":"answered",
     "phase":"plan","sent_at":1797178700,"sent_seq":20,"delivered_at":1797178701,
     "answered_at":1797178703,"updated_seq":23,"context_message_ids":[]}
  ]
}
```

The cursor freezes message state only. The run status and can_send reflect the current service. Refresh without through for new activity. Use the pair of run ID and message ID for identity. Each item's phase is the submission phase. Event sequences are integers and timestamps are Unix seconds. The answer and delivery or answer timestamps remain null until recorded.

| State | Meaning |
| --- | --- |
| queued | Human message persisted, waiting for a safe boundary |
| delivered | Lead handling started, reply pending |
| answered | Reply saved |
| failed | Safe error text saved, excluded from later context |
| undelivered | Run ended or was interrupted without a reply. A non-null delivered_at records an earlier delivery attempt. |

The lead_delivered event includes context_message_ids for the first attempt. Use the conversation projection for the last [P14 budget](#latest-lead-budget) after provider fallback. Legacy or pending rows can have null. Rehearsal uses no model and reports an empty list. The Lead receives up to 12 recent successful exchanges within 32 KiB of encoded history, the goal, stage, latest proposed plan and current question. Only advisory Lead calls use this context. A new run starts empty. See the [P7 guide and SwiftUI prompt](P7.md).

## P8 interactive questions

Discover v1.questions and v1.answer_questions before submitting a Job with interactive_questions true. The new flag defaults to false and is omitted at its default. It requires interactive CLI mode. Existing clients keep their original behavior.

The Lead can return a strict object containing only questions during independent or coordinated planning. Rust validates it and publishes question_opened before opening snapshot.gate. Normal plan approval continues to use awaiting_input. A question never approves a plan.

Example snapshot.gate

```json
{"kind":"clarification","question_id":"q1","version":1,"questions":[{"id":"methods","type":"multiple","label":"Sign-in methods?","required":true,"choices":[{"id":"email","label":"Email","recommended":false},{"id":"apple","label":"Apple","recommended":false}],"allow_other":false},{"id":"deadline","type":"text","label":"Deadline?","required":false}]}
```

A group contains 1–6 questions and at most 16 KiB of encoded data. Each question needs a unique id, label, type and required flag. Labels and answer text are nonblank, at most 2048 UTF-8 bytes, contain no NUL and pass the credential filter. IDs use the existing label syntax. Types are text, single and multiple. Choice questions require 2–8 unique options, each with id and label, optional recommended false by default. At most one option may be recommended. Recommendations never submit automatically. allow_other defaults to false.

v1.answer_questions accepts exactly the five fields below.

```json
{"id":17,"question_id":"q1","version":1,"key":"answer-1","answers":[{"id":"methods","selected":["apple","email"]},{"id":"deadline","text":"Friday"}]}
```

Text answers contain only id and text. Choice answers contain id and selected, with optional other when allow_other is true. Count a nonempty other value as one selection. Single choice requires exactly one selection. A submitted multiple-choice answer needs at least one selection. Skip optional questions by omitting their answers. Unknown IDs, duplicate answers or choices, extra fields and mixed shapes fail. Selections are normalized into declared option order. Encoded answers are bounded to 16 KiB.

Return id, question_id, version, accepted true and replayed. A key uses the existing 1–80 byte label syntax and is stored as a digest. Identical normalized input under that key returns replayed true after advancement or restart. Conflicting input fails. The current active unpaused gate must match for a new answer. Persist question_answered before waking the planner. A lost acknowledgment must be retried with the same key and answer.

v1.questions accepts only id and optional through, an inclusive event sequence. It returns id, through_seq and groups ordered by opening event. Each group retains its clarification fields and adds opened_seq, answered_seq, answers and state. Answer fields are null until saved. States are open, answered and interrupted. through freezes the historical data and must be between zero and the current upper cursor. Only a matching live snapshot can enable submission.

At most three groups may open per planning cycle. Requesting a plan change begins another cycle while group IDs and question versions continue increasing. A fourth group fails before workers start. While waiting, the run keeps its active project lock and normal chat can still be answered. Restart marks unanswered groups interrupted. Recovery cannot use an older plan while a replacement is awaiting clarification.

Question bodies and answers remain private local history. Filtered timeline exposes only question_id and version. Handoff excludes both question events. See [P8](P8.md) for the terminal example and SwiftUI brief.

## P9 subagent cards

Discover v1.agents in health. This is a read-only projection for both independent and coordinated runs. It makes no provider calls. Parameters are id and optional through, after and limit. Reject unknown fields. through is an inclusive event sequence defaulting to the run's latest event. after is an exclusive card first_seq, default zero. Require zero <= after <= through <= latest and limit 1–16, default 16.

The response contains id, through_seq, lead, cards, has_more and nullable next_after. Sort cards by first_seq. For the next page send next_after as after with the same through_seq. Refresh without through to see new state. Pinned responses remain stable after restart, including their historical lifecycle state.

Example card from the cards array

```json
{
  "card_id":"worker:b","role":"worker","task_id":"b","owner":"Frontend",
  "executor":"Backend","status":"completed","wave":2,"depends_on":["a"],
  "reused":false,"first_seq":50,
  "attempts":[
    {"workspace_attempt":1,"task_attempt":1,"executor":"Frontend",
     "state":"failed","reason":"quota","turn_id":2,"provider":"agy","model":"",
     "configured_provider":"agy","configured_model":"",
     "elapsed_ms":80,"reused":false,"started_seq":60,"finished_seq":66,
     "observations":[{"seq":64,"provider":"agy","model":"","outcome":"quota","skipped":false,"elapsed_ms":75}]},
    {"workspace_attempt":1,"task_attempt":2,"executor":"Backend",
     "state":"completed","reason":null,"turn_id":3,"provider":"claude","model":"",
     "configured_provider":"claude","configured_model":"",
     "elapsed_ms":180,"reused":false,"started_seq":70,"finished_seq":76,
     "observations":[{"seq":74,"provider":"claude","model":"","outcome":"response","skipped":false,"elapsed_ms":175}]}
  ]
}
```

Logical identity is run ID plus card_id. Coordinated worker IDs use the DAG task ID. Independent assignments use the worker name. Reviewer card_id is reviewer:review and task_id is null. The lead field names the frozen Lead. A card represents delegated work, so no card is emitted before approval has created an assignment or task declaration.

New coordinated runs emit task_declared with an id, one Core event per approved task. Legacy coordinated cards begin at first task_started. Independent cards begin at assignment. Every card uses a distinct first_seq. Old queued tasks with no start or declaration are available in graph and do not get invented card cursors.

attempts contains each workspace execution of that task. task_attempt increases across workspace rounds. workspace_attempt identifies the development round. An independent reviewer uses its review round. Legacy or pre-workspace recordings can carry workspace_attempt zero. Statuses include queued, running, completed, failed, blocked, cancelled and interrupted. Reviewer verdict states are approved, rejected and needs_fix. Preserve unfamiliar values.

turn_started includes id (the task ID), turn_id, provider and model. It is committed after reserving the active interactive worker ID and before invoking the CLI. turn_finished carries the same turn_id plus the existing metadata and elapsed_ms. Its duration includes any pause before publication. Reviewer cards do not expose worker controls. A reviewer provider switch appends observations inside its current attempt. It does not create a second verdict.

Null turn ID or timing means unavailable. An empty model string means no explicit model was configured. Configured fields describe the frozen executor, while provider/model and observations describe attributed execution. Ambiguous legacy parallel observations are omitted. A skipped route reports no new process. Reused checkpoint attempts have reused true and null observed provider, model, turn ID and duration. They can finish without any CLI observation.

Reasons and observation outcomes use safe classifications. No card includes code, checkpoint payloads, instructions, summaries, raw errors, chat or review text. Both graph transitions and role-route observations are verified during replay. Unknown historical timing is never synthesized. For controls fetch the live snapshot and match the selected run, task, turn or gate. A card, pinned page or elapsed duration cannot authorize an action. See [P9](P9.md) for the SwiftUI prompt.

## P10 live replies and steering

Discover v1.reply_preview, v1.steer and v1.decide_steering. These methods were introduced on schema v2. No new Job flag is required. Requesting steering explicitly opts into that decision gate.

### Reply preview

v1.reply_preview accepts only id and positive message_id for an existing chat message. Return id, message_id, generation, revision, state and text. States are waiting, live, final, unavailable and discarded. A live preview is bounded to 16 KiB. Waiting and unavailable are normal when no supported text frame has arrived or the provider is final-only.

Generation changes on actual provider attempts. Revision increases on preview state changes. Replace prior text rather than appending blindly. A saved final P7 answer always wins. The transient values are lost on restart, so a persisted answer can return generation and revision zero. Never merge a preview into history or another run. A terminal or cancelling run with no saved answer returns discarded and empty text.

Only Claude stream_event/content_block_delta/text_delta envelopes currently drive previews. The final result is parsed and validated independently. Codex and AGY use final-only output. Rehearsal produces a fixed final answer with no provider calls. See P10.md for filtering, fallback and verification limits.

### Request and decision

v1.steer accepts exactly the following fields for an active, unpaused, interactive coordinated job.

```json
{"id":17,"key":"change-1","task_id":"b","text":"Include keyboard navigation checks"}
```

Text must be nonblank, at most 2048 UTF-8 bytes, contain no NUL and pass the credential policy. The key uses the existing label format. Return id, request_id, accepted true and replayed. The same key and exact task/text returns its original receipt even after closure. Conflicting input under that key fails. Ordinary chat cannot submit a steering change.

The snapshot's steering_tasks array lists eligible unstarted IDs and steering_busy indicates a pending request. Both are live advisory fields. Commands still recheck eligibility. Refuse an active or completed target, another pending request or an open gate. Finish the current wave, prioritize required worker recovery and recheck the target and graph digest. An expired or invalid proposal records steer_expired with stale_target or proposal_failed.

Example snapshot.gate after the Lead proposes a change

```json
{"kind":"steering","request_id":"s1","version":1,"base_revision":0,"base_digest":"opaque-current-graph-digest","task_id":"b","before":"Test checkout","after":"Test checkout and keyboard navigation","proposal_digest":"opaque-proposal-digest"}
```

v1.decide_steering accepts exactly id, key, request_id, version and decision. Decision is accept or reject.

```json
{"id":17,"key":"decision-1","request_id":"s1","version":1,"decision":"accept"}
```

Return id, request_id, accepted true and replayed. Keys are scoped by run and operation. Repeating identical input retrieves the original receipt. Another key cannot decide a closed gate. Pause and cancellation refuse a new decision. The proposal version is distinct from the plan version, graph recovery revision and workspace attempt.

Core journals steer_requested, steer_proposed, steer_decided, steer_applied and steer_expired. Only a matching human acceptance permits apply. A replacement changes only one task instruction, bound to the exact graph and proposal digests. Existing grants, executors, dependencies and completed work remain enforced. Checkpoints for the affected task and descendants are invalidated before fresh validation. The graph query reports the effective instruction. P13 owns structural edits.

Routine timeline and handoff omit request text and proposed instructions. A run with any recorded steering request returns retry_required for P6 recovery after interruption. Ordinary explicit retry replans with no inherited checkpoint reuse. See [P10](P10.md) for the terminal flow, verification and SwiftUI prompt.

## P11 quota policy and automatic retry

Discover v1.quota and v1.set_quota_policy. Both reject unknown parameters. There is no database migration. Policies and waits are per run. Every new run, including a retry or recovered child, starts with waiting disabled.

v1.set_quota_policy accepts exactly id, key and max_wait_seconds. The key uses the existing label syntax. max_wait_seconds is an integer from zero to 86,400. Zero disables waiting. A positive value permits a bounded delay against a separately verified reset. It does not invent a reset.

```json
{"id":17,"key":"wait-1","max_wait_seconds":18000}
```

Return id, accepted true, replayed and max_wait_seconds. Identical key and value returns its original receipt after changes, settlement or restart. Another value under the same key fails. A replay does not reapply policy. A new mutation requires a running or paused CLI-only run with allow_paid false. Paused runs can disable or change policy.

v1.quota accepts only id. It returns the persisted current policy, current run status, active flag, latest observations by provider and all waits. Example response

```json
{
  "id":17,"status":"running","max_wait_seconds":18000,"active":true,
  "observations":[
    {"provider":"agy","role":"worker","task_id":null,"observed_at":1797178700,"reset_at":1797180500}
  ],
  "waits":[
    {"wait_id":"w1","task_id":"b","role":"worker","provider":"agy",
     "state":"waiting","observed_at":1797178700,"reset_at":1797180500,"remaining_retries":1}
  ]
}
```

active means the run has a positive policy and is running or paused. It does not authorize a dispatch while paused. A closed parent may retain a positive historical max_wait_seconds while active is false. Waits can be waiting, claimed, resumed, failed, aborted or interrupted. A claim consumes the one retry and reports remaining_retries zero. A closed unsuccessful wait also reports zero. A role wait has task_id null. A worker observation may initially have task_id null until a specific failed task is selected for its wait.

Core accepts future resets_at Unix seconds or retry_after_seconds only from the allowlisted structured quota error envelopes documented in [P11](P11.md). Unknown or malformed deadlines remain null. Text-only quota detection suppresses exhausted routes without creating a timer. A quoted model response, authentication error or version probe cannot authorize waiting.

A rejected CLI sign-in takes precedence over quota wording in a Claude error result. A worker probe that encounters a sign-in rejection fails the wait and reports `auth_required` on the run. Route replay requires the persisted quota claim to match its original wait payload. A new wait ID cannot grant a second retry for the same provider in the run.

Journal events are quota_policy_changed, quota_observed, quota_wait_started, quota_retry_claimed and quota_wait_ended. Persist a claim before clearing the applicable exhaustion marker or dispatching. Route and graph replay consume that claim. Complete siblings are retained. Only one pending required turn probes a provider. A failed probe restores exhaustion. Existing worker revision and correction budgets remain unchanged.

Authorized alternatives take priority. Forced manual worker recovery stays manual. Worker waiting is supported in coordinated graphs. Required Lead and reviewer turns may wait on their final permitted route in either execution mode. Chat, tools, publishing and paid API calls are excluded. A second quota result returns to normal recovery. No earlier route is revisited automatically.

Waits retain the project lock and active capacity. Check reset wall time and monotonic maximum duration on each wake. Pause holds dispatch, disable exits waiting, and cancel prevents a new call. Restart marks old waits interrupted and starts no provider or timer. Recover explicitly through P6 when eligible. Filtered timeline includes normalized identifiers and timestamps, while handoff omits raw quota event payloads. See [P11](P11.md) for CLI examples and the SwiftUI prompt.

## P12 local tool grants

Negotiate `v1.tools`, `v1.tool_request` and `v1.decide_tool` before including `local_tools: true` in a Job. This optional boolean defaults to false and is omitted when false. It requires interactive true, rehearsal false, allow_paid false and CLI connections only. Only the Lead can request a lookup during planning. Both independent and coordinated plans support the gate. P12 was introduced on schema v2.

### Discover and inspect

`v1.tools` accepts exactly `{"id":17}`. Its result contains id, status, enabled, registry, discovered, adapters and requests. Enabled records the submitted flag. Registry is absent, blocked or ok. Discovered carries the passive P2 mcp, plugins and sources fields. It never supplies an executable. Adapters are verified independently against the current owner registry. A blocked record contains adapter, operation, state and eligible. Trusted and unavailable records also include transport, access, sha256, adapter_digest and the required argument names. Unavailable indicates missing platform isolation. Eligible is true only for an exact current match in the active Lead's frozen catalog. A matching gate and human decision are still required.

The Lead's strict alternative to a plan or clarification is a single object of this form.

```json
{"tool_request":{"adapter":"docs-local","operation":"search","arguments":{"query":"checkout"}}}
```

The registry supplies all other fields. IPC, planner and adapter messages reject duplicate keys. One pending gate is shared with questions, plan approval and the other interactive decisions. A maximum of three requests per run includes denials and revisions. Chat cannot issue or approve requests.

An example of `snapshot.gate` follows.

```json
{"kind":"tool","request_id":"t1","version":1,"adapter":"docs-local","operation":"search","transport":"mcp_stdio"}
```

`v1.tool_request` accepts only id and request_id. Its private result includes the gate fields plus id, state, role (lead), arguments, inputs (project-relative path array), access (read_only), timeout_ms (10000), sha256 (executable), project_digest, adapter_digest, argument_digest, input_digest and request_digest. All digests are lowercase SHA-256 hex. The immutable request binds the canonical project, run, role, version, operation, executable pin, registry entry, argument object and scoped file contents. The response never includes file contents or an executable path. Historical requests are read-only.

### Decide and reconnect

```json
{"id":17,"request_id":"t1","version":1,"key":"choice-1","decision":"allow_once"}
```

`v1.decide_tool` accepts only these five parameters. Decision is allow_once or deny. The key follows the existing label rules. The receipt confirms the recorded decision. Read the requests array for execution status.

```json
{"id":17,"request_id":"t1","version":1,"decision":"allow_once","accepted":true,"replayed":false}
```

An identical retry on the same run returns replayed true, including after settlement or restart. Conflicting key reuse, a different pending gate, a stale version and new decisions during pause or cancellation fail. Changes to a pin, registry entry or selected input invalidate the preview. A stale approval can return an error and expire the gate. Refresh the snapshot. Never submit a replacement automatically.

| Request state | Interpretation |
| --- | --- |
| pending | Review the matching live gate before enabling either decision. |
| denied, expired | No usable permission remains. Planning can continue without the lookup. |
| allowed | One decision committed. A process has yet to be claimed. |
| running | A durable claim precedes final verification and dispatch. |
| succeeded | One validated result. The receipt contains result_digest. |
| failed, cancelled | No usable result. Protocol, screening and timeout failures stay generic. |
| unknown | A claim has no finish on a closed run. Never replay it as a new invocation. |

Core journals tool_requested, tool_decided, tool_started and tool_finished. A stale preview uses a Core expiry decision. A normal cancellation settles an outstanding claim as cancelled. A crash leaves an unfinished claim unknown. The tools request summaries, snapshot gate and tool event projections in events and timeline exclude argument values, input paths, stderr and raw output. The private SQLite journal contains the original request. Handoff excludes tool events.

Only validated, bounded untrusted excerpts enter the next Lead planning turns. When results exist, the plan gate and session_plan include `tool_results`, an ordered array with request_id, adapter, request_digest and result_digest. Session and graph input digests bind these references. Approval and review remain separate. Interrupted runs with tool requests return retry_required unless cancellation already took precedence. An ordinary retry replans from scratch with no inherited checkpoint or grant. Quota waiting never repeats a tool. See [P12](P12.md) for registry, limits, protocol and desktop handoff.

## P13 structural replans

Negotiate all three methods before sending `structural_replans: true` on `v1.start`. This optional Job boolean defaults to false and is omitted when false. It requires a live interactive, coordinated, CLI-only development job with a test. P13 was introduced on schema v2. A regular retry must opt in again.

On an opted-in run, `graph.graph_version` starts at 1 once the graph exists. Up to two accepted structural changes advance it to 2 and 3. Keep this separate from plan version, provider recovery revision, task attempt, workspace attempt and correction budget. The version in a structural gate equals the base graph version. Multiple requests can share a version after rejection. Match run ID, request ID and version together.

| Method | Contract |
| --- | --- |
| `v1.propose_replan` | Send `id,key,text` while `snapshot.can_propose_replan` is true. Text must be nonblank and at most 2048 UTF-8 bytes. Core reserves the next wave boundary and returns `id,accepted,request_id,replayed`. The Lead can also suggest a change after successful provider recovery. |
| `v1.replan` | Send `id,request_id`. Returns `id,request_id,version,state` plus preview fields when available. States are `queued`, `pending`, `applied`, `rejected` and `expired`. An unknown request fails. |
| `v1.decide_replan` | Send `id,request_id,version,decision,key` for the exact pending gate. Decisions are `accept` and `reject`. The receipt adds the effective `graph_version` to the request receipt shape. `accepted:true` acknowledges either command. |

Use distinct label keys for the request and decision. Retry the exact payload after a lost reply. An identical committed command returns `replayed:true` even after restart. Conflicting reuse, extra fields, stale decisions, paused or closing runs and competing changes fail. A queued request can wait for running workers, quota recovery and reassignment. One pending change is shared with P10 steering. Advisory chat can queue during structural review. Its delivery waits until the gate closes.

A snapshot announces the gate with a compact reference.

```json
{"kind":"replan","request_id":"r1","version":1}
```

Read the complete preview through `v1.replan`. The immutable proposal includes `kind`, `reason`, `base_graph_version`, `proposed_graph_version`, `base_digest`, `request_digest`, `proposal_digest`, `before`, `before_edges`, `before_executor_overrides`, `retained` and `requires_new_run`. The digests are opaque. If a proposal needs new grants, roles, tools or a different test, only rejection is permitted. A new job requires a separate human action.

An applicable preview also includes the complete proposed `tasks`, `after_edges`, `executor_overrides`, `remaining_waves`, `added`, `changed`, `invalidated` and `replaced`. Tasks use the plan gate shape. Edges contain `from` prerequisite and `to` dependent. Executor maps default to the task owner. Waves are ordered arrays of pending task IDs. The replacement map links removed IDs to arrays of fresh IDs. Retained IDs are completed checkpoints. Changed IDs survive with revised instructions or dependencies. Invalidated IDs cover old tasks affected by either graph's downstream dependencies.

```json
{"jsonrpc":"2.0","id":47,"method":"v1.decide_replan","params":{"id":17,"request_id":"r1","version":1,"decision":"accept","key":"decision-17-1"}}
```

```json
{"jsonrpc":"2.0","id":47,"result":{"id":17,"accepted":true,"request_id":"r1","graph_version":2,"replayed":false}}
```

Core journals `replan_requested`, `replan_proposed`, `replan_applied`, `replan_rejected` and `replan_expired`. A provider-recovery `replan_requested` lacks a request ID and opens no structural gate. Structural events in `v1.events` expose IDs and versions. Timeline adds filtered change IDs and counts. The private journal stores the original instruction and proposal. Invalid or unavailable proposals expire. Unresolved requests on a closed run read as expired. A proposal cannot survive a daemon restart as an actionable gate.

On approval, Core atomically writes the human decision, proposal and base digests, lineage, new version and new task declarations before dispatch. P9 keeps the original card IDs and records each worker card's first `graph_version`. A replaced card has `status:"replaced"` and `replaced_by`. Successor cards use IDs like `worker:b1:v2` with `replaces`. Refresh graph, snapshot and agents together. Start a new pinned page sequence to see the new version.

P6 recovery rebuilds the effective graph, rechecks inputs and requires new plan approval in the child. An ordinary retry after an applied replan starts fresh. See [P13](P13.md) for the CLI flow, recovery constraints and SwiftUI prompt.

## P14 project memory and context budgets

Negotiate `v1.memory`, `v1.save_note`, `v1.forget_note` and `v1.context_budget` through health. Protocol v1 continues. The daemon upgrades SQLite to schema v3 in one transaction. See the [upgrade and recovery guide](P14.md#upgrade-and-restore). Use a canonical absolute project directory. Core binds the path to its filesystem device and inode on the first successful save. A missing, moved or replaced directory requires attention before accessing its old notes.

### Reviewed notes

| Method | Required fields | Optional fields | Result |
| --- | --- | --- | --- |
| `v1.memory` | project | before, limit | project, items, has_more, next_before |
| `v1.save_note` | project, key, body | origin_run, id, version | id, version, digest, operation, replayed |
| `v1.forget_note` | project, id, version, key | | Same receipt with operation forget and null digest |
| `v1.context_budget` | id | | Latest Lead attempt metadata for this run |

List items include `id,version,body,digest,origin_run,updated_at`. Origin is nullable. Timestamps are UTC Unix seconds. Sort by descending creation ID. Limit defaults to 16 and accepts 1–32. Pass `next_before` as an exclusive positive ID when `has_more` is true. Updates keep the original ID. Refresh after a mutation.

Send a nonblank, credential-screened body of at most 2048 UTF-8 bytes without NUL. Create by omitting both ID and version. Update by including both and supplying the full reviewed body. Supply the same-project origin run to retain a link on update. Omission clears the link. Versions begin at 1 and increment on every successful update. The digest is lowercase SHA-256 of the exact UTF-8 body. Delete requires the current version and returns the removed version. IDs are never recycled.

```json
{"jsonrpc":"2.0","id":80,"method":"v1.save_note","params":{"project":"/private/tmp/demo","key":"save-17","body":"Use cart for a checkout in progress.","origin_run":17}}
```

Each project has one mutation key namespace. Persist the original request and a fresh label key before sending. An exact typed replay returns the original receipt with `replayed:true` even after deletion. It never reapplies the edit. Reusing a key for another command, a stale version, an invalid origin or an unknown note fails. Refresh before resolving conflicts.

### Explicit selection and retention

On `v1.start` pass optional `lead_notes` in priority order. The array contains up to eight distinct references with exactly `id,version,digest`. Omit the field when empty. Existing job serialization is unchanged. Only live CLI-only jobs may select notes. Interactive mode is required for chat. Selection does not grant tools, file access or extra worker roles.

```json
{"lead_notes":[{"id":12,"version":2,"digest":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}]}
```

Copy the precise values from the reviewed list. Core validates the project, stored text hash and version at submission and before each Lead attempt, including fallback and quota retry. A stale selection blocks the dependent call. P6 reports `inputs_changed` if the selection no longer matches. A new job must explicitly choose notes again. P6 recovery retains the original selection when valid. Both session and graph fingerprints include the ordered references.

The frozen Job and `lead_notes_selected` journal entry carry references. Only the private list returns curated text. Mutation receipts store digests and outcomes. Deletion removes the curated copy. Earlier provider transmissions, existing exchanges, backups and independent copies are outside that operation. Use a normal keyed P7 chat request for an explicit summary draft. Only a separate human-reviewed save writes a note.

### Latest Lead budget

`v1.context_budget` returns `id,lead_notes,status`. Status `unavailable` means no budget has been recorded. Other states include `seq,phase,message_id`, included IDs and omissions. The message ID is null outside chat. The latest `context_budget` event describes an attempted prompt. Delivery, provider success and settlement are recorded separately. The response never contains the prompt.

- `ready` reports the selected provider, limit, prompt and serialized byte counts, a section breakdown and a labeled token estimate. An AGY turn includes its JSON envelope and trailing newline in transport bytes. A fallback recomputes the budget for its actual encoding.
- `mandatory_overflow` reports the oversized mandatory input. No CLI is invoked for that attempt. The policy, scoped inputs and current task including the goal cannot be truncated.
- `selection_changed` blocks dispatch when exact references cannot be resolved. Budget size fields may be absent. Refresh the notes and start a new job with a reviewed selection.

An example response for a CLI with plain text input follows.

```json
{"id":17,"seq":42,"phase":"plan","message_id":4,"status":"ready","provider":"codex","lead_notes":[],"limit_bytes":262144,"prompt_bytes":3200,"serialized_bytes":3200,"sections":{"policy":400,"scoped_inputs":1000,"task_and_goal":1200,"notes":0,"history":600,"transport":0},"included_note_ids":[],"included_message_ids":[2,3],"omitted":[{"message_id":1,"reason":"history_bytes"}],"estimated_tokens":800,"estimator":"utf8_bytes_div_4_ceiling"}
```

Section counts are UTF-8 bytes. The first five sum to prompt_bytes. Adding transport gives serialized_bytes. The estimate rounds prompt bytes divided by four up to an integer. It is approximate and carries no provider billing or remaining quota guarantee. After mandatory input, Core tries complete notes in selection order, then the newest contiguous suffix of up to 12 completed advisory exchanges within 32 KiB of encoded P7 history. Omissions carry a note_id or message_id with reason `byte_limit`, `history_bytes`, `pair_limit` or `selection_unavailable`. The first chat attempt supplies `lead_delivered.context_message_ids`. The conversation projection updates it to reflect any later fallback attempt.

## Phase C project MCP gateway

Negotiate both `v1.mcp_inventory` and `v1.mcp_configure` before showing MCP settings. Behaviour and acceptance are in [PHASE-C.md](PHASE-C.md).

`v1.mcp_inventory` takes a canonical absolute project path. It returns `servers` (the project registry), `found` (passive declarations not yet imported) and `limit` (1 to 3, default 3). A server has id, name, origin, command, args, url, env and headers (names only), pin (the current revision), enabled, tools, roles, grants and `standing_eligible`. A tool has name, description, input_schema and read_only. A grant has role and operation.

`v1.mcp_configure` rejects unknown fields and never echoes a decoding error. Actions are:

| Action | Needs | Effect |
| --- | --- | --- |
| import | id, pin of a found entry | Copies the reviewed definition, disabled |
| add | value: one `mcpServers` JSON entry | Same as import for a manual definition |
| refresh | id, pin | Lists tools again. Changed tools clear all grants |
| enable | id, pin, enabled | Turning off also clears grants |
| role | id, pin, role, enabled | Turning off also clears that role's grants |
| grant | id, pin, role, operation, enabled | Standing grant for one server-reported read-only tool on an eligible server |
| secret | id, pin, key, value | Stores a declared header or variable in the Keychain |
| authorize | id, pin | OAuth for a remote server |
| limit | limit | Calls per run, 1 to 3 |
| remove | id, pin | Removes the server and its Keychain items |

Enabling anything, refresh, secret, authorize and limit require the Core-owned macOS confirmation. Secret, authorize and remove first disable the server and clear its grants. Every change rotates the pin, so a request with an old id or pin fails with "MCP configuration changed. Refresh Tools".

During a run, a model asks for a call by returning only `{"mcp_request":{"server":"id","operation":"name","arguments":{}}}`. Core answers in the next prompt with `{"state":"ok","untrusted":"...","truncated":false}`, `{"state":"declined"}` or `{"state":"failed"}`. Requests over the limit, for another role or for an unknown tool end the turn with an error. Arguments over 500 characters or a call review exceeding 24 wrapped display lines are declined before any dialog, with the slot spent and no reason exposed to the model. Settings confirmations use the same display limit; oversized settings fail with the existing display-limit error. Live authority and run status are rechecked after tools/list, immediately before emission. See PHASE-C for the remaining revocation window and local descendant cleanup guarantees.

## Autonomy profiles (B1a)

Negotiate `v1.health.autonomy_capabilities` before sending a profile:

```json
{"version":1,"profiles":["strict","balanced","trusted_local"],"auto_correction_rounds":2,"assign_findings":true}
```

`execution_policy.autonomy` optionally names one of these three strings. Explicit
null, unknown names and other JSON types are rejected. Omission retains existing
behavior and serialization. The frozen value is included in the reviewed team
assembly and digest, plan gate, stored Job and `v1.execution_report.execution_policy`.
Chat, project files, worker output, steering and replan cannot change it.

- `strict` raises `manual_recovery` and `interactive_questions` to true, including
  explicit false values. Expansion follows the original request digest, preserving
  request-key replay. Explicit true flags remain true with every profile.
- `balanced` and `trusted_local` may correct all routable `must_fix` findings from
  a NEEDS_FIX review without a human correction command.
- `trusted_local` additionally permits an in-scope structural replan. Its resulting
  policy must use isolated workspaces. New editing requests are checked after
  `Policy::fresh` expands them; a request need not name isolation itself. Paths
  that preserve the policy must already satisfy isolation. Profiles require live
  interactive coordination after expansion; incompatible jobs are refused.

Automatic review corrections and failed-test retries share two rounds. Suggestions
alone, an unroutable mandatory finding, an exhausted retry allowance, or the next
NEEDS_FIX after those rounds opens the human correction gate. One human correction
is then allowed; a further failed test or NEEDS_FIX terminates the run. Strict and
unprofiled jobs retain their existing limits. Profiles add no default run budget
or quota wait limit. Each automatic review correction debits one `max_auto_retries`
when a run budget is present; a human correction does not.

At a human correction gate in a profiled run, the person may assign a finding
whose `task_id` names no task in the current graph to any one existing task via
`v1.send_correction`. Findings naming an existing task must still target that task.
Core never chooses a target for an unassigned finding. The chosen task retains its
frozen worker, files and grants; correction limits, budget and downstream
invalidation are unchanged. `correction_requested.task_id` is the person's choice,
and the existing human payload shape is preserved on replay. Runs without a
profile retain their behavior and stored bytes.

An automatic correction persists `correction_requested` with journal author `Core`
and JSON fields `decided_by:"profile"`, `profile`, `round`, `version`, `task_ids` and
`finding_ids` before dispatch. It creates no human correction gate. Profiled runs
may record an internal `correction_proposed` event before arbitration; declined
automation records the existing `awaiting_input` gate. Human correction payloads
and unprofiled events retain their existing shape.

An automatic `replan_applied` is authored by `Core`, carries `decided_by` and
`profile`, and has no human `key_digest`. Workers, reviewer, frozen grants and
per-path ownership stay unchanged; the graph write union can only shrink. A
proposal requiring a new run or wider rights asks the person. Decision and new
task declarations commit together. Core and human arbitration share service and
Interaction locks; only one decision consumes a proposal. A human key never
replays a Core decision. Paused/cancelling runs and earlier undelivered human
commands block automation.

Restart does not resume provider work automatically or repeat a saved decision.
`v1.recover` creates a child without autonomy while retaining all other policy
fields and explicit flags, including the flags raised by strict. A `v1.start`
retry uses only the profile explicitly named in that new request.

Every profile retains human design/team and plan approval, final candidate
acceptance, each tool invocation, delivery/Git actions, paid API consent and
credential/sign-in decisions. B1a provides no standing tool grants.

## K1 · Project reads in discovery

`health.project_read_capabilities` is `{"version":1,"rounds":3,"bytes":49152}`.
`v1.project_read` is an ordinary-lane local setting method. It performs no Git,
provider, dialog or network work. It has no CLI command or new CLI argument.

- `{"project":"canonical absolute directory"}` returns `{"allowed":false,"revision":0}` initially.
- Add all three of `allow` (boolean), `revision` (current integer), and `key`
  (stable mutation label) to change it. The receipt adds `replayed:false` and
  the new revision. Identical replay returns the old receipt with `replayed:true`,
  even after a later revocation; it never reapplies the old mutation. Changed
  input under the same key and stale revisions are refused. Unknown fields fail.
- The setting and receipts bind both the canonical path and filesystem device
  and inode. A replacement folder cannot inherit consent. Chat, files and model
  replies cannot mutate this setting. Default is off, across all project threads.

Only consent-enabled chat and design turns accept a sole `read` JSON envelope:
`{"read":[{"list":"src"},{"search":"checkout"},{"file":"src/cart.ts","from":1,"lines":200}]}`.
Fields are strict, duplicate keys and mixed read/reply envelopes fail. Ranges
start at 1, default to 400 lines, and cannot exceed 400. Search terms must be
nonempty, at most 256 UTF-8 bytes, single-line and pass credential screening.
Up to six requests are answered in order per round, with up to three read rounds
and four CLI calls per message. The 180-second CLI timeout stays **per call**;
a message can therefore spend up to 720 seconds in provider calls, plus bounded
Core read work. The fourth call must answer; another read fails as
`invalid_proposal`. Team recommendations never gain project reading.

Successful operations and short refusal reasons are JSON-encoded untrusted data.
The sum of serialized outcome bytes, including names, search excerpts and JSON
encoding, is capped at 49,152 per turn. Core reserves bounded space for refusal
reasons; a file outcome that does not fit is refused with the remaining budget.
A file is never silently cut to fit. A whole file over 1 MiB is refused. Smaller
files are entirely decoded and credential-screened before selecting a range.

List returns at most 200 names at one level. Search returns at most 40 matching
lines, at most 200 Unicode characters each. Each scan visits at most 4,096
entries and screens at most 256 files / 4 MiB. Its traversal has a two-second
cooperative deadline; Git inventory has two existing five-second subprocess
limits before traversal. Thus external Git plus traversal has a 12-second
budget per operation, excluding operating-system filesystem stalls. Cancellation
is checked while scanning. Partial list/search results carry `truncated:true`.
No output contains ineligible, ignored or link names; a credential-bearing file
contributes no search lines. Non-Git traversal skips `node_modules`, `target`,
`build`, `dist` and `vendor`.

Git detection includes `.git` files in linked worktrees and ancestor repositories
when the project is a subfolder. Inventory uses the existing hardened Git helper.
Failure or timeout refuses the operation; there is no plain-walk fallback. Project
`.gitignore` and repository exclude rules apply. Global ignore files are not read
(`core.excludesFile=/dev/null`), so global-only exclusions do not hide a file.
The existing context rules apply at every path component. Exact additional
manifest basenames are `package.json`, `tsconfig.json`, `Cargo.toml`,
`pyproject.toml` and `go.mod`.

`discovery_read.entries[].reads` is optional and absent if no operation was
recorded. Metadata is committed in `discovery_reads` **before** any subsequent
CLI call can carry the outcomes. It is visible on pending, cancelled, failed and
interrupted steps. Audit failure prevents sending the text. Step `output` retains
its existing meaning, including null output on cancellation/interruption.
File metadata has `path,from,lines,bytes,digest,outcome_bytes`. List metadata has
`path` (the requested folder), `operation:"list"`, `bytes:0` and `outcome_bytes`
(the serialized outcome byte count); it stores neither entry counts nor returned
names. Search records the screened term and per-file path/range/byte/digest
metadata, never matched lines or source text.

Consent and root identity are rechecked immediately before each read, and consent
is checked again before the next CLI dispatch. Revocation or identity change
removes all retained read outcomes from later prompts, including earlier rounds.
The turn stays revoked even if another action enables reading again. Requests
receive a short disabled reason and the Lead can answer without the text. Cancel
uses the same flag across all calls; restart interrupts a pending turn without
resuming it. Stop continues to refuse an active discovery turn. There are no new
discovery usage or cost records.

The setting, receipt and audit tables are additive; `user_version` remains 3.
No pre-K1 table, column, index or trigger is changed. Foreign keys point only
from the new audit table to existing steps, never the reverse. An older v3 Core
ignores these tables, executes the same bootstrap/migrations and pending-step
interruption, and can continue its existing reads/writes. It neither interprets
nor applies saved consent. Existing unsupported versions still fail the same
version check. A legacy binary rollback drill has not been run for this package.
With consent off, discovery prompts, digests, stored steps and responses retain
the prior bytes, apart from the intentionally added health capability/method.

## K3a discovery previews

Negotiate `v1.discovery_preview` and health's additive
`discovery_preview_capabilities`:

```json
{"version":1,"text":["claude","agy"],"thinking":["claude","codex"]}
```

`v1.discovery_preview` accepts `{"thread":1,"version":3}` (integer
fields), with optional `from`, `generation` and `epoch` as described below. It uses the ordinary lane and reads memory without the state/SQLite
lock. Poll pending conversations at 100 ms intervals. A response is:

```json
{"thread":1,"version":3,"generation":1,"revision":7,"state":"answering","text":"Xin chào","thinking":"A short summary"}
```

| State | Meaning |
| --- | --- |
| `none` | No active entry for this exact thread/version; read `discovery_read`. Also used for unknown threads, cancellation and restart. |
| `waiting` | A CLI call started, with no preview content yet. |
| `thinking` | Reasoning summary arrived, without reply text. |
| `answering` | Reply text arrived. |
| `reading` | A top-level project-read request arrived; no reply text is published. |
| `complete` | Final result arrived; Core still waits for CLI exit and durable settlement. |
| `unavailable` | Preview was disabled for this call; the turn continues. |

Generation increments for every CLI call, including K1's bounded read rounds.
Starting a generation clears both fields; revision never decreases within a turn.
Counters in a `none` response are not recovery cursors. Each field is capped at
16 KiB on UTF-8 boundaries. Only the top-level chat `reply` is shown; questions,
nested reply keys and design/team JSON are not early reply text. Codex reasoning
paragraphs use a blank line separator. Thinking summaries are optional provider
output, not a full reasoning transcript.

Preview values are transient and cannot authorize any action. They are absent
from SQLite, logs, diagnostics, prompts and evidence. Decoded reply text and thinking are
screened, with a 64-character suffix plus open credential candidates. Raw envelopes
stay bounded in memory; the masking rule under [Conversation options](#conversation-options) applies to decoded replies. Candidates
release as soon as syntax rules the credential form out, or a completed value
passes screening. Prose keywords and plain colons never permanently pin text.
Final screening releases the suffix. A thinking credential
hides thinking for that call; a reply credential disables the entire preview.
Malformed preview lines disable the preview without deciding the turn's outcome.

Discovery failures retain `{"reason":R}` and can add `exit`, with the existing
`code`, `signal`, `stderr`, `stderr_bytes`, `stdout_bytes`, `api_status` evidence
fields. No provider payload is copied. Discovery-only API status mapping:

| API status | Reason |
| --- | --- |
| 401 | `auth_required` |
| 403 | `access_denied` |
| 404 | `model_unavailable` |
| 400, 413, 422 | `request_rejected` |
| 429 | `quota` |
| 500, 502, 503, 504, 529 | `overloaded` |
| Other/absent | Existing failure classification |

`routes::failure`, run evidence format and retry policy are unchanged. Claude
stream error classification now uses only the last `type: result` record,
including run chat; words in streamed conversation text cannot establish quota.

## Conversation options

K3b. Negotiate `health.conversation_capabilities`. Every field below is optional, and a request without it behaves as before. The exception is the context of a chat or drafting turn, which follows the note rules for everyone.

```json
{"version":1,"direct":true,"change_lead":true,"note":true,"team_lead":["conversation","preset"],"read_scopes":["project","all"],"reply_bytes":131072,"preview_from":true}
```

### Direct chat and change of CLI

- `v1.discovery_send` accepts `"mode":"direct"`: a plain answer, with no steering towards a design. An unused draft survives, and its approval and team preview are cleared. A draft linked to a run is cleared.
- `v1.discovery_send` and `v1.design_propose` accept `"lead":{"provider":"codex","model":"","effort":""}`, validated like `discovery_open` before anything is reserved. The turn runs on it. The thread adopts it only when the turn succeeds, in the same transaction. A failed, cancelled or interrupted turn keeps the old CLI.
- Each entry of `v1.discovery_read` has `lead`, the CLI that wrote it. The thread's `provider`, `model` and `effort` are its current CLI. The key of `discovery_open` replays after a change.
- Every option belongs to the request that a key replays.

### Replies

- A chat reply is kept up to 131072 UTF-8 bytes. `cut:true` marks a longer one, cut at a character. `partial:true` marks a reply recovered from a broken JSON envelope. `masked` counts hidden blocks. Each is absent otherwise.
- In direct mode, text that is not JSON is the whole reply. One fenced JSON object is read as that object. Read requests, designs and team choices stay strict.
- A line whose refusal comes only from an assignment such as `password=…` hides its whole block (a code fence or blank-separated lines, kept together across open brackets). Each hidden block becomes `[Omni: block hidden, possible credential]`. Other blocks containing an exact collected value of at least six characters are hidden too. Outside fences, hiding also propagates after blank lines through blocks whose first line is indented; fences neither start nor continue this chain. More than 64 distinct values refuses the reply. All lines and the final result are screened; other credentials fail the turn with `credential_refused`. Live preview stops at the first refused line and is settled by the final frame. See [SECURITY-PRIVACY.md](SECURITY-PRIVACY.md#k3b-replies-notes-and-reading-consent).
- `v1.discovery_read` stops a page at 2 MiB of encoded entries, with at least one entry, and sets `next_before`.
- `v1.discovery_preview` accepts `from`, `generation` and `epoch`. The reply adds `from`, `total` and `epoch`, with at most 16 KiB of `text` from that byte. Text only grows within an epoch. Another generation or epoch, or an offset inside a character or past the end, is answered from 0. Without `from` the reply is as in K3a.

### Hand-over

- `v1.design_propose` accepts `text`, a message from the person with the limits of `discovery_send`. It needs no earlier chat, and neither do the later steps. It is saved in `input.text` and counts as part of the conversation.
- `v1.team_propose` and `v1.team_route` accept `lead`: `"conversation"` gives the preset's Lead the thread's provider, model and effort and drops a fallback to that provider; `"preset"` keeps the preset's own Lead. Without it, both must match, as before.
- The saved preset does not change. `preset_digest` covers the saved preset, and the assembly digest covers the team that will run. The choice is stored with the assembly and checked again by `design_start_plan`.
- `runs` and the Lead's `recent_runs` add `files` (at most 20 paths), `files_total` and `accepted`, each null without a record.

### Context and note

- A chat or drafting turn sends the note and then the latest exchanges, 32 KiB of encoded JSON in all, with no count limit. The latest reply is sent up to 16 KiB and an older one up to 4 KiB. A shortened reply is `{"start","end","omitted_bytes","version"}`. The oldest exchanges are dropped first, whole.
- Core asks the CLI for a `note` beside its reply when something the note does not cover is shortened or dropped, or passes 8 KiB. Only a complete strict envelope from a turn that requested a note can update it. An unasked note is ignored, including when a person has edited the saved note. A missing, oversized or refused note never fails the turn.
- `v1.discovery_read` adds what the next message would send. `through` is the last version the note covers, `from` the oldest exchange sent, and `dropped` is true when an exchange is neither sent nor covered:

```json
{"context":{"note":{"text":"…","through":14,"edited":false},"from":9,"dropped":false}}
```

- `v1.thread_note {"thread","version","key","text"}` saves the person's note, at most 4096 bytes. Empty text removes it. It returns a normal receipt, is recorded with `op` `thread_note`, and leaves a draft and its approval alone. It is refused while a turn is pending or the thread is archived.
- When a reply was shortened or dropped, the CLI may ask for `{"reply":12,"from":0,"bytes":8192}` in a K1 `read` list. It returns saved text of the same thread. In a fork, copied exchanges have negative versions. It shares K1's rounds, requests and bytes, is recorded as `{"kind":"reply",…}`, and needs no reading consent. With project reading off, only this kind is accepted.

### Reading consent

`v1.project_read` replies add `covers`, `scope` and `all`. A change accepts `"scope":"project"` (default) or `"all"`.

```json
{"allowed":true,"revision":2,"covers":"any","scope":"project","all":{"allowed":false,"revision":0}}
```

- `covers` is `"any"`, or the providers covered by an answer from before K3b: those that had completed a chat or drafting turn in that project. The upgrade computes it once.
- `allowed` is the answer that applies. `scope` says whose it is: `all` only when a "yes" for all applies because the project has none. `revision` is the project's own, 0 without one.
- A change with `scope:"all"` is checked against `all.revision` and touches no project's answer.
- A project's "no" wins over `all`, also after its folder was replaced.
- Core checks the provider of the turn at its start and before each read.

SQLite `user_version` is unchanged and every migration is additive.
