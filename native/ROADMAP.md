# Omni Native roadmap

The main interaction is a conversation with the AI Lead. Users describe a goal, answer questions, review a plan and follow delegated work in the same thread. Tasks, Activity and Graph remain available for deeper inspection. Rust owns the persisted state, provider calls, permissions and decisions. SwiftUI renders that state and sends explicit user actions.

This roadmap covers the native Core and desktop client. The Node CLI and Squad project use separate phase numbers. A completed Core milestone does not imply that the separate SwiftUI worktree has shipped its views.

## Delivered Rust Core milestones

| Phase | Scope |
| --- | --- |
| [P0](IPC.md) | Local IPC, interactive run submission, plan approval, Lead inbox, task controls and reviewed results |
| [P1](P1.md) | Project history, topology, worker recovery and CLI role failover |
| [P2](P2.md) | Extension inventory, pinned skills and patch export |
| [P3](P3.md) | Local Git handoff and offline PR and release drafts |
| [P4](P4.md) | Explicit GitHub draft actions and verified receipts |
| [P5](P5.md) | PR, CI, review and release tracking |
| [P6](P6.md) | Explicit crash recovery, checkpoint reuse and fresh validation |
| [P7](P7.md) | AI Lead Conversation Engine with bounded multi-turn context, durable history and replay-safe messages |

## Remaining sequence after P7

Start with [system architecture and design decisions](ARCHITECTURE.md). Follow each linked plan in order. The feature goals are agreed. The proposed wire formats, command names, limits and migration strategy remain subject to implementation tests. All nine phases below are planned. The current [IPC contract](IPC.md) remains authoritative.

| Plan | Milestone | Expected result |
| --- | --- | --- |
| [P8](plans/P08-interactive-questions.md) | Interactive Questions | The Lead asks for clarification and waits for a versioned answer. Render free text, single choice, multiple choice and grouped questions inline. |
| [P9](plans/P09-subagent-experience.md) | Subagent Experience | Group delegated work under the Lead. Expand each worker or reviewer to inspect role, task, model, progress, results, reassignment and available controls. |
| [P10](plans/P10-live-conversation-steering.md) | Live Conversation & Steering | Stream replies and accept follow-up instructions during execution. Surface plan changes for explicit review before dispatch. |
| [P11](plans/P11-quota-auto-resume.md) | Quota Detection & Auto Resume | Distinguish observed limits, wait for a known recovery window and resume eligible work under the user's policy. |
| [P12](plans/P12-mcp-plugin-execution.md) | MCP & Plugin Execution | Execute authorized tools with scoped permissions and an auditable record. |
| [P13](plans/P13-advanced-replanning.md) | Advanced Dynamic Replanning | Revise the graph beyond the current reassignment rules. Preserve valid completed work and require consent for new grants. |
| [P14](plans/P14-memory-context.md) | Memory & Context Optimization | Manage token budgets, summaries and project memory with explicit boundaries between sessions. |
| [P15](plans/P15-e2e-testing.md) | End-to-End Integration Testing | Exercise the complete desktop and service flow, including reconnect, failure, recovery and approval paths. |
| [P16](plans/P16-production-readiness.md) | Production Readiness | Verify packaging, migration, reliability, diagnostics and release procedures. |

### How to advance a phase

1. Read the dependencies, run the proposed failing test and implement one checklist item at a time. Update the checkboxes only with verified evidence.
2. Verify the Core and CLI first. Record the implemented contract and migration behavior in `IPC.md` and the phase guide. Keep the design plan linked when moving a row into the delivered section.
3. Give the SwiftUI agent the plan's prompt and the verified contract. Record desktop checks separately. P15 and P16 need the combined evidence for release.

Keep signed-in CLI providers as the execution path. Free text alone cannot approve work, expand file access, authorize a paid call, integrate changes or publish anything.
