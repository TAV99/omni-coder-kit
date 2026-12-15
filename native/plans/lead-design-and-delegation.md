# One Lead conversation across design and execution

**Product proposal · 2026-12-15 · baseline `289f5ca`.** The first increment is a local OmniKit planning preview and draft validation. The [Rust Core and CLI increment](../LEAD-DISCOVERY.md) implements pre-run conversation, versioned design decisions and team assembly. New desktop controls remain proposed. P15C is testing the unmodified baseline. Keep its evidence and release decisions separate.

## What to borrow from T3 Code

Read against [T3 Code `5d65ec96`](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/README.md) from 2026-12-14. These observations come from source inspection. No T3 app or provider was launched.

| Source | Behavior in T3 Code | Omni decision |
| --- | --- | --- |
| [Composer](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/docs/user/composer.md#L39-L50) and [plan card](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/apps/web/src/components/chat/ProposedPlanCard.tsx) | Queue and steer have different semantics. A proposed plan can be opened and cited in context. | Keep one composer. Label advice, change requests and approval as distinct actions. Let users refer to a section of a particular proposal revision. |
| [Delegation](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/docs/user/subagents.md) and [input contract](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/packages/contracts/src/orchestratorMcp.ts#L193-L225) | A delegated child can have its own thread, model, isolation and permission ceiling. Provider-native children have read-only projections. | One card per Omni task, with attempts nested under it. Keep provider-reported activity read-only. A card does not grant permission or create a new worker. |
| [Orchestration tools](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/apps/server/src/mcp/toolkits/orchestrator/tools.ts#L80-L131) | A child receives a scoped assignment. The server distinguishes waiting for children from a result ready to collect. | Give the Lead a filtered roster. Share only the reviewed goal, declared task inputs and authorized dependencies. Never infer completion from a quiet chat stream. |
| [Question routing](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/apps/server/src/orchestration-v2/DelegatedTaskQuestionReactor.ts#L34-L85) and [child approvals](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/apps/web/src/components/chat/ChildThreadApprovals.tsx) | A child can get the parent's attention while its request retains origin and identity. | Show blockers in the Lead thread with task, executor and requested action. A coalesced notification cannot resolve a second request. |
| [Provider boundaries](https://github.com/pingdotgg/t3code/blob/5d65ec96ee02fecd0b7e675311f7827be0107f46/docs/internals/03_providers.md#L42-L78) | Capabilities depend on the backing integration. A passive check must not start a session. | Show configured model, observed model and unknown separately. Only show actions supported by the current Core, role and state. A CLI version check says nothing about login or quota. |

Keep the Rust scheduler, sandboxed candidate validation and independent review. T3's general delegation interface has more freedom than Omni's current frozen grants. Importing it directly would let proposed workers bypass the rules that make checkpoint reuse and controlled recovery possible. [Increment F](../LEAD-WORKTREES.md) uses disposable Git worktrees to inspect each editor proposal before reconciliation. Core stages frozen grants and worker output privately. Providers keep their existing prompt-only permissions. Direct worker chat, linked hosts and automatic provider switching remain deferred.

## Current constraints

- [P7](../P7.md) starts chat with a run. [ConversationView](../../apps/macos/OmniKit/Sources/OmniUI/Lead/ConversationView.swift) already merges questions, tools, agent cards and replans. New Run still collects a team and mode in [CoreNewRunSheet](../../apps/macos/OmniKit/Sources/OmniUI/Welcome/CoreNewRunSheet.swift). The first model-backed exchange requires a run.
- [P8](../P8.md) can ask typed questions during planning. Advisory chat does not modify the plan. [RustSession](../../apps/macos/OmniKit/Sources/OmniCore/IPC/RustSession.swift) negotiates capabilities and reuses the pending job on an identical uncertain start.
- [Rust team validation](../src/lib.rs) requires one Lead, one reviewer and one to four workers. A role has a provider and an optional model. [The planner](../src/graph.rs) must use every worker in the frozen team. The candidate pool should therefore be larger than or equal to the selected team. Do not send idle specialists merely to make them available.
- [P9](../P9.md) tracks a task independently from its executor. [P10](../P10.md) changes instructions for eligible work. [P13](../P13.md) restructures unfinished tasks inside existing grants. A new provider or scope outside these bounds needs a separate reviewed run. [P6](../P6.md) recovery links parent and child runs and checks reuse eligibility.
- The goal is shared with workers and review. [P14](../P14.md) notes are Lead-only inputs. Never flatten private chat, rejected alternatives or raw note content into the goal. Show the exact text that will be shared.

## Target experience

A user opens a project and asks the Lead to add passwordless sign-in. They can discuss the design without choosing a test file or authorizing workers. The Lead asks which sign-in methods to support, whether a link can be used twice and how to handle expiration. It presents the **design** with the flow, constraints, unresolved questions and measurable acceptance criteria. The user can revise a section or accept the exact revision.

The Lead recommends two configured specialists. The user sees the Claude backend worker, Codex client worker, their models and paths, the independent reviewer, any fallback routes and the test file. They can remove a specialist, narrow grants or request a different design. Starting planning may use Lead quota. The **execution plan** shows tasks, dependencies, write sets and the team. Only an explicit approval of that plan can start workers.

A worker runs out of quota. The card shows its original assignment and the replacement executor on the same task. Completed work stays visible. The Lead summarizes what changed, any blocked decision, verification and reviewer findings. The user can inspect a task without leaving the conversation. Export and integration remain separate decisions.

```mermaid
flowchart TD
    A[Project and one Lead] --> B[Clarify goals and constraints]
    B --> C[Review design and acceptance criteria]
    C -->|Revise| B
    C -->|Confirm design| D[Review selected roster and data to share]
    D -->|Request plan| E[Plan with permissions and dependencies]
    E -->|Request changes| D
    E -->|Approve version| F[Run approved tasks]
    F -->|Blocked| G[Recover or review a replan]
    G -->|Preserve valid checkpoints| F
    F --> H[Validate and review candidate]
    H --> I[Human delivery decision]
```

## First increment in this branch

[LeadDesign](../../apps/macos/OmniKit/Sources/OmniCore/IPC/LeadDesign.swift) is a local value. `RunDraft.planningDraft(for:)` is a pure conversion that makes no provider call, starts no run and records no approval. Existing callers can keep submitting ordinary drafts. This increment requires no IPC or storage change.

```swift
// configured is the original RunDraft for the selected project and preset.
let design = LeadDesign(approach: "Single-use email links",
                        acceptance: "Expired links fail and valid links work once",
                        workers: ["Backend", "Frontend"])
let preview = try configured.planningDraft(for: design)
// Display preview.goal, preview.team, test, routes and permissions.
// On a separate explicit action, submit this exact preview via workspace.createRun.
```

- Begin with the user's goal and configured team. Require explicit coordinate mode. Reject pending questions, blank required sections, unknown, duplicate or non-worker choices, invalid shared ownership and oversized final text. Names are references to configured workers. The proposal cannot introduce a model, grant or executable.
- Preserve team order, pinned skills, model choices and opt-in flags. Excluding a worker also removes that name from fallback lists. Show the resulting routes, including lost coverage. Core remains authoritative for grants and eligibility.
- The output is a copy of the original draft. Regenerate from the original on any edit. Never feed a preview back as the source. Invalidate on change of project, preset, goal, notes, design, scopes, model or selected worker. No automatic submission on launch, reconnect or approval of the design.
- [Tests](../../apps/macos/OmniKit/Tests/OmniCoreTests/LeadDesignTests.swift) cover draft limits, mixed providers, excluded routes, unresolved questions and shared files. The fixture test uses the Release Rust service, P15 CLI doubles and a private HOME. It verifies a replayed start, clarification before plan approval, no early dispatch and quota transfer with the sibling preserved.

## Next increments for review

### A. Rust discovery before a run

Add an opt-in project-scoped conversation with one configured CLI Lead. Store its identity separately from run IDs. Give it an ordered private journal, paged read model, bounded context, typed clarification and an explicit revision number. Its default grants are prompt-only. It cannot dispatch workers, change a project, publish, approve work or run tools. No credential or provider probing in the background.

See the [implemented method names and receipt rules](../LEAD-DISCOVERY.md#wire-contract). Keep the existing New Run path for older Cores. Proposals refer to preconfigured worker identifiers. Rust resolves the exact provider, model, grant set and fallback chain and returns the actual data-sharing preview.

Bind the decision to the project, conversation, revision and reviewed content digest. Bind start to that decision and the reviewed roster digest. Commit the link to the new run and its keyed receipt atomically. Same key and identical payload must return the original result. Stale decisions or modified payloads must fail without a second run. An interrupted reply must remain distinguishable from an unsent draft. Never infer permission from free text. A discovery session may lead to multiple distinct runs only by explicit action. Keep their histories separate.

### B. SwiftUI handoff

After the desktop retest, wire the preview to an optional design card using the existing composer and New Run configuration. Use the versioned Rust review when supported. Label local-only drafts clearly on older services. Keep ordinary New Run and rehearsal working. Offer **Chốt thiết kế**, **Yêu cầu lập kế hoạch**, **Duyệt kế hoạch** and **Yêu cầu sửa** at their own stages. Disable start while any question or receipt is unresolved. Restore focus to the intended control. Keep keyboard navigation and VoiceOver labels stable. Preserve drafts and scroll position across inspector and window changes.

Show a compact roster before approval. During execution use existing cards and an inspector keyed by run and task ID. Show actual attempts, skipped routes, reused checkpoints and which decision is required. Never label a provider's internal activity as a controllable Omni task. Preserve the existing steering and replan actions and keep free text advisory.

### C. Cross-provider routing and verification

Start with user-selected CLI profiles. Rank eligible workers by role, scope and supported capabilities. Show the reason for each recommendation. Treat unknown login, model availability, price and quota as unknown. Record the chosen profile separately from actual provider observations. Any fallback must be preauthorized. Pause on rejected sign-in, scope expansion or absence of a valid route. The Lead can propose a replacement but cannot grant it access.

Before shipping, require offline evidence for zero worker calls during discovery, no worker before plan approval, no private discovery text in worker inputs, two-window approval races, lost acknowledgments, stale grants, revision edits, restart, quota, rejected login, one retained sibling, fresh tests and review, safe cancellation and an old Core. Repeat desktop accessibility and two bounded live routes only after separate authorization for the new build.
