# F · Isolated task worktrees

**Development branch `codex/lead-design`, 2026-12-15.** This is an optional extension of the [execution policy](LEAD-EXECUTION.md). Check `health.methods` for both `v1.task_workspaces` and `v1.task_diff` before enabling it. Older clients and stored jobs retain the snapshot behavior. No database migration is required.

For [W4 isolated execution](WORKER-ISOLATION.md) use a W4-capable build and the separate `isolated` policy. The lifecycle below describes `git_worktree`.

## Enable on an interactive CLI coordination run

Set `"workspace": "git_worktree"` inside the reviewed `execution_policy`. The same policy travels through `v1.start` or the Lead assembly preview, plan approval, replans and child recovery. The default `snapshot` is omitted from serialized policies to preserve existing digests. Unknown modes fail validation. A policy also opts into the scheduling defaults in [D](LEAD-EXECUTION.md#d--scheduling).

```sh
omni-core interactive --execution-policy examples/coordinate/worktrees.json coordinate /absolute/project KEY "Goal" Team test.js
omni-core task-workspaces ID
omni-core task-diff ID SEQ a.js
```

`SEQ` is a completion sequence from the same run. Use a path from that exact entry. No project Git repository is required.

## Isolation boundary

1. Each worker receives its usual frozen prompt. Existing scope, context budgets and CLI restrictions still apply. The worker returns complete file contents as JSON. Read-only tasks skip Git entirely.
2. After validating the submission, Core seeds a private temporary Git repository from only the task's authorized write targets. Declared new files start absent. A synthetic parent records the base. A detached worktree stages the proposal. The process uses the system Git executable with a cleared environment, no inherited templates, hooks, user configuration or transports. Core never invokes Git in the user's checkout, registers a linked worktree there or passes the temporary path to a provider.
3. Core checks the original bytes, proposed bytes and exact changed path set. It records Git tree identifiers, SHA-256 file hashes and line counts. A restored checkpoint goes through the same staging step without another worker call. Temporary data is removed before merge. Ordinary error and cancellation paths drop the directory. A hard process kill during staging can leave a private `omni-` directory in the system temporary area. Recovery reconstructs the workspace from validated inputs and never trusts leftover directories.
4. The existing merge handles shared paths. The task diff shows the worker submission **before** conflict resolution. Only the merged candidate goes through build, tests, review and human delivery approval. Git objects from the scratch repository are disposable and cannot be used for delivery.

If local staging fails, Core records `workspace_failed` and stops automatic reassignment. Check system Git and temporary storage before retrying. Earlier completed tasks remain eligible for normal recovery. No stderr, source paths outside the task grant or temporary paths are included in this error.

## Read contract and desktop handoff

- `v1.task_workspaces` takes `{id}`. The response has `id`, `enabled` and `items` ordered by completion sequence. Each item contains `seq`, `phase`, `task_id`, `executor`, `reused`, `base_tree`, `result_tree` and `files`. Each file has `path`, `kind` (`created`, `modified` or `unchanged`), `before` (SHA-256 or `absent`), `after` (SHA-256), `additions` and `deletions`. A snapshot-mode graph returns `enabled: false` and an empty list. Failed attempts have no completed workspace. Use the graph for their reasons.
- `v1.task_diff` takes `{id, seq, path}`. It returns `id`, `seq`, `task_id`, `path` and a unified `diff`. This response can contain source. A different base, occupied create destination, invalid path, mismatched run or missing completion fails closed. Unchanged files have an empty patch.
- Replay checks presence, integrity digest, reuse state and output hashes against the recorded checkpoint. These checks detect inconsistent local records. They do not authenticate a journal rewritten by someone with full database access.

For SwiftUI, offer the mode alongside the scheduler settings, show the reviewed selection and group completed attempts under the worker card. Load file statistics first. Request source only after an explicit file selection. Label the view as the task proposal. Keep final review and delivery controls attached to the merged candidate. If the base changed, show that the diff is unavailable and retain the original statistics. Avoid logging or caching patch text.

## Offline verification

Run from the native directory on macOS with the offline dependencies available.

```sh
cargo test --locked --offline --lib --test e2e -- worktree thread_links_runs execution_enforces terminal_codes
cargo test --locked --release --offline -- --test-threads=3
bash test-swift-contract.sh ../apps/macos/OmniKit
```

On 2026-12-15, the release suite passed 237 tests including 47 end-to-end tests. Four opt-in environment and release checks were ignored. The existing P15B runner matched 10/10 scenarios across 40 passing tests. Rust exercises the new workspace methods through the CLI and socket. P15B verifies compatibility with the existing client. Desktop controls and live testing are separate work.
