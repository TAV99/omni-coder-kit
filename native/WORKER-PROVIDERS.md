# W5 · Worker operations over native CLIs

[Implementation plan](plans/workers/W5-providers.md) · [W4 isolation](WORKER-ISOLATION.md) · [Example policy](examples/coordinate/worker-tools.json)

## Rollout and capability matrix

The offline tests cover the three transports below with local CLI doubles on macOS. Each double reports `offline 1.0`. No signed-in CLI release has been qualified. The example pins fixture versions. It does **not** force offline mode. Fresh runs check editors before the planning turn. Earlier discovery turns can call the Lead before a team is selected. Run the offline tests in a private fixture home using the command below. Live qualification requires separate authorization and can spend quota.

| CLI and tested version | Existing invocation and provider restrictions | Required response |
| --- | --- | --- |
| Codex, `offline 1.0` | `exec --json`, ephemeral, read-only sandbox, ignores user config, disables web search, shell, unified exec, apps, plugins, hooks and multi-agent | One completed agent message followed by turn completion |
| Claude, `offline 1.0` | Print JSON, restricted safe mode, empty tools, strict MCP config, no permission prompts or session persistence | One JSON result with `is_error` false and string result |
| agy, `offline 1.0` | New project, stream JSON, no slash commands. Strict settings deny command, file, URL and MCP tools. Only the provider scratch directory is added | One successful result event with string response, no tool step |

All rows use the existing provider owner and sandbox. Core supplies fixed arguments and uses stdin for text. The provider runs in its own disposable directory. The provider's account state and network access for model inference retain their existing boundaries. A worker cannot ask Core to fetch URLs, launch commands, use external adapters or access another task's files. The tests exercise refused network **operations** with doubles whose imports exclude networking. The sandbox does not guarantee that a real provider binary cannot use the network.

## Explicit policy

Before sending `execution_policy.worker_tools`, [check the worker features and exact version pins](WORKER-IPC.md). Existing method names alone cannot identify this extension. Use an interactive coordinated CLI job with `workspace` set to `isolated` and `worker_context` set to `task`. Check the policy and team at review before approving. Read-only analyses retain the existing snapshot path. Omit the field to let Core check and pin editing CLIs automatically. A CLI that fails the checks cannot silently switch to another transport or receive a full snapshot. A new reviewed job can omit this policy.

* `versions` maps one or more approved CLI names to exact version strings of 1–64 bytes. Include replacements that may run an editing task. Explicit pins must match the preflight versions. Core rejects known signed-out editors and known incompatible versions. An unknown sign-in state remains inconclusive. Core checks the complete trimmed stdout of a sandboxed four-second `--version` probe before each worker call. A pin establishes a version match, not binary authenticity. Use trusted local installations.
* `max_calls` is 2–8 model calls per editing dispatch, including the initial handshake, subsequent operations, any clarification and the final answer. A replacement or quota retry starts a fresh dispatch under the same policy. Existing recovery limits still apply. A restored checkpoint needs no provider call.
* `timeout_seconds` is 1–180 per model call. The existing provider timeout can end a call earlier. Pause waits at call boundaries. Cancellation or timeout releases the owner pipe and the owner terminates the provider process group. The W4 cleanup rules still apply.
* `max_worker_bytes` checks the complete prompt and CLI serialization for every call, up to 256 KiB. The execution report records model attempts and blocked prompts. Version probes are local checks and do not count as model calls. Worker tool history stays in memory. Normal task results, questions, receipts and usage retain their existing storage rules.

## Protocol

1. Core requests exactly `{"op":"list"}` without sending task data. The reply has to pass the transport and strict JSON checks. This handshake consumes one model call.
2. Core supplies the task, scoped non-source inputs, instructions, an opaque snapshot identifier and the [W1 manifest](WORKER-PREVIEW.md). Subsequent prompts include the operation history and bounded replies. The editing worker receives source through operations. Core keeps the private workspace path.
3. Each reply contains one strict JSON object. Use `read` with the snapshot, path, original UTF-8 byte offset and 1–16,384 bytes. Use `search`, `symbol` or `references` with the snapshot, query and optional limit or cursor. W2 checks paths and search results against the frozen text. If worker questions are enabled the existing broker handles one clarification without resetting this budget.
4. Finish with a single patch using the supplied snapshot identifier. Original byte offsets, nonempty exact anchors, ordering and coverage follow [W3](WORKER-PREVIEW.md#checked-edits). Only declared new files can appear in `creates`. Every target must be covered exactly once in the reconstructed file set. For creation-only tasks send an empty edits array.

```json
{
  "op": "patch",
  "snapshot": "<current snapshot>",
  "summary": "Implemented the agreed return value",
  "edits": [{"path": "a.js", "offset": 0, "old": "// TODO", "new": "module.exports=1;"}],
  "creates": []
}
```

Core validates the full proposal before W4 import. Merged tests, independent review and the final human decision still apply. A policy or operation refusal stops automatic reassignment. Transport failures use existing recovery. A replacement receives only the original task grant and starts with a new handshake. An expired sign-in stops the run. A known reset can use the approved quota wait policy.

The default coordinated editor source limit remains 32 KiB. [W6 adaptive context](LEAD-EXECUTION.md#w6-adaptive-worker-context) can replace older results with snapshot-bound requests when the next call would exceed budget. Opt into [W7 private artifacts](WORKER-ARTIFACTS.md) on a compatible build to process larger editor grants. W5 on its own retains full-file checkpoints. The W7 resolver can make a separate dispatch for overlapping changes under the same per-dispatch limits.

## Offline verification

From `native/` run the real service against disposable providers.

```sh
cargo test --locked --offline --lib worker_providers
cargo test --locked --offline --test e2e worker_providers
```

Expect two unit tests and six E2E tests on macOS. The E2E target is platform gated. Zero selected tests do not qualify a build. Only run the offline fixtures through the test harness. Never point a running desktop client at their data directories.
