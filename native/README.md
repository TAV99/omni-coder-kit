# Omni Native Core

Continuing development? Start with the [Native Core handoff](HANDOFF.md) for the current scope, evidence and open work. Read the [architecture](ARCHITECTURE.md) for system boundaries and the [roadmap](ROADMAP.md#remaining-sequence-after-p15b) for the P8–P16 implementation plans.

This directory contains a standalone Rust service and terminal client for macOS. The [SwiftUI client](DESKTOP.md) connects through [local IPC](IPC.md). The existing Omni Node CLI is unchanged.

[W4 isolation](WORKER-ISOLATION.md) prepares an editing task's private view and synthetic Git base before dispatch. Fresh development and coordination runs use this path and checked patches by default. See [Phase A](PHASE-A.md) for compatibility and verification.

[Worker preview](WORKER-PREVIEW.md) is an offline CLI for bounded source reads, navigation and checked patches on large files. It takes explicit path grants and leaves the project unchanged. See the [W0–W8 plans](ROADMAP.md#worker-workspaces-w0w8) for the separate integration steps.

[P15A and P15B](P15.md) passed on the release Core and Swift adapter. See [P15C desktop evidence](P15C.md) and the [SwiftUI handoff](SWIFTUI-INTEGRATION.md). The [P16 Core rehearsal](P16.md) covers the prior binary. See the [operator guide](RELEASE.md) for release checks and rollback and the [support guide](SUPPORT.md) for the offline soak and filtered diagnostics.

[P14 Project memory](P14.md) adds reviewed project notes, explicit Lead selections, summary drafts and prompt budgets. **Before starting this release on an existing store**, follow the [SQLite v3 backup and restore instructions](P14.md#upgrade-and-restore). The upgrade runs at daemon startup.

[P13 Advanced Dynamic Replanning](P13.md) lets an interactive Lead propose splits, merges and replacements of unfinished tasks. Inspect each graph diff and approve or reject it from the CLI.

[P12 Local tools](P12.md) adds opt-in, one-call approval for read-only MCP stdio and JSON plugins. The macOS CLI runs pinned adapters in a dedicated sandbox. Project discovery stays passive.

[P11 Quota waits](P11.md) adds quota and quota-policy for run-scoped, opt-in retry against verified reset times. No deadline is inferred from text or version probes.

[P10 Live replies and steering](P10.md) adds reply-preview, steer and decide-steering. Read partial Lead text when supported and explicitly review changes to unstarted task instructions.

[P9 Subagent cards](P9.md) adds agents ID for delegated work, attempts and route observations without raw source.

[P8 Interactive Questions](P8.md) adds the opt-in --questions modifier, typed Lead clarification gates and durable answer receipts.

## Try a local rehearsal

Use a Mac with the Xcode Command Line Tools, a recent stable Rust toolchain, Node and npm. Run from the repository root. The rehearsal reads selected context locally, simulates model turns and saves activity in a fresh private directory. The default team selects no project files.

```sh
cd native
source "$HOME/.cargo/env"
bash setup.sh
cargo build --release --locked
core=./target/release/omni-core
work=$(mktemp -d /private/tmp/omni-demo.XXXXXX)
export OMNI_NATIVE_HOME="$work/state"
"$core" up
"$core" template > "$work/team.json"
"$core" save Product "$work/team.json"
"$core" rehearse "$PWD" demo-1 "Review a login flow" Product
"$core" watch 1
"$core" run 1
"$core" stop
```

The first ID in a fresh directory is 1. On subsequent runs use the ID returned by the command. A successful rehearsal ends at `awaiting_human`. It proves the coordination path only. It provides no model opinion or evidence that project tests passed.

For normal use, unset `OMNI_NATIVE_HOME` before starting Core to use `~/.omni-native`. An override must be an absolute path with an existing parent. Keep it short for the Unix socket. Core creates a private directory with mode 0700. It stores presets, run snapshots, goals, event messages and results locally in plaintext SQLite. Keep the directory outside the source tree. Only trusted processes should run under the same account.

A separate [live CLI example](examples/cli-sdlc/README.md) includes the tested Gemini 4 Hydrogen preset and a recorded activity trace. Running it consumes CLI subscription quota.

See [P2 CLI commands](P2.md) for the project extension inventory, per-agent skill pinning and reviewed patch export.

For an already selected candidate, see [P3 local Git and drafts](P3.md). Inspect with `git-status ID` and preview PR and release text with `ship-draft ID DIGEST`. Only a person in a terminal can authorize a new local branch and commit. This leaves the current checkout and staging untouched.

[P4 GitHub drafts](P4.md) adds local receipt inspection with `github-status ID`. The separate `github-check` and `github-draft` terminal commands contact GitHub. The latter requires human confirmation for each draft and existing matching remote refs. No push, merge or release publication is performed.

[P7 AI Lead conversations](P7.md) adds `chat ID KEY TEXT` and `conversation ID` for interactive runs. Ask follow-ups, reconnect to saved history and retry a lost acknowledgment using the same key. Use explicit plan commands to authorize changes.

[P6 crash recovery](P6.md) adds `recovery-status ID` and `recover ID NEW_KEY`. Recover a frozen CLI session in a new child with validated checkpoints, fresh evidence and fresh interactive approvals. Restart alone makes no model calls.

[P5 GitHub tracking](P5.md) follows verified drafts. Use `github-refresh ID pr` or `github-refresh ID release` for an explicit remote read. Use `github-tracking ID` to inspect saved results offline, including the last successful observation after a failed refresh.

## Configure a team

Edit the array printed by `template` and save it with `save NAME FILE`. Saving an existing name replaces the preset. `teams` lists names and `team NAME` exports the current array. Each run locks a snapshot. Choose one Lead, one to four workers and one reviewer. Names and instructions define specializations within those roles. By default the Lead proposes a task per worker. The coordinate command supports multiple tasks per worker. Core checks the assignment set and retains control over permissions and execution.

| Setting | Meaning |
| --- | --- |
| `provider` | `codex` for OpenAI, `claude` for Anthropic, `agy` for Google |
| `connection` | `cli` by default in the template. Select `api` explicitly per agent |
| `model` | CLI default when empty. Required for API |
| `permission` | `prompt` excludes source files. `read` adds scoped context. Workers with `propose` may also suggest a patch as text. An edit worker owns explicit existing and new paths in development mode |
| `scope` | A project-relative source file or directory. Empty selects no files. Up to 32 eligible files, 32 KiB combined, 256 entries visited |
| `skill_pins` | Optional SHA-256 map covering all selected skills. Use `extensions PROJECT PRESET` to inspect and `pin-skills PROJECT PRESET` to print a pinned team |
| `skills` | Up to 10 explicit names under `.agents/skills/NAME/SKILL.md`, up to 48 KiB combined. Selected skills are included even with `prompt` |
| `instructions` | Role-specific text up to 4096 bytes |
| `fallback_clis` | Ordered provider and optional model entries for one Lead or reviewer. This grants access to that role’s full prompt. See [P1](P1.md). |
| `fallback_workers` | Optional list of CLI workers authorized to execute this owner's tasks in coordinate mode. See [recovery](#dynamic-replanning-and-agent-recovery) before enabling it. |

A scope limits the source snapshot supplied to an agent. The Lead can relay information through assignments. The reviewer receives all proposals and workers receive shared review notes on correction. Treat the whole team as a data-sharing boundary. Sensitive filename and text checks are heuristic. Review the selected files, skills and providers before using live mode.

## Connect providers

Start the service with `up` or run `serve` in a dedicated terminal. Use `probe` for executable versions only. Verify login, account billing and model access with the provider before live use. CLI calls use local configuration. Subscription coverage depends on the account. Core does not redirect a failed CLI turn to a paid API.

The command `live PROJECT KEY GOAL PRESET` sends prompts and selected material to real providers. If any agent uses API, supply `--allow-paid` for that run and set the corresponding environment variable in the service environment before startup. The variables are `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` and `GEMINI_API_KEY`. Keep credentials out of presets, command arguments, goals and activity. A running service retains its original environment.

The CLI adapter uses macOS `sandbox-exec`, restricted process execution and a temporary working directory. It permits provider configuration and scratch writes and requires compatible native executables. AGY and Claude Code also have access to the macOS security helper and read access to the login keychain database for their signed-in sessions. Keychain access controls still apply. Use only trusted binaries in the lookup path. It is a defense in depth measure with network and some filesystem access. Use trusted clients. API mode uses system curl. Turns have a 180-second timeout and a 2 MiB capture limit per output stream. The engine accepts up to 16 KiB of response text per turn, or 36 KiB for editors with file lists.

## Control and recovery

See the [P1 terminal guide](P1.md) for interactive approvals, manual task recovery, provider observations, project history and timeline pagination. The [wire contract](IPC.md#p1-additions-for-history-topology-and-recovery) covers the new read methods and optional role routes.

- Use `history`, `run ID` and `events ID [AFTER]` to reconnect. `watch ID` polls until the run settles. Closing the client leaves Core running.
- Use `pause ID` and `resume ID` to hold execution at activity boundaries. In-flight requests can finish and incur charges. `cancel ID` requests cancellation. It cannot recall data already sent.
- Repeating an identical request key returns the existing run. Changing fields requires a new key. Core allows one active run per canonical project path and four active runs total.
- After an unexpected service exit, unfinished runs become `interrupted`. Inspect `recovery-status ID` first. Preview `handoff ID` before using `retry ID NEW_KEY [PRESET] [--share-handoff] [--allow-paid]`. Retry starts a new attempt for a failed, cancelled or interrupted run. A different preset can replace the Lead. Sharing a short prior activity excerpt with the new Lead requires explicit opt-in.
- `stop` refuses to interrupt active work. Closing a desktop window detaches the client.

## Develop with isolated tests and human integration

See the [CLI-only example](examples/develop/README.md) for a complete run. Core embeds stage guidance from [the Omni CLI registry](../templates/workflows/superpower-sdlc.md). Rehearsal and live proposal commands preserve their previous behavior. The dedicated `develop PROJECT KEY GOAL PRESET TEST_FILE` command adds executable checks. It refuses API connections, paid flags and simulations.

1. Assign one or more workers `edit` permission. Give each editor 1–12 distinct paths. Use scope for a primary existing file, edit_files for additional existing files and create_files for new destinations. Additional read scopes can supply local test dependencies. Use plain ASCII paths and one source language per run. See the [Rust and TypeScript examples](examples/modules/README.md).
2. The Lead assigns tasks. Each editor returns the complete file set in one JSON batch. Legacy single-file replies still work. Rust validates ownership and writes those bytes to a private disposable workspace. Workers never receive a shell in the original project. Multi-file workers have a 32 KiB source input budget and a 36 KiB reply budget including JSON. Each file is limited to 32 KiB.
3. The workspace contains selected source snapshots, explicitly granted new paths, recognized build files and the immutable test file, up to 64 files total. The test file is separate from model input unless explicitly included in an agent scope. Failure diagnostics may include test code and are shared with workers. Use only trusted inputs. Local activity and candidate source are stored in plaintext SQLite.
4. Each attempt runs a fresh read-only macOS sandbox with a cleared environment, no outbound network, 30-second timeout and bounded output. Use Python unittest, Node tests, a Cargo integration target or a TypeScript Node test file. JavaScript and TypeScript need Node with --test-isolation=none on the service PATH. No dependency installation or arbitrary shell command is supported. Empty or skipped suites fail. Tests are project-controlled code. The sandbox is defense in depth and a passing report is not a security guarantee.
5. Build failures and failing tests feed the real diagnostics back to workers. A reviewer request also triggers a fresh edit and test. Both share a budget of two corrections. Passing tests and independent review of that exact candidate are mandatory. Review rejection or exhaustion leaves the project unchanged.
6. Use `changes ID` to inspect the diff. A person can run `integrate ID` in a terminal and type a one-use challenge after reviewing the destination and digest. IPC candidate selection only saves an export decision. Core rechecks the full source and test snapshot and the stored review under an immediate SQLite transaction. Approval only applies to the exact reviewed run. It neither approves legacy Omni Squad gates nor performs any Git operations.

On macOS existing files use atomic swaps. New files use exclusive renames that cannot replace another file. Missing parent directories are created at approval time with mode 0700 and new files with mode 0600. Empty directories created by a failed integration are removed on rollback. The CLI retains the originals beside their destinations until all swaps and database updates succeed. It rolls back on ordinary failures and will preserve a backup if another process writes during rollback. A crash or power loss can still leave a partial multi-file update and hidden .omni-* files. Inspect those files and the working tree before retrying. Source file permission bits are preserved. Extended attributes, ACLs and inode identity are outside this version's guarantees.

## Coordinate a feature across workers

Use `coordinate PROJECT KEY GOAL PRESET TEST_FILE` with a CLI-only development team. Inspect the dependency graph and conflict status using `graph ID` and follow events using `watch ID`. See the [checkout walkthrough](examples/coordinate/README.md) for a live recording, preset and runnable fixture.

The Lead proposes 1–16 tasks. Core checks IDs, dependency edges, cycles, assignments and complete coverage of every edit grant. Ready tasks run in parallel waves in task ID order, with one active task per worker. Each wave waits for the preceding wave to finish. Core settles the whole wave before requesting recovery for any failures. An unresolved task stops later waves.

Each task sees a private in-memory view of the permitted files. A dependency passes a short contract summary. Already merged source is visible only within the receiving worker's grants. Each worker writes each of its granted paths once per attempt. Core materializes the combined files for isolated build and test. The development limits and human integration rules above also apply.

To share an existing file, exactly two editors must each list its identical path in `shared_files` and in their existing `scope` or `edit_files`. New files have one owner. Shared writers start from the same base. Core combines compatible line edits using a three-way merge. For ambiguous overlap it gives the second writer one CLI turn to combine the two versions. Invalid destinations, unresolved markers or a rejected resolution fail the task. Core discards its partial merge before recovery. The reviewer gets the task graph, both submissions for shared files and one final file set. Tests and review remain necessary to catch semantic conflicts.

### Dynamic replanning and agent recovery

`coordinate` uses the signed-in CLI team. If a worker fails, Core keeps successful siblings and asks the Lead for changes to pending executors and dependency edges. IDs, task descriptions, file owners and write sets stay fixed during ordinary worker recovery. Core checks authorization, full coverage and cycles, then schedules the remaining tasks with one turn per executor per wave. The Lead and reviewer keep their roles. Each may use a separate ordered list of authorized fallback CLIs. Without that list an unavailable role cannot switch providers.

For structural changes, start with `interactive --structural-replans coordinate`. Use `propose-replan` to request a change, `replan` to read the preview and `decide-replan` for the exact version. Completed tasks stay intact. A separate limit of two approvals applies per run. Use [P6 recovery](P6.md) after an interruption to recheck the latest approved graph. An ordinary retry after structural approval starts fresh.

To authorize Delivery to handle Pricing tasks, add `"fallback_workers": ["Delivery"]` to Pricing in the team JSON. This permits Delivery's CLI and model to receive Pricing's scoped snapshot, selected skills, prerequisite summaries and task history during recovery. The executor uses its own instructions. Its own source grants are excluded from the delegated snapshot. The frozen team preset is the only source of fallback grants for scoped tasks. A fallback must be another CLI worker with matching permission. Prompt-only tasks without skills can move between prompt workers automatically. The [recovery preset](examples/coordinate/recovery-team.json) opts the checkout editors into **mutual delegation**. The [recorded preset](examples/coordinate/team.json) retains its original grants.

- Core allows two worker recovery revisions per run. Each revision can address multiple failures. An ordinary error requires a different eligible executor when available. Otherwise the Lead can retry the same worker. A recognized quota or rate limit excludes that provider from further worker dispatches in the run. Missing authorization, invalid plans, cancellation or budget exhaustion stop recovery. No paid API fallback is used.
- Build, test or review corrections have a separate limit of two attempts. The Lead names tasks to redo. Core invalidates those tasks and their descendants. It checks the project base, task definition, team, executor, scoped inputs and prerequisite hashes before reusing any other submission. A shared file goes through merge again, which can require another conflict resolution turn.
- `graph ID` shows the revision, remaining recovery budget and each task's owner (`worker`), current `executor` and `reused` flag. A sibling kept in place remains completed. The flag marks a saved submission loaded into another workspace. `watch ID` includes original task submissions and diagnostics. Keep this output private.
- A service restart marks active runs interrupted. Use [P6 recovery](P6.md) to continue a saved session. Use `retry ID NEW_KEY` for an ordinary retry. A partial first attempt before workspace merge can restore the Lead plan and validated checkpoints when the team and project snapshot match and neither run shares a handoff. Changing the preset contents, base or test inputs forces fresh planning. Ordinary retries start fresh for older runs without checkpoints and for runs interrupted during corrections. A retry gets a new recovery budget. Repeating the original key only retrieves the original run.
- The final candidate always requires fresh build evidence where applicable, a passing selected test suite, independent review and local human approval. Inspect `changes ID` before deciding. A checkpoint cannot authorize integration.

Run `cargo test --locked --test lifecycle coordinate_cli_recovers` on macOS to exercise the CLI, protocol doubles, Node tests, restart and diff verification offline.

## Compiled project support

The test path selects the runner. Only the chosen suite runs. Project setup and toolchain installation happen outside the isolated run.

- Rust expects a single Cargo package at the project root, a rustup installation under the service account and tests/NAME.rs. Core snapshots Cargo.toml and any Cargo.lock, invokes cargo build and cargo test --no-run --test NAME offline, then runs the selected test binary in a fresh read-only sandbox. A lockfile enables read-only access to cached crate archives and indexes. Missing dependencies, custom build scripts and arbitrary tool execution are unsupported. Each Cargo command has a 90-second timeout.
- TypeScript uses pinned TypeScript 5.9.3 and Node types from tools/node_modules. Run bash setup.sh before using it. The compiler uses the snapshot of tsconfig.json and package.json when present. Without tsconfig it uses a strict NodeNext test entry point. Source imports should resolve to emitted Node modules. The compiler emits into a fresh directory, then Node runs the selected compiled test. The compiler timeout is 60 seconds. Project node_modules, package scripts, bundlers and third-party test runners are outside the snapshot.
- Core checks compiler input lists to catch a module missing from the build. Build diagnostics and test output may be sent to the team during corrections. A matching build digest, test evidence and reviewer decision are required for a compiled candidate. Tests have a separate 30-second timeout. A successful selected suite does not establish full repository coverage.

## Verify the Core

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked --all-features
cargo test --locked --release --test e2e p15_
```

The macOS integration tests compile local fixture executables using the C toolchain. To include the installed CLI version probe, run `cargo test --locked --all-features -- --include-ignored`. No live model prompt is required.
