# Omni Core local protocol v1

Use `omni_native::client::home()` and `client::request(&home, "health", json!({}))` from a background thread. The Rust client supplies the version prefix. Keep blocking I/O off the GPUI render thread. The desktop can run `omni-core up` once on demand. Verify `protocol == 1` before use. The service handles all IPC mutations. Only the local human decision CLI also opens SQLite. Closing a window discards its subscriptions without stopping Core.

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
| health | {} | protocol, version, pid, running count |
| probe | {} | Array of provider, version, available and detail. Availability means the CLI printed a version |
| teams | {} | Up to 500 preset names sorted by name |
| team | name | Agent array |
| save_team | name, team | saved preset name in `saved` |
| start | Job fields below | id and replayed flag |
| history | before? | Up to 50 rows in descending ID order, exclusive cursor. Each has id, project, status, phase, started, rehearsal and a goal excerpt |
| run | id | All job fields plus id, status, phase, started, finished, output and error. The last three may be null |
| graph | id | Coordinated run status, current attempt, tasks, shared_files and workspace_digest |
| events | id, after? | Up to eight events with seq greater than after, ascending. Default cursor 0 |
| pause, resume, cancel | id | id and current requested status. Cancellation is asynchronous |
| handoff | id | Text excerpt from the last 12 events, up to 380 characters per message, bounded to 8 KiB |
| stop | {} | stopping flag. Refused during active work |

Timestamps are Unix seconds. Use sequence numbers for ordering. They are global, so gaps within a run are normal. Poll the run snapshot first, then drain events in pages using the last displayed seq. Repeat while active, typically every 250 ms. Drain the final page after observing a terminal snapshot. Deduplicate on reconnect and preserve scroll position.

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
- Terminal statuses are `failed`, `cancelled`, `interrupted`, `awaiting_human` and `integrated`. Always display rehearsal mode separately. A terminal proposal is ready for inspection. No approval, application or publishing endpoint exists.
- Phases are `think`, `skill`, `plan`, `cook`, `check`, optional `fix` followed by another `check`, and `accept`.
- Events carry seq, phase, agent, kind, message and at. Kinds include `started`, `handoff`, `stage_started`, `assignments` (summary), `assignment` (one per worker), `proposal`, `worker_failed`, `needs_fix`, `review_approved`, `review_rejected`, `paused`, `resumed`, `cancelling` and terminal statuses. Render unknown kinds as text. Treat all provider text as untrusted.
- Show one worker lane per agent name. Replace a proposal only when its corrected version arrives. Retain the previous version in history. Read the final result from `run.output`. A phase change or review event alone cannot authorize a result.

## Development mode

Supply the additional `test` field on start with one project-relative test file path. It is optional for existing clients and required if any worker has `permission: "edit"`. Set rehearsal and allow_paid to false. Every agent must use CLI. Each editor owns 1–12 explicit paths. The optional edit_files and create_files string arrays default to empty. Scope remains the primary existing path, optional for creation-only and list-only workers. The two lists grant additional existing files and new destinations respectively. Paths must be distinct unless both editors opt into a coordinated shared file. Editor proposals are JSON strings containing a files array of path/content objects. The original single path/content object is accepted for one target. Display it as untrusted source.

After workspace_ready, Rust and TypeScript enter the build phase. The build_passed event carries the SHA-256 candidate digest. On build_failed, display the compiler diagnostics and wait for fix or failure. No tests ran for that failed build. Other languages proceed directly to test. New destinations have the literal value "absent" in the base hash map. Render those entries as creations. The `test` phase finishes with `tests_failed` containing diagnostic text or `tests_passed` containing serialized JSON with base file hashes, candidate digest, test path and report. A failed test or a reviewer correction may return to fix twice in total. Each correction invalidates earlier evidence. The final checked replacement remains pending at awaiting_human. The final approval digest also binds the run and review, so it differs from the test candidate digest.

The local CLI exposes changes and integrate. There is no RPC approval or apply method. A successful terminal decision appends an `integrated` event in the `integrate` phase and updates the run status to `integrated`. Refresh the run when the workspace regains focus. A declined prompt keeps the run pending and leaves the project untouched.

## Coordinated development

Set `coordinated` to true in `v1.start` with a test, an edit worker, CLI connections, rehearsal false and allow_paid false. Omission preserves the original scheduling mode. Retries retain the mode. Only coordinated jobs support `shared_files`, an optional list of existing file grants explicitly shared by exactly two editors. Creation grants are exclusive.

Call `v1.graph` with `{"id":3}` to reload the current state from events. See the [recorded response](examples/coordinate/graph.json). Before the plan arrives the tasks list is empty and attempt is zero. Task fields include id, worker, task, depends_on, writes, wave, status, summary and an optional failure reason. Task states are queued, running, completed, failed and blocked. A completed task can still belong to a failed run.

- `task_graph` contains the validated Lead plan. The message is serialized JSON, as are the workspace, task and file events below.
- `workspace_opened` starts a fresh numbered attempt. Reset current task states and resolution indicators. Retain the previous checkpoints for validation. Track each task by run, attempt and task ID. Follow `task_started`, `task_completed`, `task_failed` and `task_blocked`. Completions are recorded in merge order at the wave boundary.
- `file_overlap` names the path and two tasks. An optional `conflict_detected` precedes a resolver turn. `file_merged` records method three_way or editor and the file digest. The graph maps each shared path to its last status of overlap, conflict or resolved.
- `workspace_merged` binds the sorted output file map. Build and test evidence additionally bind the base and test path. Each editor's proposal contains its final granted files, so the same merged bytes appear for both owners. Render shared files once. The final diff and approval still belong to the local CLI.

### Recovery events in coordinated jobs

The optional worker array field `fallback_workers` lists unique names of other CLI workers with matching permission. It explicitly authorizes receiving the owner's task inputs. The owner retains the file grants and canonical proposal. Prompt workers without skills can also delegate to other prompt workers. Lead and reviewer roles cannot be fallbacks. All connections must remain CLI.

- For new workspaces, `workspace_opened.base` binds source, test and build inputs. A same-team retry of an incomplete initial workspace may emit `plan_restored` before the Lead plan. The opening event then includes a `restored` map of task IDs to authorized executor and checkpoint digest. Restart alone never dispatches work.
- The event actor for task execution is the executor. `task_failed.reason` is a short category such as `quota`, `timeout`, `invalid_output` or `worker_error`. Core emits `replan_requested` when a decision is possible. The Lead's validated `graph_revised` contains `revision`, `retries_remaining` and `changes`. Each change gives a pending task ID, a worker to execute it and optionally replacement dependencies. Refresh `v1.graph` to obtain updated wave numbers. Revisions start at zero and are capped at two per run.
- After a failed build, failed test or NEEDS_FIX, `correction_plan.redo` lists the root tasks to rerun. Descendants also rerun. The workspace attempt count is separate from the recovery revision.
- `task_completed.checkpoint` contains the original submission and a key derived from its inputs. Treat it as private source. `task_reused` identifies a checkpoint loaded before a fresh merge. Never treat it as test or approval evidence.
- New graph views include `revision`, `retries_remaining`, `exhausted_providers` and per-task `executor` and `reused`. For legacy records, use `worker` as executor. Task owners and the original assignment messages remain stable across revisions.
