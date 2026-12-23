# Scheduling and worker context budgets

**Development branch · codex/lead-design · 2026-12-15.** This is the opt-in D and E extension to [Lead continuity](LEAD-CONTINUITY.md). P15C uses its own integration candidate. Keep its state and evidence separate.

## Enabling a policy

Check for `v1.execution_report` in `health.methods`. Only send `execution_policy` to a compatible Core. For isolated workspaces and worker tools or artifacts, also [check field support](WORKER-IPC.md). Existing clients may omit it. The CLI reads a strict JSON object from a regular file. See [this example](examples/coordinate/execution-policy.json).

```json
{
  "order": "critical_path",
  "max_parallel": 3,
  "provider_limits": {"claude": 1, "codex": 2, "agy": 1},
  "worker_context": "task",
  "max_worker_bytes": 65536
}
```

| Field | Valid values | Default inside a policy |
| --- | --- | --- |
| `order` | `critical_path` or `task_id` | `critical_path` |
| `max_parallel` | Integer from 1 to 4 | 4 |
| `run_budget` | [Run-wide model call and automatic retry limits](#run-budget) | Omitted |
| `provider_limits` | Optional limits from 1 to 4 per `codex`, `claude` or `agy` | Empty map |
| `worker_context` | `full` or `task` | `full` |
| `max_worker_bytes` | Integer from 1,024 to 262,144 | No additional worker limit |
| `worker_tools` | [W5 CLI versions, call ceiling and per-call timeout](WORKER-PROVIDERS.md#explicit-policy) with isolated task context | Omitted |
| `worker_artifacts` | Boolean on a known W7 Core. Requires `worker_tools` when true. Enables [private checkpoints and anchored merge](WORKER-ARTIFACTS.md) | False, omitted on write |
| `workspace` | `snapshot`, [`git_worktree`](LEAD-WORKTREES.md) with both workspace methods, or [`isolated`](WORKER-ISOLATION.md) on W4 with task context | `snapshot` |

Omitting the entire policy keeps the original ID order, full worker context and existing event stream. An empty object opts into critical path order and measurement. To measure the original behavior use `{"order":"task_id"}`. Unknown fields or invalid values fail before a provider turn.

- **Discovery** accepts the policy on `v1.team_route` and `v1.team_propose`. Read `assembly.execution_policy`. The reviewed assembly digest includes this policy. `v1.design_start_plan` takes the digest as before. Replacing the policy requires a new assembly and plan.
- **Direct start** accepts the object on `v1.start` with interactive coordinated CLI execution, a project test and rehearsal disabled. Submit a new key when changing settings. An explicit retry needs the desired policy again. A different policy prevents ordinary retry checkpoint reuse.
- **Recovery** carries the stored policy into the child. The plan still needs fresh approval. A reused worker checkpoint has no new CLI call. The original project, ownership, permissions, prerequisite signatures, skills and test conditions still apply.

These are independent CLI examples. Replace identifiers and use a disposable project with a valid preset. Starting a plan can use signed-in CLI quota.

```sh
core=./target/release/omni-core
policy=examples/coordinate/execution-policy.json
"$core" team-route 7 14 route-1 Product test.js routing.json --execution-policy "$policy"
"$core" team-propose 7 14 preview-1 Product test.js --worker-questions --execution-policy "$policy" Backend Frontend
"$core" interactive --execution-policy "$policy" coordinate "$project" start-1 "$goal" Product test.js
"$core" execution-report 42
```

## Run budget

Check `health.run_budget_capabilities.version == 1` and the advertised bounds on this connection before sending `run_budget`. A missing capability means the client cannot enforce this request. Stop and keep the requested limits visible. Never strip them on fallback. For example, a policy file for up to ten model calls with automatic retries disabled is

```json
{
  "max_parallel": 2,
  "worker_context": "task",
  "run_budget": {"max_calls": 10, "max_auto_retries": 0}
}
```

Both fields are required integers. `max_calls` accepts 1–1,024. `max_auto_retries` accepts 0–1,024. Null, unknown fields and out-of-range values fail validation. Omission keeps existing behavior. The policy is fixed before planning and appears in the assembly digest, job and plan gate. Planning already consumes calls before approval.

**Model calls.** Every run has one shared counter. Core reserves a slot before each model dispatch, including Lead planning, chat, consultations, replan, each W5 handshake and follow-up, merge and review. Failures and interrupted attempts retain their slots. Concurrent workers compete for the same allowance. Local input refusals, version probes, local checks and checkpoint reuse do not debit it. The per-dispatch W5 limit and all existing safety limits still apply.

**Automatic retries.** Recovery requires both a remaining call and the following allowance.

| Decision | Debit |
| --- | --- |
| Automatic worker recovery | One per failed task, reserved as one batch before asking the Lead to replan |
| Automatic CLI fallback | One per route switch |
| Quota recovery | One before a permitted wait and retry, even if the wait later aborts |
| Failed build or tests | One per automatic correction round |

A follow-up during normal dialogue or tool use consumes a model call only. An explicit human recovery choice or reviewer correction approval does not debit automatic retries. All further dispatches still require call slots. Recovery authorizes no additional grants. A rejected recovery decision never starts a new automatic attempt. Successfully completed peers retain their checkpoint evidence.

**Evidence.** `v1.execution_report.run_budget` exposes `calls_reserved`, `auto_retries_reserved`, `remaining_calls` and `remaining_auto_retries` only for a budgeted run. The journal records cumulative counters and a reason in `run_budget_reserved`. A refusal produces `run_budget_blocked` with a code. Required work stops with `run_call_limit` or `auto_retry_limit`. Optional chat failures stay local. Existing usage totals count settled calls and blocked dispatches separately. Reservations can exceed settled calls while a dispatch is running or after interruption.

**Scope.** Replaying the same request key returns the same run. A separately requested child or retry has a new run ID and fresh counters. Discovery turns before the run, version checks, internal provider behavior, token billing and elapsed time require separate controls. A call allowance cannot guarantee a spending ceiling.

## D · Scheduling

The Lead proposes tasks, dependencies and scoped destinations. Core validates the graph and applies the user policy separately. A provider cannot set its own limits. For each wave Core computes ready tasks, ranks them by the longest downstream chain including the task itself and breaks ties by ascending task ID. With `task_id` order only the ID decides priority. The depth treats each task as a unit of work. It does not predict duration.

Core takes at most one ready task per executor, up to the global limit for this run and the limit for each executor's CLI provider. Other eligible providers can fill the remaining slots. A wave reads one snapshot and joins before the next wave. Shared writes merge in stable ID order. With worker questions enabled, independent tasks can publish checkpoints in completion order while a sibling is waiting. A waiting worker can hold that boundary. Limits apply to primary task dispatch in this run. They do not throttle all provider processes, consultations, Lead calls or other runs on the machine.

The plan gate exposes `execution_policy` and `waves`. On approval, `v1.graph` and `snapshot.graph` expose the policy and `tasks[].critical_depth`. A dependency rewrite recalculates depths. Reassignment counts the replacement executor's provider. Approved structural changes recalculate remaining waves and keep completed tasks. Replay uses the policy stored in the job. No database migration is required.

Example with two tasks competing for one worker, `a` and `z`, and a second worker waiting for `z` to start `tail`.

| Order | Wave 1 | Wave 2 | Wave 3 |
| --- | --- | --- | --- |
| Task ID | a | z | tail |
| Critical path | z | a, tail | — |
| Critical path with both workers on one CLI limited to one task | z | a | tail |

## E · Context and usage

In `task` mode Core filters the editing worker's `source` and `create_files` to the task's exact write set before hashing the checkpoint and constructing the prompt. Shared destinations retain the original merge base. Prior outputs of unrelated modules are omitted. The task keeps the goal, instructions, skills, dependency summaries, its own previous attempt and correction feedback. For editors in this mode Core omits empty failure, dependency, prior attempt and feedback sections. Read-only tasks keep their authorized inputs. Use `full` when an editor needs other approved modules as source context. The independent reviewer still receives the merged candidate and test evidence.

When configured, the worker byte limit checks the complete prompt and the serialized CLI input, including AGY's JSON envelope. Core refuses an oversized request before dispatch. A required worker blocked by this limit ends the run with `error_code: "worker_context_limit"`. Retrying the same oversized input automatically would not resolve the local limit. A failed optional peer consultation falls back to human clarification. The independent Lead budget and provider ceilings remain in force.

### W6 adaptive worker context

This behavior applies to [W5 editing dispatches](WORKER-PROVIDERS.md) with `worker_tools`. It requires no new policy or provider permission. Clients that omit worker tools keep their existing prompts. The maximum is `max_worker_bytes` when configured and otherwise 256 KiB. The same limit applies to the UTF-8 prompt and its serialized CLI input. The agy transport can require more bytes for JSON escaping and framing.

1. Try the complete history on each call. If both sizes fit, send the original text unchanged. A replacement worker starts a separate session against its own CLI envelope with the original task grant. Each decision uses the frozen task and current operation history.
2. Preserve instructions, goal, grants, task inputs, dependency summaries, feedback and any clarification. Preserve the initial file manifest, the latest operation result and the latest read of each file as whole patch anchors. The final patch still needs exact original bytes at the approved offsets.
3. When over budget, replace older optional results in chronological order until the prompt fits. A `reread` entry carries the exact read request including its snapshot and the original file SHA-256 beside it. A `repeat` entry carries the original query or list request. Workers can resubmit a request through the existing protocol. Each request still needs the current grant and consumes a call. The model cannot raise the limit. No automatic reread occurs.
4. If the required content and handles still exceed either limit, Core records a blocked attempt before invoking the CLI for that call. A `worker_context_limit` refusal stops automatic quota retries and reassignment. Use smaller read pages or review a new job. This change leaves the 32 KiB coordinated editor input limit and durable checkpoint format in place.

### Report contract

`v1.execution_report` takes exactly `{"id":42}`. It reads the private run journal without contacting a provider. It returns `id, enabled, execution_policy, estimator, totals, by_role, by_provider, by_task, reused_tasks, attempts`. When `enabled` is false, display usage as unavailable. A zero total on a legacy run does not establish zero usage.

- Totals include `calls, errors, blocked, input_bytes, serialized_bytes, output_bytes, estimated_input_tokens, estimated_output_tokens, removed_context_bytes`. The estimator rounds UTF-8 bytes divided by four upward per call and direction. Output bytes cover returned text for successful calls. Failed calls contribute no inferred output. Blocked attempts contribute only to `blocked`. For worker calls `removed_context_bytes` counts the reduction in the serialized source snapshot plus any reduction in UTF-8 prompt bytes from W6 history compaction. Empty prompt sections also reduce `input_bytes` and the token estimate, independently of this counter.
- Each recorded `cli_usage` event has `seq, phase, agent` in the report plus `role, provider, model, task_id, turn_id, status, input_bytes, serialized_bytes, output_bytes, removed_context_bytes`. A model is the requested CLI model. Empty means provider default. Status is `response`, `error` or `blocked`. No prompt, source, answer, path or diagnostic body is included.
- The meter records completed invocations of the CLI adapter, including errors, retries and fallbacks. Skipped routes, reused checkpoints, pre-run discovery and calls interrupted before recording have no inferred usage. Task totals include the originating worker turn, its continuation and related consultation calls. Other calls can have null task and turn IDs. Role and provider totals cover all recorded invocations.
- A compacted attempt also has `compaction` with `original_input_bytes`, `original_serialized_bytes`, `omitted_operations` and `omitted_ranges`. Operation numbers start at 1 for the handshake list and count verified operations in this dispatch. Questions are excluded. Each omitted read has `operation`, `offset` and `bytes` for the actual UTF-8 range returned. Multiple reads can overlap. Raw range lengths differ from serialized savings. No path, digest, query or source is stored in this object. It is absent on unchanged attempts and older records.
- For a compacted attempt, subtract `serialized_bytes` from `compaction.original_serialized_bytes` to measure the transport reduction. A blocked attempt keeps diagnostic sizes but contributes only its blocked count to totals. The numbers describe input size. They cannot establish provider billing, cached token counts or remaining quota. Keep the report separate from the latest Lead-only `v1.context_budget`.

## SwiftUI handoff after P15C

Add optional scheduling and context controls to roster review and interactive coordinate starts. Keep the default policy omitted on existing drafts. Render the normalized policy and planned waves before approval. Use actual graph waves after reassignment or replan. Show the depth as a task count. Keep the existing approval and recovery controls.

Read the report on demand. Show the scope of the numbers, estimated input and output, omitted bytes, blocked attempts, reused checkpoints and role, provider and task totals. Distinguish a local input limit from quota or sign-in problems. Offer editing and a fresh reviewed run when the limit is insufficient. Never raise it automatically. Verify legacy capabilities, multiple windows, restart and stale plan refusal with offline doubles.

## Offline checks

Run from `native/` on macOS. The [execution cases](tests/e2e/execution.rs) use isolated CLI doubles. [The thread test](tests/e2e/discovery.rs) also passes a policy from assembly through plan approval.

```sh
cargo test --locked --offline --lib --test e2e -- execution_ thread_links run_budget:: --test-threads=3 --nocapture
```

The split fixture uses three tasks and an extra 4 KiB of source text in one module. In the measured fixture the summed worker input fell from 12,295 to 8,152 bytes, a difference of 4,143 bytes. The test checks the exact delta against the removed byte counter, excluding the independent reviewer whose test evidence can vary in length. This fixture does not estimate savings on real projects.

### Development evidence · 2026-12-15

Formatting and Clippy with warnings denied passed. The offline release suite passed 231 tests including 45 E2E cases. Four opt-in checks were skipped (installed CLI versions and three P16 artifact or restore checks).

The first P15B run overlapped the Rust suite. Its four-second quota fixture reached candidate review with no recorded wait and the Swift wait assertion timed out. Both isolated reruns on the same Core binary matched 10/10 scenarios across 40 passing tests each, including the quota test. No timeout or fixture adjustment was made to obtain those results. This timing sensitivity remains relevant when running the suites concurrently. The contract covers existing client compatibility. The new controls still require desktop implementation and verification.

## Autonomy profiles

The person can choose `strict`, `balanced` or `trusted_local` in the frozen
execution policy. The assembly and plan show the choice. No choice preserves the
existing workflow; a Lead response, worker output or chat message cannot choose
or change it. Clients must negotiate `health.autonomy_capabilities.version == 1`.

Strict enables manual worker recovery and Lead questions. Balanced automatically
selects every routable mandatory review finding, including findings on different
tasks. Suggestions alone and mandatory findings with no valid task are shown to
the person. Core forces the selected targets into correction even if the Lead's
`redo` list omits one; normal dependency invalidation still applies.

Two rounds cover automatic review corrections and failed-test retries together.
After the automatic allowance is used, NEEDS_FIX asks for one final human
correction. An earlier fallback to human correction also consumes that final
human round. No more rounds follow it. Strict and runs without a profile keep
existing correction limits. A configured run budget further bounds automation;
every automatic review correction spends one retry, and an exhausted retry
allowance opens the human gate. No profile creates a budget or a quota wait bound.

Trusted Local requires isolation in the resulting policy. New editing runs get
isolation through normal request expansion. It may accept a structural replan
only when it preserves workers, reviewer, file ownership and approved grants,
does not enlarge the graph's write union, and requires no new run. Other proposals
wait for the person. Core persists its own author and profile before dispatch,
atomically with new task declarations for replans. Human and Core decisions
cannot both consume the same proposal. Automation waits behind pause and never
runs after cancellation or ahead of an undelivered human command.

Design/team, plan, candidate, tools, delivery and paid access still require a
person in every profile. Existing tool permissions remain per invocation.
Following interruption, recovery is explicit and creates a child without a
profile. Strict's raised flags and every other policy restriction stay in that
child. A retry through Start receives only the profile named by the new request.
