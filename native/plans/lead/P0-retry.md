# Lead P0 · Retry policy implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Keep every reviewed execution limit on explicit desktop retry.

**Architecture** — The desktop creates a new `v1.start` job linked to the stopped parent. Core checks eligibility for reuse against the submitted job. `v1.recover` and resending an uncertain request have separate semantics.

**Tech stack** — Swift, Swift Testing, OmniCore, SwiftUI, Rust IPC and P15 doubles.

## Global constraints

Desktop owner. Start now against the combined Core. Read [policy rules](../../LEAD-EXECUTION.md) and [checkpoint eligibility](../../src/store.rs). Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## 1. Reproduce before changing the client

Under `apps/macos/OmniKit/` create `Tests/OmniCoreTests/RustRetryPolicyTests.swift` beside `Tests/OmniCoreTests/RustContractScenarios.swift`. Name the suite `RustRetryPolicyTests` so the contract filter selects it.

- [ ] Use the existing `P15Fixture` with both workers on the Claude double, the first worker also editing `c.js` and a 4096-byte base there. Create a coordinate draft for `test.js` with goal `execution-split`. Set critical path, parallelism 2, Claude limit 2, task context and Git worktrees.
- [ ] Case one appends 850 copies of `ệ` to the goal, sets 1024 bytes, approves the first plan and waits for `worker_context_limit`. Case two uses 65536 bytes and cancels at the first plan. Both parent policies must be present. Attach a new `RustSession` to each stopped parent.
- [ ] Call `retryRun(runID:shareHandoff:)` with sharing off. Wait for the child plan and compare both records before approval. Cancel the child and stop the fixture in cleanup.

```swift
#expect(retried.parent == original.id)
#expect(original.executionPolicy != nil)
#expect(retried.executionPolicy == original.executionPolicy)
#expect(gate.executionPolicy == original.executionPolicy)
#expect(f.launches(".claude") == 0)
```

- [ ] Run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh`. At `8e44904` the child and gate each returned nil in both cases. A control using `CoreIPC.Job` with explicit `executionPolicy: original.executionPolicy` passed both. Local diagnostic copies are in `$HOME/Documents/OmniKit-handoff-8e44904/`. They are optional.

## 2. Keep retry and new settings distinct

- [ ] In `Sources/OmniCore/IPC/RustSession.swift` keep the pending-job replay path. Before constructing a new job, mirror the existing New Run capability checks. Pass `executionPolicy: run.executionPolicy` into `CoreIPC.Job`. Preserve omission for a legacy run. A missing capability must leave the stopped parent visible and send no request.

```swift
if run.executionPolicy != nil && !client.supportsExecutionPolicy {
    throw IPCError.unsupported("v1.execution_report")
}
if run.executionPolicy?.usesWorktrees == true && !client.supportsTaskWorktrees {
    throw IPCError.unsupported("v1.task_workspaces")
}
```

- [ ] In `Sources/OmniUI/Inspector/CoreRecoveryInspectors.swift` make the prefilled New Run action prominent for byte refusal. Explain why repeating the original input can fail. Prevent the default keyboard action from silently retrying. Keep deliberate retry with identical settings available.
- [ ] Exercise `Sources/OmniCore/IPC/RunDraft.swift` and `Sources/OmniUI/Welcome/CoreNewRunSheet.swift`. A changed limit produces a separately reviewed new job without a parent. No limit rises automatically. Review omissions of local tools, structural replans and note references separately. Do not silently reauthorize them.

## 3. Exit checks

- [ ] Repeat with handoff explicitly shared, interrupted parent, policy omitted, lost receipt and unavailable workspace methods. Confirm one child per key, same policy on replay and fresh approval. Handoff sharing can disable reuse. Exercise the retry path through `RustSession.retryTask` as well. Keep the existing explicit recovery tests green.
- [ ] Run the [shared Swift and contract checks](README.md#shared-checks). Record both regression cases, both controls and unchanged legacy behavior. Give the suite name to [P1](P1-contract.md).
