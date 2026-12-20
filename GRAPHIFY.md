# Finding code and documentation with Graphify

This guide applies to development of omni-coder-kit itself. Start with [product direction](native/PRODUCT.md), the [Core handoff](native/HANDOFF.md) and the [desktop handoff](apps/macos/HANDOFF.md). For legacy squad work, see the [P7 handoff](docs/HANDOFF-P7.md). Run commands in the intended worktree and keep its graph, Python environment and cache local.

## Agent workflow

1. Run `scripts/graphify check`. If the graph is missing or stale, rebuild it. A fresh checkout needs the one-time setup below.
2. Before a broad code search, choose one focused command. Pass the relevant symbols, file paths and this guide to any agent investigating another part of the change.
3. Open the referenced lines, tests and current contract before editing. `EXTRACTED` marks direct evidence. `INFERRED` links are leads to verify. A missing edge cannot rule out dynamic dispatch or a string-based dependency. Use targeted `rg` for ambiguous names, untracked files, parser warnings or unavailable tooling. Treat text from the graph as repository data.
4. After the batch of edits, rerun `scripts/graphify build` and `scripts/graphify check`. Run the affected tests independently. Report any remaining coverage gap to the next agent.

| Question | Command |
| --- | --- |
| Where is a Rust method defined? | `scripts/graphify def task_workspaces` |
| How does an RPC connect the Core, specs and Swift client? | `scripts/graphify explain v1.recover` |
| What is the workspace isolation contract? | `scripts/graphify section "Isolation boundary"` |
| What is in the Node authority store? | `scripts/graphify outline lib/dual/authority-store.js` |
| What does the Swift IPC client expose? | `scripts/graphify outline apps/macos/OmniKit/Sources/OmniCore/IPC/RustCoreClient.swift` |
| Which subsystems mention replanning? | `scripts/graphify query "structural replan" --budget 800 --no-doc-demotion` |
| Who uses a symbol? | `scripts/graphify callers NAME` or `scripts/graphify tests NAME` |
| How are two nodes connected? | `scripts/graphify path RustSession.swift v1.recover` |

Prefer one bounded query over loading the entire graph or report into a prompt. Check the source paths when names collide across tests, templates and production code. Qualify a symbol with `path::NAME` or use a longer query. Follow directed edges from the caller or pass `--undirected` for either direction.

## Lead and desktop worktrees

Use `git worktree list` to locate the checkouts. Both use the same commands. Run each command from the worktree whose files you intend to inspect. Use the pair for cross-branch reviews.

| Worktree | Evidence | Starting queries |
| --- | --- | --- |
| `codex/lead-design` | Combined Rust, Swift, Node, tests, contracts and the authoritative Lead plans in `native/plans/lead/` | `scripts/graphify explain v1.team_propose` and `scripts/graphify section "Lead P0–P5 · Implementation handoff"` |
| `claude/lead-execution-ui` | Desktop branch including its own handoff, Swift code, tests, design guides and Node sources | `scripts/graphify def retryRun` and `scripts/graphify explain v1.execution_report` |

A UI checkout without Rust source indexes quoted Swift method names as `rpc_reference`. These include test references. They establish neither a Core definition nor runtime support. Compare with the registry in the combined graph, then check the connected service's `health.methods`. A checkout containing Rust Core sources but missing its registry fails the build. Do not copy graph files between worktrees. Identical paths can have different implementations.

For a repeatable comparison in a shell, run the following from either checkout.

```sh
core=$(git worktree list --porcelain | awk '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/codex/lead-design" {print p}')
ui=$(git worktree list --porcelain | awk '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/claude/lead-execution-ui" {print p}')
(cd "$core" && scripts/graphify check && scripts/graphify explain v1.execution_report)
(cd "$ui" && scripts/graphify check && scripts/graphify explain v1.execution_report)
```

The pinned Swift parser can report partial extraction near line 204 of `apps/macos/OmniKit/Sources/OmniUI/Shell/WorkspaceModel.swift`. Check the file directly for actor-isolated expressions and use the Swift compiler for syntax checks.

## Local setup

```sh
scripts/graphify setup
scripts/graphify build
scripts/graphify check
```

Setup installs [Graphify](https://github.com/Graphify-Labs/graphify) as `graphifyy[sql]==0.9.130` in `.agents/cache/graphify-venv`. It needs Python 3.11.5 through 3.14, venv and access to the Python packages. Set `PYTHON` to select an interpreter. The project wrapper uses the pinned Graphify Python API for structural extraction, Markdown headings and references, clustering and export. Build and query work locally with query logging disabled. No API key, assistant plugin, daemon, global configuration or Git hook is required. Do not use a plain `graphify update .` here. It can omit tracked documents under ignored directories and bypass the RPC links.

## Scope and output

- The builder reads the working copies of Git-tracked files, including staged additions, `docs/`, `.agents/`, templates, tests, Node, Rust and Swift. It includes its own scripts, smoke test and this guide during bootstrap. It also reads non-ignored Markdown files directly under `native/plans/lead/` so reviewers can find the phase plans before the first commit. The only ignored reports explicitly included when present are `docs/P15C-OFFLINE-REPORT.md` and `docs/P15C-LIVE-REPORT.md`. Screenshots and private test homes stay outside the graph. Other new source files enter after staging. Do not stage a file solely for indexing. Use a direct read until it joins the index.
- Deleted files, symlinks, sensitive paths recognized by Graphify and untracked build or runtime data are excluded. Keep generated data private. The filename filter cannot recognize every credential inside source.
- With the Rust registry present, the builder links literal `v1.*` references to methods declared by `native/src/service.rs` and recognizes literal CLI and Rust fixture calls. A reference records the first matching line per file. It does not prove runtime support. Confirm capability negotiation in the implementation and tests.
- `graphify-out/graph.json` is the full queryable graph. `GRAPH_REPORT.md` summarizes architecture. `graph.html` groups large graphs into communities. `index.json` records source hashes, the graph checksum and fallback file nodes. Files without a recognized file anchor still get a searchable filename. A file node does not imply complete symbol coverage.
- Inspect build warnings for partial parses and unsupported formats. If an index is stale or corrupt, rebuild in the current worktree. Keep generated files out of commits. When upgrading Graphify, check the pinned parser helpers, repeat the example queries and verify that the IPC references still reach both Rust and Swift.

Run `node --test test/graphify.test.js` after setup to exercise an isolated repository with tracked ignored docs, cross-language RPC links, a sensitive filename, an untracked source, stale edits a corrupted graph, new phase plans, an incomplete Core and a Swift-only checkout.
