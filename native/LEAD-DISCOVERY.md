# Lead Discovery, Design Review and Dynamic Team Assembly

**Rust Core and CLI · codex/lead-design**. This path is opt-in. Existing jobs and desktop New Run remain available. The P15C candidate at `289f5ca` lacks these methods. The [desktop plan](plans/lead/P3-design-team.md) follows the P2 conversation client.

See [thread continuity, routing and worker dialogue](LEAD-CONTINUITY.md) for the extended IPC, opt-in features, CLI examples and follow-up desktop work.

## What happens when

1. Open a project thread with a single CLI Lead. No worker, preset, grant or test is needed. Opening and reading are local. Sending text or typed answers starts one sandboxed provider turn. The Lead may ask another question group.
2. Request a design or write one locally. Review exactly what will be shared. Explicitly approve its digest or reject it. New discussion or a new draft invalidates the previous decision. Approving a design starts no job.
3. Choose a saved CLI preset and a project-relative test. Ask the Lead to recommend a subset of workers or select names explicitly. Inspect the proposed roster and all grants. Only this step needs the pool. A preset can include specialists that the current run will omit.
4. Submit the reviewed preview digest. This creates an interactive coordinate run and starts planning. It can consume Lead quota. The existing run may ask additional P8 questions. Workers still wait for the separate versioned plan approval. Existing task recovery, independent review and delivery controls apply.

### Offline validation

Run from `native/` on macOS with the locked Rust dependencies, Node and Xcode Command Line Tools available.

```sh
cargo test --locked --offline --release --test e2e discovery_ -- --test-threads=2
```

The [tests](tests/e2e/discovery.rs) start disposable services and compile P15 provider doubles in private homes. They exercise actual CLI commands, IPC, simultaneous client submissions, a forced transaction rollback and recovery from interruption. They never use real provider accounts.

### Manual CLI walkthrough

Use an isolated service and a disposable project. The example assumes a saved CLI preset `Product` with a Codex Lead using its default model, at least one edit worker, an independent reviewer, and grants matching `test.js`. Replace thread IDs, versions, keys, names and digests with observed values. Read the thread after each request. Commands below that call the Lead or plan the job require a signed-in CLI and may consume quota. Shell history can retain arguments.

```sh
core=./target/release/omni-core
"$core" discovery-open "$project" codex open-1
"$core" discovery-list "$project"
"$core" discovery-send 1 0 ask-1 "Design a single-use sign-in link."
"$core" discovery-read 1
```

Wait until `pending` is false. When `questions` is present, respond with an array of [P8 answers](P8.md) using the actual IDs in that group. Repeat as needed. An example array is `[{"id":"methods","selected":["email"]}]`. The answer command starts another Lead turn.

```sh
"$core" discovery-answer 1 1 answer-1 answers.json
"$core" discovery-read 1
"$core" design-propose 1 2 propose-1
"$core" discovery-read 1
```

An optional local edit uses `design-edit THREAD VERSION KEY FILE`. The file contains exactly `goal`, `approach` and `acceptance` strings. Example input follows.

```json
{"goal":"Email sign-in","approach":"Use a one-time link","acceptance":"An expired or reused link fails."}
```

This edit creates a new revision without a provider call. A design remains private to the thread until reviewed. Verify it contains no private details before approving. The remaining example assumes no intervening edit.

```sh
"$core" design-decide 1 3 review-1 "$design_digest" approve
"$core" team-propose 1 4 roster-1 Product test.js
"$core" discovery-read 1
```

Use `team-propose 1 4 roster-1 Product test.js Backend Frontend` instead for explicit selection without calling a model. A later selection requires the current version and a fresh key. Inspect `assembly.goal`, `team`, `reason`, `test` and `digest`. Request planning only after this review.

```sh
"$core" design-start-plan 1 5 start-1 "$assembly_digest"
"$core" snapshot "$run_id"
```

Use `discovery-cancel THREAD VERSION` for a pending pre-run turn. After launch, use the normal run controls. Closing a client never authorizes or cancels work.

## Wire contract

