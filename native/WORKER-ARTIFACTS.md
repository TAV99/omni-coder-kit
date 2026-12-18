# W7 · Private worker artifacts and shared edits

## Opt in

Use the [fixture policy](examples/coordinate/worker-artifacts.json) only in an interactive, coordinated CLI job on a known W7 Core with a separate private home. The version pins belong to offline doubles. The plan gate carries `execution_policy.worker_artifacts`. Enabling it requires [worker tools](WORKER-PROVIDERS.md), an isolated workspace and task context. Omission and false keep the older job format. Desktop clients must [negotiate the worker_artifacts feature](WORKER-IPC.md) before sending true.

| Scope | Limit when enabled |
| --- | --- |
| Existing editor grants | 4 MiB per UTF-8 file, 16 MiB across editors. A shared input counts once per editor. |
| Final merged output | 4 MiB per file, 16 MiB over distinct paths |
| Edits | Up to 128 anchored replacements per patch application, including a combined patch |
| Event message | 64 KiB, including any receipt and task metadata |
| Graph review evidence | 192 KiB. If the complete edits cannot fit, review stops. |
| Single IPC response | 4 MiB including JSON encoding and newline. A large diff or export can still exceed this. |

The default editor source budget stays at 32 KiB per editor. W7 leaves the limits for other roles, tests, provider calls, [worker context](LEAD-EXECUTION.md#w6-adaptive-worker-context) and replies in place. The larger source budget lives inside Core. Providers still receive bounded operations. Creations must fit a patch reply and the review evidence in full.

## Merge and review

Core checks the original byte offsets and exact old strings against the frozen task grants. It replays patches and verifies reconstructed bytes before importing each isolated result, including a reused result. Synthetic Git verification compares the checked file's blob ID with the tree entry without streaming the file through process output.

For a shared file, Core orders both submissions by original UTF-8 byte offset and collapses identical edits. Disjoint edits can affect the same line. Overlapping replacements emit `conflict_detected` and require a separate dispatch to the approved executor with the two patches and one shared file. This dispatch has its own handshake and the same call and timeout limits. It can consume additional calls. Core rejects edits outside the union of submitted ranges, lost independent edits and a result identical to either original version with `worker_tool_denied`. A reviewer still needs to judge whether both intents survived.

Core reconstructs the final files before testing. Review includes both shared inputs, task summaries, a digest of the ordered merged file map, old and new file hashes, final anchored edits and full creations. Unchanged spans stay private. The reviewer also receives the test evidence and candidate digest. Core requires independent approval and a human decision on the current digest. Delivery checks the project base again. Recovered runs must repeat the plan gate, tests, review and human decision.

## Storage and recovery

The private Core database stores the full task checkpoint and each proposal as UTF-8 JSON in a BLOB. An event and its payload commit together in the existing SQLite transaction. A `task_completed` header keeps the task summary, file digests and applicable workspace proof. Both that header and the `proposal` header contain an `artifact` object with `sha256` and `bytes`. The run handoff shows proposal receipts. There is no artifact path or public BLOB method.

The binding covers a version tag, event sequence, run, phase, actor, kind and complete header. Load checks that binding, length and payload hash. The checkpoint key and workspace evidence cover the frozen input, team, task grants, executor, dependencies, submission and attempt. These checks detect damaged or misplaced data. They do not protect against an attacker rewriting the entire database.

Normal replay and delivery fail on invalid required receipts. During recovery, a missing payload or invalid checksum makes that task and its transitive dependents ineligible for reuse. Valid independent tasks remain eligible. Core validates the checkpoint key again at dispatch. A malformed journal can still block recovery. Replaying a large run reads private bodies and may cost extra time and memory.

## Retention and rollback

- Startup adds `worker_artifacts` to the v3 schema without changing the journal version. Each row uses the owning event sequence as a foreign key with cascading deletion. Startup removes orphan rows only.
- Referenced bodies live as long as their events, including failed, cancelled and rejected runs. There is no timed purge, encryption or secure erase here. Treat the database, WAL and backups as private source data.
- Before testing, stop the service and preserve a consistent copy of its private home including SQLite sidecars. Use a dedicated home for W7. To roll back, stop W7 and point the older build at the pre-W7 copy. Older strict decoders may reject opted-in jobs. Never drop a table with referenced bodies. The migration test removes only an empty table from a disposable legacy database.

## Verification

From `native/` on macOS run `cargo test --locked --offline --test e2e worker_merge`. Expect seven selected cases. See the [W7 record](plans/workers/W7-merge.md) for the offline scenarios. The [W8 acceptance report](plans/workers/ACCEPTANCE.md) records large-file measurements, recovery and the exported project trial. Desktop and live provider checks remain separate.
