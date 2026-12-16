# Lead P0 · Retry policy implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Keep every reviewed execution limit on explicit desktop retry.

**Architecture** — The desktop creates a new `v1.start` job linked to the stopped parent. Core checks eligibility for reuse against the submitted job. `v1.recover` and resending an uncertain request have separate semantics.

**Tech stack** — Swift, Swift Testing, OmniCore, SwiftUI, Rust IPC and P15 doubles.

## Global constraints

Desktop owner. Start now against the combined Core. Read [policy rules](../../LEAD-EXECUTION.md) and [checkpoint eligibility](../../src/store.rs). Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## 1. Reproduce before changing the client

Under `apps/macos/OmniKit/` create `Tests/OmniCoreTests/RustRetryPolicyTests.swift` beside `Tests/OmniCoreTests/RustContractScenarios.swift`. Name the suite `RustRetryPolicyTests` so the contract filter selects it.

- [x] Use the existing `P15Fixture` with both workers on the Claude double, the first worker also editing `c.js` and a 4096-byte base there. Create a coordinate draft for `test.js` with goal `execution-split`. Set critical path, parallelism 2, Claude limit 2, task context and Git worktrees.
- [x] Case one appends 850 copies of `ệ` to the goal, sets 1024 bytes, approves the first plan and waits for `worker_context_limit`. Case two uses 65536 bytes and cancels at the first plan. Both parent policies must be present. Attach a new `RustSession` to each stopped parent.
- [x] Call `retryRun(runID:shareHandoff:)` with sharing off. Wait for the child plan and compare both records before approval. Cancel the child and stop the fixture in cleanup.

```swift
#expect(retried.parent == original.id)
#expect(original.executionPolicy != nil)
#expect(retried.executionPolicy == original.executionPolicy)
#expect(gate.executionPolicy == original.executionPolicy)
#expect(f.launches(".claude") == 0)
```

- [x] Run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh`. At `8e44904` the child and gate each returned nil in both cases. A control using `CoreIPC.Job` with explicit `executionPolicy: original.executionPolicy` passed both. Local diagnostic copies are in `$HOME/Documents/OmniKit-handoff-8e44904/`. They are optional.

## 2. Keep retry and new settings distinct

- [x] In `Sources/OmniCore/IPC/RustSession.swift` keep the pending-job replay path. Before constructing a new job, mirror the existing New Run capability checks. Pass `executionPolicy: run.executionPolicy` into `CoreIPC.Job`. Preserve omission for a legacy run. A missing capability must leave the stopped parent visible and send no request.

```swift
if run.executionPolicy != nil && !client.supportsExecutionPolicy {
    throw IPCError.unsupported("v1.execution_report")
}
if run.executionPolicy?.usesWorktrees == true && !client.supportsTaskWorktrees {
    throw IPCError.unsupported("v1.task_workspaces")
}
```

- [x] In `Sources/OmniUI/Inspector/CoreRecoveryInspectors.swift` make the prefilled New Run action prominent for byte refusal. Explain why repeating the original input can fail. Prevent the default keyboard action from silently retrying. Keep deliberate retry with identical settings available.
- [x] Exercise `Sources/OmniCore/IPC/RunDraft.swift` and `Sources/OmniUI/Welcome/CoreNewRunSheet.swift`. A changed limit produces a separately reviewed new job without a parent. No limit rises automatically. Review omissions of local tools, structural replans and note references separately. Do not silently reauthorize them.

## 3. Exit checks

- [x] Repeat with handoff explicitly shared, interrupted parent, policy omitted, lost receipt and unavailable workspace methods. Confirm one child per key, same policy on replay and fresh approval. Handoff sharing can disable reuse. Exercise the retry path through `RustSession.retryTask` as well. Keep the existing explicit recovery tests green.
- [x] Run the [shared Swift and contract checks](README.md#shared-checks). Record both regression cases, both controls and unchanged legacy behavior. Give the suite name to [P1](P1-contract.md).

## Offline verification · 2026-12-16

**Result** — The retry policy defect is fixed on desktop `3b47c51c` (implementation `9200db81`). The [next phase](P2-discovery.md) can start on that desktop baseline. No desktop code was merged into the Core branch.

- **Pair** — Core `codex/lead-readiness` at `7c2129a3`, release SHA-256 `02abe990cac39980d5a51f3844f929885348f752cdcdc830ce478d8279d8a7a3`, and a clean export of `claude/lead-execution-ui` at `3b47c51c`. Swift 6.4.2 on macOS arm64. Use the [shared commands](README.md#shared-checks) with the exact desktop package path.
- **Permanent checks** — `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh "$kit"` matched 10/10 historical scenarios across 52 passing tests. The runner counted seven `RustRetryPolicyTests` (nine parameterized and individual cases in total) and six `RustExecutionTests`. Both retry paths and both explicit controls retained the reviewed policy on the child and its fresh plan gate, with zero worker launches. Shared handoff, task retry, interruption, replay and omission for legacy runs passed.
- **Independent checks** — `swift build --build-tests -Xswiftc -warnings-as-errors` and `swift test --skip-build` succeeded. The ordinary package run skips fixture-dependent checks. The contract count comes from the dedicated runner. From `native/`, `cargo test --locked --offline --release --test e2e -- discovery:: execution:: worker_dialogue readiness:: --test-threads=2` passed 39 tests with two opt-in checks excluded.
- **Temporary fault tests** — After those checks, a disposable test extension connected `RustSession` through a private Unix socket relay. For cancellation and byte refusal, the relay discarded the first successful `v1.start` response. A second explicit retry in the same session sent identical parameters, including the key. Core replayed the same child ID. History contained only the parent and child. The reviewed limits and gate remained intact. In three further cases the relay removed one method from health (`v1.execution_report`, `v1.task_workspaces` or `v1.task_diff`). Each attempt kept the parent visible and sent no start. These five cases are supplemental evidence outside the committed tests. They do not cover losing the desktop process itself.
- **Desktop follow-up** — Source review confirmed that byte refusal moves the primary shortcut to a prefilled New Run, with the unchanged retry available separately. No window was opened. During the P2 walkthrough verify keyboard focus, the actual shortcut and the displayed limits. Consider retaining the socket-loss cases in the desktop test suite.
