# P12 · MCP & Plugin Execution Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. Rust Core implemented on 2026-12-14. See [P12](../P12.md) and [IPC](../IPC.md#p12-local-tool-grants) for the shipped contract. SwiftUI verification remains separate.

**Goal** — Let an interactive Lead request a specific local read-only tool and use its validated result after the user approves the exact call.

**Architecture** — Keep project discovery passive. Resolve independently trusted local adapters in Rust, obtain one explicit grant and run an isolated process with a bounded input document.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [P2 inventory](../P2.md), [P8 gates](P08-interactive-questions.md) and [P9 activity](P09-subagent-experience.md). Use [P11](P11-quota-auto-resume.md) only for eligible model turns. The initial scope includes local MCP stdio and a local executable plugin with a JSON interface. Remote transports, write tools, shell hooks and provider-managed tools remain disabled.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

My project lists a documentation search tool. I inspect its verified adapter, requested arguments and input scope. I approve one lookup. The Lead receives a bounded excerpt, cites its source and resumes planning. Declining must leave the project unchanged and allow planning without the lookup.

## Rust Core and persistence

Keep `src/extensions.rs` inspection side-effect free. Create `src/tools.rs` for registry and policy, `src/tools/mcp.rs` for the negotiated stdio protocol and `src/tools/plugin.rs` for one JSON request and response. Declare `tools` in `src/lib.rs`. A user-owned registry under `OMNI_NATIVE_HOME` supplies vetted executable identity, absolute path, allowed operation, input keys, result schema and binary SHA-256. Require an owner-only regular file. Never execute a project-supplied command or inherit its environment.

Use schema v2. Add `tool_requested`, `tool_decided`, `tool_started` and `tool_finished` events. Bind a request to the frozen project, run, role, exact operation, argument digest, binary version and scoped input digest. Store enough private metadata to redisplay the decision while active. Filter arguments, raw return text, paths outside grants and stderr out of routine activity. A start with no finish means unknown outcome. No automatic retry or inherited authorization.

## Implemented IPC and CLI

```sh
omni-core tools 17
omni-core tool-request 17 t1
omni-core decide-tool 17 t1 1 deny choice-1
```

Enable via a default-off interactive `local_tools` Job flag and equivalent `--local-tools` modifier. Discover `v1.tools` with `id`, `v1.tool_request` with `id,request_id` and `v1.decide_tool` with `id,request_id,version,key,decision`. Decisions are `allow_once` or `deny`. Return a replayable receipt. The client cannot submit an executable path or initiate an arbitrary invocation.

Example private request returned to the decision view

```json
{"id":17,"request_id":"t1","version":1,"kind":"tool","adapter":"docs-local","transport":"mcp_stdio","operation":"search","arguments":{"query":"checkout"},"inputs":["docs/checkout.md"],"access":"read_only","timeout_ms":10000}
```

Also show the verified executable digest and input digest from the immutable request. The strict planning envelope contains only `tool_request` with adapter, operation and arguments. Core resolves the transport, paths and identity from the trusted registry and frozen scope. A changed digest expires that request. The user must see a fresh preview before approving changed inputs.

## Implementation tasks

### 1. Establish a trusted, bounded adapter

- [x] Add `p12_tool_policy` in `src/tools.rs` and negative cases in `tests/policy.rs` for a project-only declaration, changed binary, untrusted config ownership, symlink, unknown arguments and scope expansion. Run `cargo test --locked p12_tool` to establish the refusal cases.
- [x] Implement registry matching and frozen-input selection via `src/context.rs` and `src/engine_session.rs`. Read only the requesting role's supplied snapshot. Reject executable replacement between approval and launch. If the platform cannot enforce isolation, report unavailable.
- [x] Create `tests/fixtures/tool.c` with deterministic MCP and plugin modes. Pin a supported MCP protocol version against the specification during implementation. Test initialize, initialized notification, tool listing, exact schema match, tool call and clean shutdown. Reject unmatched IDs and unsolicited server requests. The plugin consumes one typed JSON document.
- [x] In `src/tools.rs` use an isolated working directory, a restricted environment, direct process arguments and a dedicated macOS sandbox. Deny network, credential paths, project writes and child tool launches. Bound input to 16 KiB, returned text to 32 KiB and elapsed time to 10 seconds. Terminate the process group on cancellation or overflow. Rerun the policy and adapter tests.

