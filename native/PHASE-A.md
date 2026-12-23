# Phase A acceptance notes

Working tree based on main at `296698cd`, reviewed against the independent research roadmap at `7cd83e2e`. See [product direction](PRODUCT.md) and [IPC](IPC.md). The following describes a development candidate. Existing beta binaries retain their original behavior.

## A1 · Review, recovery and local delivery

- Inspect a task turn with its wave, the reviewed candidate or the recorded local branch. The branch view uses the candidate only while Core verifies the branch receipt and digest. Search across files in unified or split mode. Line comments bind sequence, path, side and line to a correction note for the selected task.
- Completed isolated waves write hash manifests to private Git refs in Core storage. On an eligible interrupted run, choose a verified wave to recover in a child. Core rejects inconsistent inputs, dependency sets or task hashes. The child requires plan approval and fresh tests and review. No reset touches the user's repository.
- [Local delivery](P3.md) requires a ready Git status and a separate Core-owned macOS dialog. Core rechecks evidence and HEAD, uses a private index and creates a local branch without running hook files or configured hooks. Project Git runners share a fail-closed hook enumeration/disable helper, including global configuration under the same HOME. Checkout integration and remote publication remain separate.
- Offline coverage includes [Discovery through Git readiness](tests/e2e/discovery.rs), [rewind](tests/e2e/worker_merge.rs), [stale and forged requests](tests/lifecycle.rs), temporary Git writes, Swift sheet rendering and a [correction round trip](../apps/macos/OmniKit/Tests/OmniCoreTests/RustContractTests.swift). The correction contract uses a compatibility fixture.

## A2 · New editing runs

[Worker negotiation](WORKER-IPC.md) defaults fresh development and coordination to isolated editing with checked patches. Verify task grants, private workspace statistics, per-task diffs, oversized input refusals and replay. Compatibility fixtures use server-side `OMNI_LEGACY_WORKERS=1`. The default Swift contract starts a run without version or policy flags.

## A3 · CLI health and installation

The selected team's CLI checks use version and sign-in commands before planning. Known signed-out states block dispatch. An unknown status remains unverified. Editor checks reject Claude Code 2.1.347 and recognized Antigravity versions below 1.5.1. Inspect the CLI page for paths and diagnostics. A failing CLI never grants paid fallback.

[Beta verification](BETA.md) covers a relocated compiler, compiler tampering, installation and rollback. The Developer ID and Homebrew workflow requires a separately approved release. Preserve the existing [release gates](RELEASE.md).

## A4 · Orientation and compatibility

The [entry point](../README.md) and [agent instructions](../AGENTS.md) prioritize the desktop and Core. The [CLI guide](../README-CLI.md) preserves the previous README. The [transition plan](PRODUCT.md#legacy-transition) lists the six workflow sources and retirement conditions. Keep the legacy runtime and tests until migration and archive approval.

## Reproduce offline checks

From the repository root after setup, run the following and the beta checks in [BETA.md](BETA.md).

```sh
(cd native && cargo fmt --check && cargo clippy --locked --offline --all-targets -- -D warnings)
(cd native && cargo test --locked --offline --no-fail-fast -- --test-threads=4)
(cd apps/macos/OmniKit && swift test -Xswiftc -warnings-as-errors)
bash native/test-swift-contract.sh --require-i4b
```

## Outstanding manual acceptance

1. Use a disposable Git project with local identity on a Mac. In SwiftUI, start Discovery, approve a scoped team and plan, send a line comment during correction and verify the subsequent review. Inspect the candidate, approve it and cancel the first delivery dialog. Confirm no branch appeared. Repeat and confirm in macOS. Verify the branch tip, parent and diff, with unchanged checkout and staging. Complete this path without Terminal.
2. On a second clean Mac, install the approved package, check the real signed-in CLIs and run a sandboxed TypeScript fixture. Record versions and outcomes. Keep real provider trials within a separately authorized budget.
3. Verify signing, notarization, Gatekeeper and installation from the published Cask with the approved Apple credentials and release artifacts. Local fixtures cannot attest to these outcomes.