Each method below has the `v1.` prefix. Negotiate the exact names from `health.methods`. The common mutation fields `thread` and `version` are integers. `key` is a stable label up to 80 UTF-8 bytes. A user action gets a new key. Preserve the key and complete JSON parameters before sending. Omit unused fields. Unknown fields are refused.

| Method | Parameters | Result and effect |
| --- | --- | --- |
| `discovery_open` | `project, provider, key` and optional `model` | Canonical absolute directory. Provider is `codex`, `claude` or `agy`. Returns `thread, version: 0, replayed`. Key is scoped to the project. |
| `discovery_list` | `project` and optional `before` thread ID, `query` and `archived` | Up to 50 newest matching threads. Each has `thread, version, provider, model, title, archived`. |
| `discovery_read` | `thread` and optional `before, limit` | Latest snapshot and a chronological page strictly before the supplied version, default 10 entries, limit 1–10. Use `next_before` until null. |
| `discovery_send` | Common fields and exactly one of `text` or `answers` | One asynchronous Lead call. Only validated answers can resolve a pending group. Choice order is canonicalized for the journal and prompt. |
| `discovery_cancel` | `thread, version` of a pending turn | Requests cooperative cancellation of that turn. Recheck its state. No new version or automatic retry. |
| `design_propose` | Common fields | Asynchronous Lead design request after a completed exchange and no outstanding question. |
| `design_edit` | Common fields and `design` with the three strings shown above | Synchronous local proposal under the same prerequisites. A new digest requires fresh review. |
| `design_decide` | Common fields and `digest, decision` | Approve or reject the current design with `approve` or `reject`. A rejection clears the active proposal. History retains the prior content. |
| `team_propose` | Common fields and `preset, test` with optional `workers`, `worker_questions` and `execution_policy` | Omitted workers request one Lead recommendation. An explicit nonempty worker array resolves locally. The server retains preset order and drops inactive fallback workers. |
| `design_start_plan` | Common fields and the exact assembly `digest` | Returns the existing start shape `{id, replayed}`. The run and its thread link commit together. A conflicting key or stale preview cannot create a second run. |

Mutations other than start and cancel return `{thread, version, replayed}`. A receipt confirms acceptance. Read the corresponding entry to determine success. Replaying an identical mutation returns its original receipt even when the thread has advanced. Changed input under the same key fails. A stale version or another pending turn prevents new actions.

`discovery_read` returns `thread, project, provider, model, version, pending, has_chat, questions, design, approved, assembly, run_id, entries, next_before, title, archived, origin, runs`. Each entry has `version, op, input, output, state, at, run_id`. A pending version changes state in place. Re-read that version until terminal even when the version number stays unchanged. State is `pending`, `done`, `cancelled`, `failed` or `interrupted`. Failed output contains a safe `reason` such as `auth_required`, `quota` or `invalid_proposal`. A failed answer leaves the outstanding question available. An interrupted turn never resumes automatically.

A completed chat output has `reply` and nullable `questions`. A design has `goal, approach, acceptance, digest`. Assembly has `preset, preset_digest, test, team, reason, goal, digest` and optional `worker_questions` and [`execution_policy`](LEAD-EXECUTION.md) fields. Its team uses existing v1 Agent fields. Its goal is the exact shared goal with design and acceptance sections. A later discussion or design can start another cycle. Historical run links remain in the corresponding start entries. Follow a run by ID using `snapshot`, `conversation`, `agents` and the existing controls.

### Changes during team review

A recommendation takes one Lead turn. Core compares the full saved preset with the one used for that turn before publishing the preview. If they differ, the same version settles as `failed` with `reason: "invalid_proposal"`. The approved design remains available. Both `assembly` and `run_id` are null. Replaying the original request only recovers its receipt.

This reason also covers invalid provider output. Refresh the thread and preset, then let the user select workers locally or explicitly request another recommendation with a fresh key. A later preset change after preview still blocks `design_start_plan` until the reviewed digest matches the current preset. Recheck the actual server state before enabling start.

## Trust boundaries and limits

