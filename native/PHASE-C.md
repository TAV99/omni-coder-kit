# Phase C acceptance notes

Working tree based on main at `b6e77425`. It keeps the Phase A working tree described in [PHASE-A.md](PHASE-A.md). The owner chose option A on 2026-12-20, which merges the B1b standing grants from the [B1 design](plans/B1-autonomy-profiles.md) into C3. The three B1 profiles stay as designed, and P12 per-call local tool approval is unchanged. See the [protocol](IPC.md#phase-c-project-mcp-gateway).

## C1 · MCP gateway

- Core is the only MCP client ([gateway.rs](src/gateway.rs)). Provider CLIs never receive a transport handle, a server definition or a credential.
- Local stdio servers run from an absolute path. Supported forms are a Mach-O binary, `npx` (with its Node runtime hashed) and an interpreter with an absolute script. Core hashes the executable and any absolute script when the server is imported. Before each call it reopens and rehashes them, and a changed file blocks the call until the server is removed and imported again.
- Remote servers use HTTPS with JSON or SSE responses. Core rejects plain HTTP, user info or keys in the URL, and reserved headers.
- Credentials live in the macOS Keychain under `Omni.Native.MCP.<server id>`. Discovery and the registry keep only the names of headers and environment variables. OAuth uses a loopback callback bound to a single state value.
- A call has a 40 s deadline and honours cancellation. Results reach the model as untrusted text, cut to 4096 characters. Transport diagnostics and raw arguments never go back to the model.

## C2 · Discovery and project registry

- Discovery only reads `~/.claude.json`, `~/.codex/config.toml` and `~/.gemini/config/mcp_config.json`. It never starts a process, writes a provider file or reads the Keychain. It keeps only the names of headers and variables, and skips symlinks and malformed files. A manual entry with an inline secret in the URL or arguments is refused.
- An import copies one reviewed definition into a private per-project registry, `mcp-<project identity>.json` (mode 0600). The project identity binds the canonical path, device and inode, so the registry cannot be copied to another project. A new server starts disabled, with no roles and no grants.
- Each change rotates the server revision. A request carrying an old id or revision is refused with "Refresh Tools".
- SwiftUI shows **Công cụ MCP** in Settings only when Core supports both `v1.mcp_inventory` and `v1.mcp_configure` ([MCPSettingsView](../apps/macos/OmniKit/Sources/OmniUI/Config/MCPSettingsView.swift)). The page lists project servers, found declarations, origin, enablement, roles, per-tool grants and the run limit.

## C3 · Shared toolbelt with standing grants (B1b)

- A role sees a server only after the owner allows that role (lead, worker or reviewer). Lead can call MCP while planning, workers during their turns, and the reviewer during check.
- A standing grant applies to one project, server revision, role and tool. Only tools that report `readOnlyHint` qualify, and only on servers whose whole runtime is hashed: Mach-O binaries and HTTPS servers. `npx` and interpreter servers never qualify, and the Swift page hides the grant switch for them.
- Every call without a standing grant opens a Core-owned macOS confirmation. The dialog shows the project, run, role, server, tool and exact arguments. Write tools always take this path. Model output cannot change permissions.
- Enabling a server, a role or a grant, refreshing tools, storing a secret, authorizing and raising or lowering the limit each need a separate macOS confirmation. Revoking, disabling and removing take effect without a dialog.
- A run shares at most three MCP calls by default, and the owner can lower the limit to one or two. This limit is separate from the optional model `run_budget`. SQLite reserves each slot atomically across parallel workers. A declined or failed call still spends its slot. The `mcp_calls` audit table stores run, ordinal, role, server, tool, mode and state only.
- The run freezes the allowed servers at launch. Before each call, Core rereads the registry. A revoked role, a removed grant, a new server revision or a lower limit stops the call inside the running run. A settled run cannot reserve a call.
- The gateway only attaches to interactive, non-rehearsal runs that use `worker_tools`. Projects without a registry behave as before. No autonomy profile is inferred from MCP settings.

## Reproduce offline checks

```sh
(cd native && cargo fmt --check && cargo clippy --locked --offline --all-targets -- -D warnings)
(cd native && cargo test --locked --offline --no-fail-fast -- --test-threads=4)
(cd apps/macos/OmniKit && swift test -Xswiftc -warnings-as-errors)
bash native/test-swift-contract.sh --require-i4b
```

The gateway tests are [registry](src/gateway/registry/tests.rs), [run sessions](src/gateway/registry/run_tests.rs) and those in the transport modules. The run session tests cover the shared slots, role scope, live revocation, a lower limit and a settled run. Swift covers decoding and presentation in `MCPSettingsTests` and `RustMCPSettingsTests`.

## Outstanding manual acceptance

1. In SwiftUI on a disposable project, import a declaration and enable it for one role. Grant a read-only tool and confirm each macOS dialog. Start a run, then revoke the role mid-run and confirm that the next call is refused.
2. Run a write tool and decline the dialog. Confirm that the slot is spent and the run continues.
3. With a real HTTPS server, store a credential in the Keychain and complete OAuth. Confirm that removing the server clears its Keychain items. These steps need a separately approved live server and account.
4. Check the Settings page on screen: the hidden grant switch for `npx`, the limit picker and narrow window widths.
