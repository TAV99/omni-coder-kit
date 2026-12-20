# Worker fields on protocol v1

I2 covers the Rust side of desktop integration. [I3](plans/workers/I3-desktop.md) covers the Swift client. The additive fields use the existing socket and journal. They grant no access to files, shell commands, paid routes or accounts. [W8](plans/workers/ACCEPTANCE.md) is an offline acceptance suite.

## A2 defaults

On a normal connection, require `isolated_default` and all W4, W5 and W7 methods and features for new development or coordination. SwiftUI sends no policy unless the user customizes scheduling. The service validates the original grants and mode, checks editor CLI versions and the selected team’s sign-in outside the service lock, and freezes an interactive coordinated job. Missing or ineligible versions, known signed-out states and mismatched explicit pins block creation. A status command with an unknown result cannot establish sign-in. Automatic pins use four calls per dispatch and sixty seconds per call. Any explicit call and timeout limits survive normalization. W4 task context, isolation and W7 artifacts are always on for fresh editing runs.

An explicit team selection or a routing rule checks the selected team, including the Lead and Reviewer. Only editors require eligible worker versions. A Lead selecting a subset can choose any editor in the preset, so Core checks the pool before the Lead turn. The assembly digest binds the resolved policy. A duplicate request key checks the original request digest and returns the same run without probing again. Recovery retains the frozen policy. For historical fixtures only, a daemon started with `OMNI_LEGACY_WORKERS=1` omits the default feature and retains the opt-in semantics in the table below.

## Connection and review

1. Negotiate `protocol == 1` and the required names in `v1.health.methods` for each connection. Read [worker_capabilities](examples/coordinate/worker-capabilities.json) from the same result. The fixture contains just that object. Its integer `version` is independent of the package version and protocol major. Health performs no provider probe.
2. Require capability version 1 and the applicable features and bounds below before creating an extended policy. Treat feature and provider arrays as sets. Ignore unfamiliar entries. Omitted, malformed or unsupported metadata disables the affected new writes. Earlier builds may implement some operations without advertising them. Keep their existing scheduling and Git worktree paths available under their original method checks.
3. Decode stored policies independently of current write support. Preserve known settings through plan review and recovery. If a client cannot represent or safely submit a setting, explain why and prevent approval or replay that would change it. Never silently convert an unknown workspace to snapshot. Discard stale support on reconnect. A retry reuses the same key and request. An edited request needs a new review and key.
4. Send only the approved `execution_policy` on `v1.start`, `v1.team_route` and `v1.team_propose` for interactive coordinated CLI jobs. Omit it when scheduling is off. Never echo the capability object. Verify the returned assembly. `v1.design_start_plan` binds its reviewed digest. The run still has a separate plan gate. Core enforces all policy constraints, task grants and decisions.

| Extension | Required for new submissions | Evidence |
| --- | --- | --- |
| [Existing scheduling](examples/coordinate/execution-policy.json) | `v1.execution_report`. For `git_worktree` also require `v1.task_workspaces` and `v1.task_diff`. | Run, gate, graph and report carry the normalized policy. |
| [W4](examples/coordinate/isolated.json) | All three methods above, feature `isolated_workspace`, explicit `workspace: "isolated"` and `worker_context: "task"`. | Per-task workspace proofs can carry `isolation_digest`. Request a diff by id, seq and path only on demand. |
| [W5](examples/coordinate/worker-tools.json) | W4 plus `worker_tools`, `v1.probe` and approved version pins. | Show the exact CLI versions, call limit per dispatch and timeout per call. A replacement makes a new handshake. |
| [W6](LEAD-EXECUTION.md#w6-adaptive-worker-context) | `context_compaction` describes automatic behavior. There is no request flag. | Optional `attempts[].compaction` on the execution report. |
| [W7](examples/coordinate/worker-artifacts.json) | W5 plus `worker_artifacts` and explicit consent to `worker_artifacts: true`. Omitted or false keeps inline checkpoints. | [Private receipts and review limits](WORKER-ARTIFACTS.md). Preserve a pre-W7 home for rollback. |

## Exact pins

On an explicit version check, `v1.probe` returns rows with `provider`, `version`, `available`, `detail` and the new boolean `worker_pin_eligible`. Require a listed provider and both booleans true. Missing eligibility is false. The displayed version can be shortened or come from multi-line output. Only an eligible value reproduces the complete trimmed version accepted as a pin. Preserve the exact string, including case and interior spaces. Check UTF-8 bytes. Do not infer eligibility from `v1.providers`, a model name or a saved profile.

The `worker_tools.versions` map needs at least one approved CLI. Cover every selected editor and potential replacement. Core rechecks the actual CLI before each worker call. A match establishes neither sign-in nor available quota. The example versions belong to offline doubles. The policy alone cannot force offline execution.

## Limits and evidence

- `limits` uses inclusive counts, seconds and UTF-8 bytes. Use `min_calls` through `max_calls` (2–8), `min_timeout_seconds` through `max_timeout_seconds` (1–180), and 1 through `max_version_bytes` (64). `max_worker_bytes` on the policy must fit the advertised range (1,024–262,144). W5 measures both prompt and serialized input.
- The default coordinated editor source budget is 32 KiB per editor. With W7, existing grants allow 4 MiB per file and 16 MiB total, counting shared inputs once per editor. Final outputs count distinct paths. Events still have a 64 KiB message limit, review evidence 192 KiB and a single encoded RPC reply 4 MiB. A diff can fail even when a file was accepted. Keep the file counts visible.
- Compaction records `original_input_bytes`, `original_serialized_bytes`, `omitted_operations` (one-based ordinals) and `omitted_ranges` (operation, offset, bytes). Totals already include removed bytes. Do not add them twice. Token counts are estimates.
- W7 `task_completed` and `proposal` messages can contain `artifact.sha256` and `artifact.bytes`. Treat these as receipts. The UI uses the existing task and merged-review methods. Private bodies stay in Core. Keep source out of logs. See [IPC](IPC.md) for event shapes and [W5](WORKER-PROVIDERS.md) for refusal reasons.

## Offline regression

The [plan snapshot](examples/coordinate/worker-snapshot.json) is a sanitized `v1.snapshot` result from an offline job. Its `run` member is also a standalone `v1.run` result. The Rust [contract tests](tests/e2e/worker_contract.rs) exercise the four policies above, compare the snapshot after normalizing the project, start time and event cursor, reject invalid requests and recheck persisted policies after a service restart. Run from the repository root.

```sh
(cd native && cargo test --locked --offline --release worker_contract -- --test-threads=1)
bash native/test-swift-contract.sh --require-p4 apps/macos/OmniKit
```

[Execution samples](examples/coordinate/worker-evidence.json) collect results from separate offline calls. Use `probe` as the result of `v1.probe`, `compacted_attempt` as one row from the W6 usage report, `task_workspaces` as the complete W7 workspace response and `events` as two selected W7 event rows. The W6 case uses the two-page input from [worker_budget](tests/e2e/worker_budget.rs) with W7 enabled. The W7 case uses two existing files over 200 KiB from [worker_merge](tests/e2e/worker_merge.rs). Both finished at `awaiting_human`. The event messages remain encoded strings on the wire. The sample wrapper is test data only.

The second command checks the established desktop suites. I3 must add direct coverage of these new fields. The older desktop client rejects the isolated enum even with a healthy connection.