- SQLite v3 gains the private discovery tables and two additional timeline tables. Older clients may ignore them. Back up existing private state before any upgrade. The thread identity binds the canonical project path and filesystem identity. Private data is plaintext in this directory. Do not include it in analytics or diagnostics.
- Provider and design actions stop at revision 256. Library actions remain available. A turn occupies one of the four service slots through settlement. Health remains available. Startup changes pending steps to interrupted. The provider runs outside the store lock. Restart-required state blocks new provider turns and plan starts. Read and receipt replay remain available.
- Discovery uses the selected prompt-only Lead. It receives the conversation note and the latest successful exchanges within 32 KiB, the current request context and recent linked run facts. There is no automatic file scan, tool use, private note selection or API fallback. User text, designs and reasons are bounded at 8,192 UTF-8 bytes; chat replies retain up to 128 KiB (see K3b at the end). The full shared goal must fit that same bound. Thread text is sent to the configured Lead on provider turns. A generated summary may repeat sensitive content. Review and edit it before sharing.
- Team recommendation receives the reviewed design, test path and configured worker profiles including file paths. It receives no private chat transcript. A model can return only names and a reason. Presets must retain the discovery Lead provider and model. The optional registry checks executable metadata and historical outcomes. Remaining account quota is unknown. Roles, models, skill pins, fallback routes and path grants come from the preset. A changed preset requires another preview. Shared ownership and test language constraints are revalidated.
- Interactive coordination starts with questions enabled and paid API calls, manual recovery, local tools, structural replans and note selection disabled. The chosen preset may include authorized CLI failover. A run gets only the reviewed goal and configured execution inputs. Chat history stays with its own thread. No discovery action itself accepts a candidate, writes project files or publishes anything.

## SwiftUI agent handoff

After P15C, use a separate branch that includes this Rust revision. Add capability-gated adapters in OmniCore. Leave the ordinary New Run route available for legacy services. Offer a single Lead composer before team selection. Render outstanding P8 groups in place. Keep a local draft and one stable request per uncertain submission. Read again after reconnect. Never silently resubmit, change the key or enable stale controls.

Show the exact design revision with edit, reject and approve actions. Show the roster separately, including model defaults, grants, omitted fallback coverage and exact shared goal. Distinguish recommending a team, explicit selection, requesting a plan and approving the run plan. Surface the quota implications before each provider call. Reuse the existing run views and agent cards for linked runs. Preserve historical thread entries and focus. Test two windows, changed presets, concurrent starts, cancellation, lost receipts, rejected sign-in, offline provider doubles, project replacement, VoiceOver and keyboard navigation.

## K1 · Consent-gated project reading

Chat and `design_propose` may ask Core for list, search or file-range outcomes
once the person enables `v1.project_read` for that project identity. Reading is
off by default. **File contents go to the chosen CLI's provider.** The setting
is a human/client action; conversation text, project instructions and Lead replies
cannot grant consent or approve designs, plans or execution. Team recommendation
turns never use the reader. Provider filesystem sandbox and arguments are unchanged.

