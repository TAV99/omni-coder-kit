# Omni Native architecture

[Roadmap](ROADMAP.md) · [Working handoff](HANDOFF.md) · [Current wire contract](IPC.md) · [Desktop runbook](DESKTOP.md)

**Scope · 2026-12-14.** This describes the macOS Rust service through P14. The Node CLI and Squad daemon have their own state and roadmap. The last sections record the delivered P8–P14 design, P15A and P15B verification and plans through P16. Only [IPC.md](IPC.md) and the running service's `v1.health.methods` describe callable methods.

## Follow a request through the system

```text
Terminal user ── omni-core ───────────────────────────────┐
SwiftUI ── RustWindow / AppModel / RustSession / client ──┤
                                                         ▼
                                         private Unix socket, JSON-RPC v1
                                                         │
                                              service::dispatch
                                             /                 \
                               Store + SQLite journal       live Control
                                    ▲                        Interaction
                                    │                             │
                           persist before publish ◀── execute ── engine
                                                                  │
                          Lead plan → worker waves → validation → review
                              ▲          │                        │
                              └──────────┴──── correction ────────┘
```

1. [The terminal](src/bin/core.rs) and the Swift adapter use [the client protocol](src/client.rs). Negotiate capabilities for every connection lifecycle. One newline-terminated request and response per connection, capped at 256 KiB and 4 MiB respectively. A transport request ID only correlates a response.
2. [Service](src/service.rs) serializes state changes. [Store](src/store.rs) validates a frozen Job, deduplicates its submission key and acquires the active project slot. The default ceiling is four active runs per service and one per canonical project. A paused or cancelling run retains its slot.
3. [Engine](src/engine.rs) prepares the team, scoped inputs, verified skills and optional test workspace. An interactive run publishes its plan gate before workers start. [Interaction](src/interaction.rs) tracks one decision gate, a Lead queue and active worker turns in memory. Persist an accepted decision before waking its waiter.
4. [Graph](src/graph.rs) validates the DAG, dispatches waves and records owner and executor separately. A successful coordinated round merges submissions in [WorkspaceManager](src/graph/manager.rs). [Workspace](src/workspace.rs) and [build](src/build.rs) validate the candidate in isolation before independent review. Rehearsal produces simulated text and no test evidence.
5. Settlement replays assignments, proposals, approval and review via `reviewed_output` and [graph replay](src/graph/replay.rs). A successful run reaches `awaiting_human`. Candidate selection, export, local integration, a Git branch commit and remote draft creation remain separate actions. The [integration code](src/integration.rs) rechecks the relevant evidence and current files.

### CLI ownership and settlement

For each provider CLI turn or version probe, Core re-enters its own executable as a [private owner](src/provider/guard.rs). Only Core holds the write end of a control pipe. The owner creates the disposable directory and starts the sandboxed CLI in a new process group. It retains the direct child until cleanup so the group ID cannot be recycled. Pipe closure on cancellation or daemon loss stops the group. The owner also cleans descendants when the direct child exits. Prompts travel on stdin. The API, build and tool runners have separate lifecycles.

