# Lead threads, CLI routing and worker questions

**Lead P4 · codex/lead-readiness · 2026-12-17.** This extends the [discovery workflow](LEAD-DISCOVERY.md). The desktop work and P15C evidence belong to separate builds. No change to the release decision.

[Scheduling and worker context budgets](LEAD-EXECUTION.md) describe additional opt-in controls on this branch. Omit the policy for the behavior below.

## Protocol conventions

Use the exact `v1.` method names advertised in `health.methods`. Keep the old flow available. Only send new optional fields to a compatible Core. A thread mutation below takes `thread, version, key` as in [discovery](LEAD-DISCOVERY.md#wire-contract). Save the complete request before dispatch. Reuse it unchanged to reconcile a lost receipt. A stale version needs a fresh read. Never approve or resubmit changed input automatically. Times are Unix seconds.

## A · A conversation spanning runs

A project thread keeps the same Lead while successive reviewed designs start different runs. Read the current run with `discovery_read.run_id`. A fresh discussion invalidates the active approval and preview. The latest eight linked runs, including retry and recovery descendants, remain in `runs`, newest ID first. Each contains `id, parent, status, goal_excerpt, last_test_event, last_review_event`. Chat and design turns receive these facts, including up to 512 characters of each goal. They receive no raw test output, worker dialogue or review text from this projection. Always use the current delivery state before telling a user that changes were integrated.

| Method | Additional input | Behavior |
| --- | --- | --- |
| `v1.discovery_list` | `project` and optional `before, query, archived` | Default active only. Up to 50 rows with nullable `title` and boolean `archived`. Literal substring search across titles and stored discovery chat and design JSON. ASCII queries use SQLite lowercase. Non-ASCII queries compare Unicode lowercase text, including Vietnamese Đ and đ. Accents and Unicode normalization forms remain significant. Query limit 200 UTF-8 bytes. |
| `v1.thread_rename` | `title` | Local mutation. Nonblank title up to 200 UTF-8 bytes without control characters. |
| `v1.thread_archive` | `archived` | Rejects active linked work. Restore before further thread mutations. Archival retains private history and does not revoke run controls. |
| `v1.thread_fork` | `at_version, title` | Returns the parent receipt plus `child`. Copies up to 12 successful discussion pairs within 32 KiB through that version. An unresolved question follows the discussion. The child starts at version 0 with `origin: {thread, version}` and no inherited design authority, team, grants, run or cursor. |
| `v1.thread_timeline` | `thread` and optional `after, through, limit` | Read-only. Default after 0 and limit 50, valid limits 1–100. Returns `thread, items, through, next_after, has_more`. |

A thread cursor is independent of run event sequences and discovery versions. Keep `through` fixed across pages. After the last page resume polling from that bound without `through`. A pending discovery step and its settlement produce distinct cursor entries pointing to the same version. Update the existing bubble. Each reference contains `cursor, at, version, state, seq, run_id, kind, phase, agent, task_id, turn_id`. Inapplicable fields are null. Resolve content with the private discovery, run or dialogue methods. A thread reference is insufficient to approve anything.

Use `run_id` and `task_id` to locate the card. The thread feed carries the recorded `task_id` and `turn_id` for `pause_task`, `resume_task`, `stop_turn` and `cancel_task`. A `recovery_selected` reference identifies the task. Its `turn_id` is null because the choice precedes the next dispatch. Read a fresh snapshot for the active turn.

The private SQLite v3 store gains `thread_runs` and `thread_feed` with indexes and triggers in the startup transaction. Existing history is indexed once using recorded seconds and stable tie breaking. Events from different journals in the same historical second have no guaranteed real-time ordering. New references use insertion order. Back up private state before upgrades and use separate homes for different builds.

## B · Passive provider inventory and reviewable routing

`v1.provider_registry` takes `thread, preset`. It reads a saved CLI-only preset, executable metadata and the latest 512 CLI and quota events in linked runs. It starts no process, session or sign-in. It excludes discovery turns. `lead_matches` compares configured provider and model to the thread Lead. `profiles` lists role, name, permission, scope, edit/create/shared paths, `primary` target, `fallback_workers` and `fallback_clis`. These are configured options. Check the actual approved assembly for retained routes.

Each registry read or route preview checks each distinct CLI executable once across primary and fallback profiles and uses one timestamp for quota decisions. A later request reads the current preset and samples availability again. The registry grants no authority to launch a worker.

- A target has `provider, model, installed, auth_evidence, auth_at, quota, responses, failures, elapsed_ms, last_outcome, last_at, lead_preview, blocked`. Empty model means CLI default. Counts and elapsed time cover actual recorded calls for the requested provider/model pair. Skipped calls are excluded. A response does not imply tests passed.
- Provider-level `auth_evidence` is `unknown`, `response` or `auth_required` with the observation time when available. `quota` is null or the last unsuperseded observation with `provider, observed_at, reset_at`. A newer provider response supersedes older exhaustion. Unknown reset, remaining allowance, current account state, actual model and pricing must stay unknown. No active quota probe.
- `lead_preview` marks Claude preview support in the existing Lead reply flow. `structured_output: "core_validated"` refers to validation in Rust. `provider_tools: false` and `local_tools: "lead_opt_in"` describe the adapter restrictions. A discovery-linked start does not turn local tools on.

`v1.team_route` takes the common mutation fields plus `preset, test, routing` and optional `worker_questions`. Example routing file for an existing preset follows.

```json
[
  {"specialty":"Backend","prefer":["API Claude","API Codex"],"paths":["api.ts"]},
  {"specialty":"Frontend","prefer":["Web"],"paths":["view.ts"]}
]
```

Use 1–12 distinct specialties. Each preference list contains exact, distinct worker names from the preset. Optional `paths` lists up to 12 required write grants. Core checks every name and picks the first eligible profile per specialty. It skips insufficient grants, missing executables, observed authentication rejection, an unexpired known quota reset and a last observed model rejection. Unknown availability may still require sign-in at execution. The reason records each selection and preceding exclusions. Repeated selections collapse to one worker. No eligible route or an invalid combined team fails the entire request.

This is a local preview using the existing assembly validation. The rule constrains roster selection. It does not bind individual tasks to paths or create runtime fallback grants. Review all selected permissions, the shared goal, retained fallback list and assembly digest. Use `design_start_plan` and then the separate plan approval. To change a model or grant, change the preset and request another preview.

## C · Worker questions

Enable `worker_questions: true` on `v1.team_route` or `v1.team_propose` before reviewing the assembly. The setting is included in its digest. Direct `v1.start` also accepts this flag on interactive, coordinated, non-rehearsal CLI jobs. Default off. The P8 planning flag is independent. Additional provider turns can consume quota.

1. A worker may return one required [P8](P8.md) question instead of files. Core limits the exchange to one per dispatch, two per task and twelve per run. It journals the question under the current task and turn.
2. A text question may be resolved by the Lead using an exact passage of at least four characters from the shared goal. The Lead may name another selected worker to confirm that quote. Only a strict positive confirmation passes. Core checks literal inclusion. The model judges relevance. Consultation receives the goal and question, with the proposed quote for verification. Core supplies no worker snapshot, private thread history or human answers to the peer. Model-generated text may repeat sensitive material.
3. A choice, missing evidence, busy Lead, invalid reply, failed consultation or peer veto requires human input. The requesting turn waits independently of the run gate. Core can record a validated independent task completion while its sibling waits. Shared writes, failure handling and the next wave wait for the entire wave to return.
4. A validated answer goes back to the requesting executor with its own original inputs. Scope checks, tests, separate review and delivery remain in force. A second question in the final response cannot trigger another exchange in this dispatch.

`v1.snapshot` exposes live `worker_questions[]` when enabled. Each entry has `task_id, turn_id, request_id, executor, questions`. Treat an absent array as empty. Only a pending, unpaused turn on a running job can accept an answer. Use `v1.worker_answer` with exactly the following shape.

```json
{"id":42,"task_id":"a","turn_id":3,"request_id":"w3","key":"answer-42-3","answers":[{"id":"method","selected":["one"]}]}
```

Use the actual IDs and a stable key. Apply the P8 answer schema, including the field `text` for text questions. The receipt contains `id, task_id, turn_id, request_id, accepted, replayed`. Persistence precedes wakeup. Identical requests recover the receipt after restart. A changed request under the same key fails.

When a turn stops, retire its input. If the user chooses a different executor at the recovery gate, keep the same task card and show a new attempt. A new question requires the replacement turn and request IDs from the snapshot. Never carry a draft or answer key across attempts. Only reconcile an uncertain answer with the original payload on explicit request.

`v1.worker_dialogue` takes `id` with optional `task_id, through` (run event sequence). It returns `id, through_seq, items`. Events in order are `worker_question`, optional `worker_peer_checked`, then `worker_lead_answer` or `worker_escalated` followed by an accepted `worker_answer`, if any. The run and thread timelines expose references. The private dialogue and raw event journal contain sensitive text. Exclude these from logs, analytics and exports. History alone never reopens input. Cancellation or restart closes live requests. Interruption after a worker question requires explicit retry and fresh planning. No automatic continuation from a stale answer.

An interrupted run with a recorded worker question still reports `retry_required` with an empty `checkpoint_tasks` list. Use `v1.start` with a new key, the interrupted parent ID and matching settings. After fresh planning and approval, Core can reuse a validated independent submission when the entire graph and workspace base match. A task that asked a question, a shared writer and their descendants run again. The child must pass its own tests, review and human gates. See the [eligibility rules and offline checks](plans/lead/HARDENING-FIX.md).

## CLI examples

Run in an isolated Core home. Replace example IDs, versions and keys using the latest snapshots. These are independent examples.

```sh
core=./target/release/omni-core
"$core" thread-search "$project" "sign-in" active
"$core" thread-timeline 7
"$core" thread-rename 7 10 rename-1 "Email sign-in"
"$core" thread-fork 7 11 branch-1 3 "Alternative design"
"$core" thread-archive 7 12 archive-1 on
"$core" thread-archive 7 13 restore-1 off
"$core" provider-registry 7 Product
"$core" team-route 7 14 route-1 Product test.js routing.json --worker-questions
"$core" worker-dialogue 42 a
"$core" worker-answer 42 a 3 w3 answer-42-3 answers.json
```

The alternate assembly syntax is `team-propose THREAD VERSION KEY PRESET TEST [--worker-questions] [WORKER ...]`. For direct runs put `--worker-questions` after `interactive` and before `coordinate`. Answer files contain only the answers array.

## SwiftUI handoff after P15C

Work on a separate UI branch that contains these capabilities. Leave the P15C candidate unchanged. Use the existing Lead composer and task cards. Add project search, archive, rename and fork. Restore thread and run selection independently. Merge references by cursor, update pending versions in place and keep task cards keyed by run and task. Show historical attempt details separately from current controls.

Render configured routes, observed outcomes and unknown availability separately. Show the full assembly and the extra provider usage before opt-in. Surface each pending worker question inline in the Lead conversation with executor, task and jump-to-card actions. Reuse typed inputs, track drafts per request and reconcile unanswered receipts after reconnect. Avoid double actions from two windows. Verify stale turn refusal, concurrent questions, keyboard navigation, VoiceOver, legacy Core fallback and restart using offline doubles. Keep direct worker chat and delivery approvals outside this feature.

## Offline verification

From `native/` run `cargo test --locked --offline --release --test e2e -- --test-threads=3` on macOS. The [discovery cases](tests/e2e/discovery.rs) exercise two reviewed runs, restart, backfill, fork, archive and passive role selection. The [dialogue cases](tests/e2e.rs) exercise a completed sibling, evidence, peer confirmation and veto, failed journal writes, replay, cancellation and restart. Use [the existing contract runner](test-swift-contract.sh) for old client compatibility. See the [P4 handoff](plans/lead/P4-continuity.md) for the transfer fixture and the three required desktop suites.

### Development evidence · 2026-12-15

On the isolated development checkout, formatting and Clippy with warnings denied passed. The offline release suite passed 220 tests with four opt-in checks skipped (installed CLI versions and three P16 release or restore checks). After adding the known-reset and rejected-sign-in test, the entire release E2E target passed 37/37, up from 36/36. This gives 221 distinct passing Rust tests across the two runs. The existing P15B runner matched all ten scenarios across 40 tests with the same Core binary. No signed-in providers or app windows were used. This is compatibility evidence for the existing client. P15C still belongs to the integration branch.

## Conversation continuity, K3b

- Each entry carries its own `lead`. The thread's CLI is that of its last successful turn. Failed, cancelled and interrupted turns leave it alone. Open keys and send keys replay after a change.
- The note and the latest exchanges replace the limit of 12 exchanges. Notes are saved per thread and version, with the last version they cover. A new CLI receives the same note.
- A fork copies the exchanges up to its point into rows of its own, with negative versions, and the newest note that covers nothing after that point. It never reads from its parent later. Forks made before K3b keep the bounded copy they have.
- Facts of linked runs add changed files and whether the result was accepted.

See [the wire contract](IPC.md#conversation-options).
