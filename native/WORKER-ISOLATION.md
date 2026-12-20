# W4 · Isolated execution workspaces

The [W4 plan](plans/workers/W4-isolation.md) extends [task worktrees](LEAD-WORKTREES.md) and the [W3 patch engine](WORKER-PREVIEW.md#checked-edits). This mode prepares a private directory for each editing task **before** dispatch. Core processes the worker's response as data. The provider still receives a scoped prompt and has no new filesystem or shell permissions.

## New runs

A Core advertising [isolated_default](WORKER-IPC.md) uses W4–W7 for fresh `develop` and `coordinate` jobs. No policy file is needed. Core checks the submitted mode and grants first, including the restriction on shared paths in `develop`. It then builds an interactive coordinated run. The user reviews the task graph, exact CLI pins and limits before any editor runs. No worker can change the source repository.

The following table explains older saved policies and diagnostic behavior. Start a separate test daemon with `OMNI_LEGACY_WORKERS=1` only to reproduce the previous protocol. It does not advertise `isolated_default`. SwiftUI requires the feature when creating an editing run.

| Reviewed workspace | Timing | Input and evidence |
| --- | --- | --- |
| Omitted or `snapshot` | Existing snapshot flow | No task Git evidence |
| `git_worktree` | After a valid response | Disposable synthetic Git history and per-task diff |
| `isolated` | Before the editing turn, including a restored submission | Exact task paths, private source view, separate synthetic Git checkout, verified import and run-bound evidence |

Use `"worker_context":"task"` with `"workspace":"isolated"`. Full or omitted context is rejected for this mode. The existing policy requires interactive coordinated CLI jobs. Direct starts and Lead assembly previews share validation. Check the policy in the plan gate before approving. Read-only tasks keep the existing read scope and skip staging.

To run only the offline doubles from `native/`:

```sh
cargo test --locked --offline --release --test e2e worker_isolation -- --test-threads=1
```

For a separately authorized signed-in run use the following form from `native/` with your own disposable project, CLI team preset and test. This can spend quota.

```sh
omni-core interactive --execution-policy examples/coordinate/isolated.json coordinate "$project" "$key" "$goal" "$preset" "$test"
omni-core task-workspaces "$id"
omni-core task-diff "$id" "$seq" "$path"
```

For the default [W5 worker protocol](WORKER-PROVIDERS.md), Core mediates requests for source and accepts only a final checked patch with any declared creations. The following W4 response formats apply when `worker_tools` is omitted.

## Data flow and verification

1. Core derives paths from the approved task's write set using the frozen owner inputs, including on reassignment. The provider cannot supply a new project path or permissions. Existing files and declared creates must partition that set exactly. The private directory contains the existing files and their parent directories. New destinations start absent. Skills, instructions, tests outside the grant, other workers' sources and the user's Git metadata stay outside it.
2. Core creates a separate synthetic base and detached verification checkout with the system Git and the existing clean configuration. There is no linked worktree in the original repository. The source directory has no Git control files. The provider receives neither temporary path.
3. Workers can still return full files. For existing destinations they can return W3 replacements in an object with `summary` and `edits`. Each edit has `path, offset, old, new`. Offsets count UTF-8 bytes in the original frozen source. Exact nonempty anchors, ordered disjoint edits and complete write coverage are mandatory. Use full files for any creation. Core rejects duplicate JSON keys and checks the reconstructed output against the same task contract as full-file replies.
4. Before import Core checks the entire view against the frozen bytes. After writing the validated candidate Core checks it again against the exact outputs. Unexpected files, hidden entries, empty extra directories, missing paths, links, modified base bytes, executable bits and mode changes fail closed. Directory mode is 0700 and file mode is 0600. Core verifies staged Git blobs and the changed path set before publication. Workspace verification failures use `workspace_failed` and block automatic reassignment. Invalid model replies retain the existing worker failure handling.
5. The optional `isolation_digest` in each isolated task proof binds the run, workspace attempt, owner, task, write set, executor, provider, model and checkpoint key. That key also covers the session base, team, goal, task, inputs and dependencies. The existing workspace digest covers the new field and Git evidence. Journal replay recomputes the binding for the current run. A copied completion from another run fails verification. These local consistency checks cannot authenticate a fully rewritten journal.
6. Recovery requires a fresh plan decision. A reusable checkpoint materializes a fresh private view, acquires new evidence for the child and incurs no extra worker call. Merged tests, independent review and the final human decision still use the existing pipeline.

## Lifetime and limits

W4 uses the macOS CLI sandbox, Unix file identity and permissions, and `/usr/bin/git`. Unsupported provider sandboxes cannot run this flow. The serving Core keeps private views and task worktrees in `scratch/` under its state directory (mode 0700), which the provider sandbox denies. Outside `serve` the system temporary directory is used. A Core-owned view can remain open during a human question. Core pins directory identity with a live file descriptor, checks the device and inode before reuse or removal and skips cleanup if the path has been replaced. Owner-only permissions do not protect against an arbitrary process with the same OS account. Never allow a worker to execute arbitrary commands against this view.

Successful imports close their temporary directories before merge. Cancellation and ordinary errors drop the owned directories. A hard kill, failed cleanup or renamed directory can leave private source data in `scratch/`. Core never resumes from it. The next `serve` takes the state directory lock, which proves the previous Core has stopped, and then deletes `scratch/` before it accepts connections. It refuses to start if `scratch/` is a link. Core never sweeps the system temporary directory. Treat residue as sensitive until that restart. The tests confine such cases to disposable fixture roots.

The legacy coordinated path still reads the legacy 32 KiB editor source budget and reconstructs full file outputs for checkpoint, review and delivery. [Preview](WORKER-PREVIEW.md) has separate large-file limits. W4 supplies isolation and checked edits. [W5](plans/workers/W5-providers.md) owns native provider operations, [W6](plans/workers/W6-context.md) owns context selection, and [W7](plans/workers/W7-merge.md) owns large artifacts and durable merge evidence.