After execution, the service closes user controls and keeps the capacity slot through the terminal transaction. It retries five times with 25, 50, 100, 200 and 400 ms delays outside the mutex. Each attempt checks durable status before writing. If settlement fails, a separate transaction interrupts only a still-active row. A failure of both paths sets the [restart flag](IPC.md#service-health-and-final-writes). Read-only health and the socket accept loop use atomics. Requests use separate bounded control, ordinary and slow lanes; SQLite state remains serialized. The steady-state busy timeout is 500 ms per SQLite lock wait.

### D2 request intake and control lanes

One nonblocking `poll` reactor owns client sockets. Incomplete frames have one
four-second deadline from acceptance, with the existing 256 KiB limit including
LF. At most 64 incomplete frames and 128 client descriptors are retained.
Admission evicts only the oldest incomplete frame. Pending/executing requests
and completed replies cannot be evicted; acceptance waits if all descriptors
belong to complete requests. The reactor sleeps on socket readiness, the nearest
I/O deadline and a worker-completion wake socket. Pending requests do not poll
disconnected peers, avoiding a hangup busy loop. Transient accept errors
(`ECONNABORTED`, `EMFILE`, `ENFILE`) disable listener polling for 50 ms without
blocking existing clients or completion wakes; repeated failures restart the
backoff instead of ending Core or spinning.

An exhaustive `Method::lane` match reserves two control workers (32 admitted
jobs), two ordinary workers (32 jobs), and six slow workers (six jobs, including
executing work). All eleven D2 controls have explicit entries. Unknown wire
names pass through ordinary validation; a new enum variant requires an explicit
classification. Ordinary reads and writes cannot queue behind stalled scans.
Only methods whose own dispatch can wait for external work use the slow lane,
even when an individual request would replay or use cached data. Local recovery
preflight and discovery/design reservation, receipt replay and background-thread
handoff stay ordinary. Launching asynchronous provider work does not make the
request slow.

The slow-lane audit is: `probe`, `providers`, `cli_status`, `models` (synchronous
CLI checks/scans); `start`, `team_route`, `team_propose`, `design_start_plan`
(synchronous `Pins::probe` on applicable paths); `recover` (optional checkpoint
rewind invokes Git); `git_status` (Git inspection); `git_delivery`, `mcp_configure`
(Git/configuration work and confirmation dialogs). These external calls run
outside the state mutex. `discovery_send`, `design_propose` and `recovery_status`
perform no synchronous CLI, dialog or network work.

Dispatch workers do not read/write sockets or encode replies. Two separate
encoding workers produce frames capped at the existing 4 MiB limit. The reactor
writes at most 64 KiB per client per turn, with a total four-second write deadline.
Independent output allowances (32 control, 32 ordinary, 12 slow) bound retained
Values/replies without holding dispatch permits. Admission saturation returns the
existing `Service is busy` / `service_busy` error **before dispatch**. An executed
request whose response cannot be delivered retains an uncertain transport
outcome; it is never relabelled busy. Keyed receipts remain authoritative. Health
fields, strict JSON validation, socket permissions and cancel persistence order
are unchanged.

`stop` still refuses active execution or a held delivery confirmation lock. A
successful stop closes incomplete readers immediately, drains accepted requests
and bounded output writes, and joins dispatch, encoder, run and discovery threads
before removing the socket. Already accepted slow work can delay full shutdown
until its existing timeout; acknowledgement does not wait for it. No mechanism
answers or bypasses a human confirmation.

State-lock audit (wire names omit `v1.`):

| Methods checked | State work and external-work boundary |
| --- | --- |
| `health`, `probe`, `cli_status`, `models`, `extensions` | No state guard; atomics, CLI checks/scans or extension inspection. |
| `providers` | Read activity, release state before probes. |
| `git_delivery`, `mcp_configure` | Try existing delivery lock, copy home, release state before Git/dialog/configuration work. |
| `git_status` | Build database-backed inspection, release state before Git process checks. |
| `recovery_status`, `recover` | Read recovery material, release state for local input preflight. Recover can also rewind via Git, outside state, then reacquires/rechecks before reservation. |
| `start`, `design_start_plan`, `team_route`, `team_propose` | Validate/reserve under state; release for `Pins::probe`, then revalidate. Execution uses tracked threads outside state. |
| `discovery_send`, `design_propose` | Persist reservation; provider invocation uses a tracked thread outside state. |
| `tools`, `decide_tool`, `mcp_inventory` | Read run/gate/home, release for local inventory/extension inspection/tool recheck; decide-tool replays/revalidates after reacquiring. No tool invocation. |
| `stop`, `events`, `pause`, `resume`, `cancel`, `pause_task`, `resume_task`, `stop_turn`, `cancel_task`, `discovery_cancel` | Database/live state and nonblocking delivery-lock check. Persist cancellation before flags/notifications. |
| `approve_plan`, `request_plan_change`, `quota`, `set_quota_policy`, `reply_preview`, `steer`, `decide_steering`, `propose_replan`, `replan`, `decide_replan`, `tool_request`, `worker_answer`, `answer_questions`, `chat`, `send_lead_message`, `send_correction`, `retry_task`, `reassign_task`, `recovery_options` | Local validation, transactions and interaction queues/gates; no synchronous provider/dialog/network call. |
| `thread_rename`, `thread_archive`, `thread_fork`, `design_edit`, `design_decide`, `save_team`, `save_note`, `forget_note`, `discovery_open` | Local validation, catalog/file inspection and database writes. |
| `agents`, `task_workspaces`, `task_diff`, `execution_report`, `context_budget`, `memory`, `worker_dialogue`, `questions`, `provider_registry`, `thread_timeline`, `discovery_read`, `discovery_list`, `conversation`, `projects`, `timeline`, `history`, `graph`, `run`, `snapshot`, `handoff`, `teams`, `team` | Database projections, local file/artifact reads and live interaction snapshots. |
| `github_status`, `github_tracking`, `ship_draft`, `ship`, `export_patch`, `changes`, `diff`, `decide_candidate`, `evidence`, `patch`, `integration_status` | Cached GitHub receipts and local candidate/evidence validation; no Git execution, publishing or network request. |

SQLite, local filesystem stalls, expensive replay and CPU starvation remain
outside the measured guarantee. These local operations still share the state
mutex; SQLite has a 500 ms busy timeout per lock wait. No safety or persistence
check was removed to meet latency.

The ignored `control_lanes_07_measure_before_and_after` benchmark uses 20 fresh
contention waves of ten concurrent calls: 200 attempts per scenario, each with a
six-second client budget. Successful-response percentiles are separate from all
attempts; drops/timeouts are printed. Reviewer-supplied red results outside the
agent sandbox, on unchanged production code, followed by reviewer-supplied after
measurements (debug build, reviewer machine, 2026-12-22):

| Scenario | Before | After |
| --- | --- | --- |
| 20 silent clients | 0/200 answered; drops, broken pipes and timeouts. Successful p50/p95/max undefined; exact attempt percentiles not supplied. | 200/200 answered; p50 12.205 ms, p95 21.156 ms, max 26.026 ms; 0 failures. |
| Six stalled CLI scans | 0/200 answered; all timed out near 6,002 ms. Exact attempt p50/p95/max not supplied. | 200/200 answered; p50 10.364 ms, p95 17.496 ms, max 23.568 ms; 0 failures. |
| Real cancel of an ignoring double | Acknowledgement 1.690 ms; process group gone 40.558 ms. | Acknowledgement 1.851 ms; process group gone 26.958 ms. |

The agent sandbox denies Unix socket binding (`Operation not permitted (os
error 1)`). The after transport and process-group observations above come from
the reviewer's outside-sandbox run. The in-process dialog test holds the real
delivery mutex and all six slow slots while controls run, without opening `osascript` or adding consent
bypasses.

### Project memory and context

[Note storage](src/store/memory.rs) maintains separate project identities, versioned notes and keyed mutation receipts. The v3 upgrade runs after bootstrap inside the opening transaction. The Job stores ordered references. [Session preparation](src/engine_session.rs) includes those references in the session and graph fingerprints. [Lead context](src/memory.rs) resolves the exact versions through a short read-only snapshot and rechecks after publishing the budget. It measures the actual CLI encoding for each provider attempt. Workers, reviewers and adapter snapshots keep their original scopes. The [P7 exchange buffer](src/conversation.rs) keeps only completed pairs and records dropped IDs. Read [P14](P14.md) before upgrading a store.

### Structural replanning

[Graph validation](src/graph/replan.rs) shares the wave reservation with P10. A user request or a Lead suggestion waits for worker completion, quota handling and required reassignment. The Lead supplies a complete graph and replacement map. Rust checks the frozen grants, completed identities, lineage and routing, computes invalidations and publishes a private preview. [Store](src/store/replan.rs) validates a matching human decision through [the replay reducer](src/graph/replan_replay.rs) before committing the change and all new task declarations in one transaction. Review and P6 recovery use the resulting graph. See [P13](P13.md).

### Local tool boundary

[Planning](src/tools/planning.rs) combines an independent [registry](src/tools.rs) with only the Lead's frozen source map. The shared [JSON decoder](src/strict_json.rs) rejects duplicate keys. One exact interactive decision permits a single claimed invocation. [Runner](src/tools/runner.rs) executes a private copy of verified bytes in a dedicated macOS sandbox with bounded pipes and an empty environment. The [MCP](src/tools/mcp.rs) and [plugin](src/tools/plugin.rs) adapters validate the response before the Lead receives an untrusted excerpt. [Tool replay](src/store/tools.rs) checks the grant sequence and plan provenance. A started call without a durable finish after interruption is unknown. See [P12](P12.md) for the registry and unsupported cases.

## State and identity

| Identity | Owner and lifetime | Client rule |
| --- | --- | --- |
| Canonical project, preset, job key | Store freezes a team and goal at submission. Presets can change independently. | Retain the exact initial payload for an uncertain submission. A new goal needs a new key. |
| Run ID and parent ID | One attempt per run. P6 recovery creates a distinct child. | Reset selection, message IDs, cursors and controls on a run switch. Never mutate an old run to look active. |
| Event `seq` and `through_seq` | Global increasing SQLite event sequence, observed within a run. | Pin the upper bound during paging. Gaps may belong to other runs. Apply before advancing the cursor. |
| Project note ID, version and digest | Reviewed text is private to a canonical directory. Edits increment the version and deletes retain a receipt. | Refresh stale edits. Submit exact reviewed references in priority order for each new run. |
| Message ID and message key | Per-run message order and deduplication. P7 stores a key digest. | Reuse the key only for the same run and exact text. A receipt precedes a possible answer. |
| Gate kind and version | Human decision in an active interaction. Plan, recovery and correction have distinct counters. | Read the live gate again on conflict. A phase label cannot authorize a decision. |
| Task ID, attempt, turn ID | A task may execute repeatedly under different workers. A turn ID expires when its process ends. | Match the displayed task and turn before controls. Never infer execution from a cached result. |
| Structural request ID and graph version | Each opt-in run starts at version 1. Each accepted replacement advances it once. | Pair the live version with the run and request IDs. Rejection keeps the same version. |
| Plan version, graph revision, workspace attempt | Proposal edits, recovery decisions and correction rounds are separate. | Retain all three. Never increment one on behalf of another. |
| Checkpoint key, tested digest, review digest | Task reuse, candidate validation and human delivery decisions cover different inputs. | Recheck all evidence after a changed decision or candidate. Only the appropriate digest can authorize an action. |

### Persistence and restart

Before changing the socket or opening SQLite, [the service](src/service.rs) takes an exclusive lock on `core.lock` for the daemon's lifetime. On macOS it opens this descriptor with `O_CLOFORK`. A [provider owner](src/provider/guard.rs) can be between fork and exec when the daemon dies. Closing the descriptor at exec alone would let that child keep the lock after the daemon exits. A second live daemon must still fail immediately. Never unlink the lock file to recover a service.

The daemon owns the socket and opens `core.sqlite3` under the private `OMNI_NATIVE_HOME` or `~/.omni-native`. The current schema uses `user_version=3`, WAL, foreign keys and full synchronous writes. The `teams` table stores presets, `runs` stores immutable job JSON plus lifecycle fields, and `events` stores ordered phase, agent, kind, message and timestamp records. Authorized local delivery commands can open their own connection. SwiftUI never opens the database.

The snapshot is a consistent SQLite read plus live interaction state. [Activity](src/store/activity.rs) exposes filtered projections. Raw events and SQLite can contain plaintext source, questions and diagnostics. Use explicit field allowlists for activity and support exports. Keep raw data out of ordinary logs, handoffs and clipboard actions.

| Situation | Correct action |
| --- | --- |
| Client window closes or response is lost | Reconnect, negotiate, fetch snapshot and history. An open gate survives client loss. Retry only a documented idempotent request with its original key. |
| Running task is paused | Resume the existing run or turn. An in-flight CLI can finish while publication waits. |
| Daemon exits | Store startup marks unfinished runs interrupted. [P6](P6.md) checks cancellation, frozen inputs and available checkpoints. Only an explicit recover request starts a child. |
| Same project, changed inputs | Do not reuse the saved session. Inspect the drift and choose an explicit new attempt. |
| Failed worker or unavailable CLI | [Role routing](src/routes.rs) and [task recovery](src/graph/recovery.rs) check permitted alternatives. Exhausted providers stay excluded in the current run. Two recovery revisions and two development corrections are distinct budgets. |
| Submitted delivery operation has an uncertain outcome | Inspect the recorded attempt and current target before any further action. Never use a model response as authorization. |

### Conversation and permissions

The user talks to the Lead. [P7](P7.md) stores complete exchanges in the journal. [Memory](src/conversation.rs) includes at most 12 recent successful exchanges within 32 KiB, alongside the current question, goal, stage and most recent proposed plan. [Conversation history](src/store/conversation.rs) supports paging after settlement. A recovered child links to the parent, starts empty and never resubmits its messages. Free text cannot approve work.

A CLI-only interactive team has one Lead, one to four workers and an independent reviewer. [Context loading](src/context.rs) and [skill pin verification](src/extensions.rs) bound each role's inputs. A fallback receives the owner's approved task scope. [Checkpoint validation](src/graph/checkpoint.rs) binds actual inputs and dependencies. [P3](P3.md), [P4](P4.md) and [P5](P5.md) keep terminal confirmation, local observations and explicit remote operations separate.

## Proposed decisions for P8–P16

**Status · P8–P14 delivered, [P15A and P15B verified](P15.md#p15b-adapter-results), [P15C partial](P15C.md), P16 distribution pending.** The roadmap order is agreed. Protocol names, limits, migrations and algorithms below remain design choices until implemented and verified. Each plan gives the user flow, file-level tasks, examples, failure tests and a separate SwiftUI brief.

| Phase and decision | Reason and trade-off | Proof required |
| --- | --- | --- |
| [P8 · one typed clarification gate](plans/P08-interactive-questions.md) | A question is a blocking request for input. Treating ordinary chat as an answer would lose validation and version checks. Serial gates defer unrelated decisions. | Duplicate or stale submissions cannot approve the plan or dispatch work. |
| [P9 · derive agent cards from the journal](plans/P09-subagent-experience.md) | Another scheduler would duplicate task state. Replay costs increase with history, so page the results and measure it. | A reassignment retains the owner's history and shows the new executor exactly once. |
| [P10 · separate transient text and durable steering](plans/P10-live-conversation-steering.md) | Polling preserves v1 framing. A disconnected client may miss previews, so the committed answer replaces them. | Partial streams cannot become approvals or enter context. A proposed change waits for review. |
| [P11 · opt-in quota waiting](plans/P11-quota-auto-resume.md) | A known deadline can justify one retry. Unknown limits cannot justify a timer. Waiting holds the project slot. | No early, duplicate, paid or unattended post-crash dispatch. |
| [P12 · exact local tool grants](plans/P12-mcp-plugin-execution.md) | Discovery alone cannot establish trust. The first increment restricts tools to verified local read-only operations. | A changed binary or argument invalidates approval. Uncertain calls never replay automatically. |
| [P13 · versioned graph replacement](plans/P13-advanced-replanning.md) | An approved immutable revision leaves a replayable audit trail. New grants require an explicit new job. | Live and replayed graphs agree, including invalidation of descendants. |
| [P14 · explicit project memory](plans/P14-memory-context.md) | Users choose what crosses sessions. Durable entries require a migration and deletion policy. | No cross-project input. Deleted entries leave future prompts and changed inputs invalidate recovery. |
| [P15A · Core E2E](plans/P15A-core-e2e.md) | Offline CLI doubles yield repeatable failures. | Stable release traces across three runs. |
| [P15B · adapter comparison](plans/P15B-contract-integration.md) | Swift and Rust consume the same scenarios. | Matching outcomes, identities and receipts. |
| [P15C · full application](plans/P15C-full-application.md) | The complete app journey needs feature parity. | Desktop, accessibility and live CLI evidence are recorded separately. |
| [P16 · staged release gates](plans/P16-production-readiness.md) | Separating candidate verification from publishing makes rollback rehearsable. | Restore a private backup, verify a clean install and record any outstanding release blocker. |

## How the proposed phases fit together

| User action | Data path | Authority and conflicts |
| --- | --- | --- |
| Ask or follow up | P7 keyed message → P10 optional preview → one durable answer | A preview never enters P7 history. P14 selects additional Lead context before the call. |
| Respond to the Lead | P8 group → validated human answer → next planning turn | A response answers one version. Approval remains a separate gate. |
| Watch an agent | P9 event projection → current snapshot for controls | Every action targets the live turn. P11 wait state and P13 replacements are annotations on the same work. |
| Change work | P10 pending instruction or P13 graph proposal → reviewed decision → next wave | Only one pending change. Revalidate its base after every competing transition. |
| Authorize a tool | P12 read-only request → scoped grant → isolated invocation | One exact call. Never resume an uncertain invocation from P6 or P11. |
| Recover after interruption | P6 source checks → explicit child → new plan approval | Compare every phase's effective inputs. Unverifiable changes force a new attempt. |
| Qualify a build | P15 correlated traces → P16 candidate and restore evidence | Keep verification, distribution approval and external publication independent. |

For P8 onward, route planning responses through one strict decoder. A normal assignment plan or task graph retains its original shape. A supported question or tool request must match exactly one opt-in variant. Reject unknown, ambiguous or mixed plan and action objects. Persist only one blocking gate at a time. Cancellation invalidates all pending operations. Pause holds dispatch. A required worker recovery takes precedence over a queued edit and triggers a base check before the edit is shown again.

## Shared implementation rules for the plans

- **Opt in.** A new blocking feature requires explicit support from the submitting client. Use optional Job fields omitted at their defaults. Preserve the old serialized job when absent. Feature discovery goes through `rpc_methods!` in [service](src/service.rs). Register a capability only with its implementation, validation and tests.
- **Concurrency.** Validate inputs under the existing state lock, perform slow work outside it, then recheck run, cancellation, gate and revision before committing. Do not call providers while holding the interaction mutex. For new keyed decisions, store a receipt with the event in one transaction. Compare a canonical typed payload digest on replay. Identical retries return the original result and conflicting payloads fail.
- **Events.** Keep each persisted payload within 65,536 bytes. Include run-scoped identity, reject invalid transitions during replay and never publish uncommitted state. Separate private data from allowlisted public projections. Never use a UI sequence as an event cursor.
- **Compatibility.** P8–P13 use additive events and optional fields on schema v2. P14 upgrades to v3 transactionally. Preserve the exact serialization and fingerprints of jobs without notes. Reject unknown future schemas before writes. Include a pre-feature fixture and an interrupted-run fixture in migration tests.
- **Boundaries.** Keep model calls on signed-in CLIs. Never widen scope, select an API, publish or silently re-dispatch on restart. Protect the active project lock through waits. A new feature that changes worker inputs must extend the workspace or task fingerprint before enabling reuse.

## Verification and handoff

From `native/` on macOS, use a disposable project and private service home. Run the focused test in each plan first. A filter that selects zero tests provides no evidence. Then run the shared checks.

```sh
export PATH="$HOME/.cargo/bin:$PATH"
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo build --locked --release
cargo test --locked --all-features -- --include-ignored
git diff --check -- .
```

The macOS P15A baseline is 117 library, 50 lifecycle, 12 E2E and 8 policy tests. Repeat the [release matrix](P15.md#reproduce-p15a) three times for a new P15A evidence record. Record the actual totals, new failure cases and offline versus live evidence. Update [IPC](IPC.md), [README](README.md), [roadmap](ROADMAP.md) and [handoff](HANDOFF.md) when behavior ships. The SwiftUI agent owns desktop edits and contract tests in its own worktree. Track Core completion and desktop verification separately. Commit or push only on user request.