See [the K1 IPC contract](IPC.md#k1--project-reads-in-discovery) for requests,
limits, reasons, audit fields and replay rules. A message has at most three read
rounds and four CLI calls. Each call retains its own 180-second timeout, so four
calls can take up to 720 seconds plus Core work. Existing capacity, cancellation,
stop refusal and restart interruption cover the whole message. No discovery usage
or cost records are introduced.

Outcomes are JSON-encoded untrusted data. The 48 KiB budget counts file text,
names, search lines and JSON encoding. Files over 1 MiB are refused; smaller files
are screened in full even when only a range is requested. Listing/search are
bounded in traversal as well as output and report truncation. Git failures refuse
reads, including linked worktrees and project subfolders. Global ignore files
are deliberately not read; only project/repository ignore rules apply.

The optional step `reads` array is durable before any text is sent to a later CLI
call. It remains available during pending work and after failure, cancellation or
restart. List records contain `path` (the requested folder), `operation:"list"`,
`bytes:0` and `outcome_bytes` (the serialized outcome byte count), with no entry
counts or returned names. Other read records contain file metadata, screened
search terms and digests, never file text or search excerpts. Replies remain
durable private conversation and may quote source; transient read outcomes are not reused in later messages. Disabling reads
scrubs earlier-round outcomes from every later prompt of that turn. A fresh
message reads current files again if consent is still enabled. Offline doubles
test Core boundaries, not a real provider's response to prompt injection.

## K3a live replies and failure details

The memory-only [preview method](IPC.md#k3a-discovery-previews) exposes pending
chat reply text and available reasoning summaries. Claude discovery uses a
separate owner mode with stream-json, partial messages, and
`--settings {"showThinkingSummaries":true}`. Codex and AGY keep their arguments.
Codex has reasoning paragraphs but no partial reply text. Repeated discovery
text deltas are ordinary content, including identical spaces or newlines.
AGY deltas are joined per step index; a DONE delta beginning with that step's
entire prefix contributes only its new suffix.

The incremental JSON decoder handles UTF-8, escapes and surrogate pairs across
pieces. It ignores nested reply keys and questions. A top-level `read` changes the
state to `reading`; the next K1 call increments generation and clears both fields.
Consent, read prompts, the four-call limit and successful saved outputs remain
unchanged. Design/team calls can show thinking, but never their JSON as text.

A Claude `assistant` frame containing a `tool_use` item fails the discovery turn,
even if a later result claims success. Such frames are retained for validation;
no tool is executed. Malformed preview frames disable only the preview. Final
validation remains authoritative. Discovery does not stop a CLI at its result
frame: it waits for process exit before saving the step.

Claude partial stream_event records and AGY ACTIVE agent-response updates are
observed but not retained. Retained stdout remains limited to 2 MiB; discovery
observed stdout is capped at 32 MiB. Unknown and tool records still count toward
the retained limit. Output-limit failure uses the existing refused path and the
provider owner terminates its process group. Exit byte evidence describes
retained output, not discarded envelope overhead.

The preview registry and each entry have locks separate from State. A callback
locks only its entry. No state lock is ever acquired while a preview lock is held.
Turn leases remove and clear entries after settlement, failed spawn, unwind and
exhausted store retries. Cancel removes content immediately; shutdown clears all
entries for that service. Late output cannot revive a cancelled generation.

Offline checks include `cargo test --lib k3a_`, argument goldens and the dedicated
`tests/k3_live_replies.rs` executable. The latter includes four-conversation load
and three-conversation load with cancellation of a real active run on the double.
Run e2e outside environments blocking Unix sockets or nested sandbox-exec:

```sh
cargo test --locked --offline --test k3_live_replies -- --test-threads=1
```

No live CLI/account qualification is implied by these doubles.

### Open credential candidates and strict retained records

The 64-character suffix is supplemented by open grammar candidates for
assignments/passwords, bearer/prefix tokens, URL authorities and JWTs. A safe
closure or disqualifying character releases a candidate immediately; ordinary
keywords, Vietnamese prose and colons do not pin the rest of the response.
Text and thinking have streaming-progress and credential-fragment regressions.
The e2e progress check requires the partial reply to reach its held suffix before
the CLI's final frame, not merely display its first words.

Malformed preview decoding disables only preview. Codex and AGY final parsing
still receives retained output unchanged: a malformed retained line, including
an unfinished record at EOF, fails the turn exactly as before. Capture passes a
synthetic newline only to the preview callback at EOF so it can inspect its last
buffered line. No newline is appended to retained output, and no malformed
retained data is filtered out. Recognized complete partial records can still be
discarded under the discovery retention policy.

The preview registry is an Arc<Mutex<...>> field of Service. Each turn lease owns
an Arc of that map, independently of State and the lifetime of the Service value;
there is no global registry or address-derived key.

## Chat or team in one conversation, K3b

The wire contract is in [IPC.md](IPC.md#conversation-options).

- **Direct chat** answers plainly and never starts a team or edits a file. An unused draft survives it without its approval.
- **Change of CLI:** each step records who wrote it. The thread adopts a new CLI only after a turn that succeeds. Core never falls back to another CLI by itself.
- **Long replies** are kept up to 128 KiB, and marked when cut, recovered from a broken envelope or partly hidden.
- **Hand-over** can start from one message, with no chat before it. The team may be led by the conversation's CLI for that run. The saved team stays as it is.
- **Context** is the note plus the latest exchanges within 32 KiB. The CLI can read an older reply of the same thread again.
- **Reading consent** covers any CLI in a project, or every project. An answer from before K3b covers only the CLIs that had already worked there.