### 2. Gate one invocation

- [x] Write `p12_tool_approval` in `tests/lifecycle.rs`. A fixture logs launches outside the project through the parent harness. Start with `cargo test --locked --test lifecycle p12_tool_approval` and verify missing capability.
- [x] Add the opt-in Job field in `src/store.rs`. In `src/engine.rs` accept a strict Lead tool request only during planning. Limit to three requests per run. Use `src/interaction.rs` for a single decision. Serialize with P8 clarification and keep ordinary chat advisory.
- [x] Wire `src/service.rs` and `src/bin/core.rs`. Persist approval and claim the invocation before launching outside locks. Recheck cancellation, elapsed time and digest. Mark a failed persistence attempt as non-dispatchable.
- [x] Pass only schema-checked, credential-screened text to the Lead as untrusted material. Bind the result digest to any plan that depends on it. In `src/store/session.rs` refuse unverified tool-dependent recovery. Require explicit replanning and fresh permission when necessary.
- [x] Rerun `cargo test --locked p12_tool` and the existing extension inventory tests. Confirm one approved call and zero launches for discovery or denial.

Replay assertion with run 1, pending t1 and an isolated service home `h`

```rust
let p=json!({"id":1,"request_id":"t1","version":1,"decision":"allow_once","key":"tool-1"});
assert_eq!(request(h,"decide_tool",p.clone()).unwrap()["replayed"],false);
assert_eq!(request(h,"decide_tool",p).unwrap()["replayed"],true);
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Installed but untrusted declaration | Visible as disabled with no process launch. |
| Replaced executable or widened arguments | Old approval refused. No launch. |
| Timeout, malformed JSON, disallowed result or cancellation | Controlled failure, no leaked payload and no dangling process. |
| Crash after claim, before finish | Unknown outcome is visible. Restart launches nothing. |
| Tool output asks to change grants | Output remains untrusted data. Existing gates and permissions stand. |

## Implementation evidence

The existing context loader and session preparation already freeze the Lead source. The tool selector consumes that snapshot directly. Owner checks, links, grant boundaries, schema and binary drift are exercised in the tool module. The external policy test covers interactive opt-in. The lifecycle tests cover both planners and a child retry. A test-only parent counter at process spawn distinguishes claims from actual launches. The pinned MCP version is 2025-06-18.

The focused filter passed 23 tests and passive discovery passed two existing regressions. The full macOS suite passed 159 tests. Formatting, strict Clippy, release build and offline release CLI scenarios passed. Timeouts and cancellation are enforced while Core is alive. The post-crash alarm is best effort. See [limits](../P12.md#isolation-and-limits) for unsupported transports, adapter trust, excerpt limits and residual risks.

## SwiftUI requirements and prompt

> Work in OmniKit only. Show discovered, trusted, unavailable and blocked tools distinctly. Present an inline request with verified identity, operation, exact arguments, input paths and time limit. Provide Allow once and Deny with no automatic selection. Disable stale requests and show a compact receipt without raw output in the activity export. Never launch tools, write trust files or call a provider from Swift. Verify reconnect, denial, timeout and an unknown outcome.

## Definition of Done

- [x] Demonstrate one successful isolated call through each local adapter and refusal cases with the offline fixture. Confirm existing inventory remains passive.
- [x] Publish registry setup, trust boundaries, protocol version, unsupported transports and tested IPC in `P12.md` and `IPC.md`.

- [x] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P11](P11-quota-auto-resume.md) ← [Roadmap](../ROADMAP.md) → [P13](P13-advanced-replanning.md)
