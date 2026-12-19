# Omni Native roadmap

The main interaction is a conversation with the AI Lead. Users describe a goal, answer questions, review a plan and follow delegated work in the same thread. Tasks, Activity and Graph remain available for deeper inspection. Rust owns the persisted state, provider calls, permissions and decisions. SwiftUI renders that state and sends explicit user actions.

This roadmap covers the native Core and desktop client. The Node CLI and Squad project use separate phase numbers. A completed Core milestone does not imply that the separate SwiftUI worktree has shipped its views.

## Worker desktop integration

| Step | Evidence | Status |
| --- | --- | --- |
| I1 | Reproduce the reviewed desktop delta from `c3d4702f` on Core `2dff5b02` | Applied on `codex/worker-ui-integration`, 44 paths |
| I2 | [Field negotiation, pin eligibility and desktop fixtures](WORKER-IPC.md) | Implemented in Core, offline only |
| I3 | [Swift decoder, policy controls, review, usage and errors](plans/workers/I3-desktop.md) | Desktop commit `a4ff9c06` |
| I4 preparation | [Offline contract, conflict review, recovery, storage, soak and candidate rehearsal](plans/workers/INTEGRATION-READINESS.md) | Readiness commit `72588eaf` |
| I4A | [Combined contract and readiness](plans/workers/I4-integration.md) | Passed offline at `7287d51d` |
| I4B | [Post-approval worker execution and stale decisions](plans/workers/I4-integration.md) | Six scenarios passed with real Core and offline CLI doubles |
| I4C | [Original desktop walkthrough](plans/workers/I4C-handoff.md) | Four desktop cases on `364700c6`. Exact input limit fixed at `9ed88fad`. |
| I4D | [Reconciled evidence](plans/workers/I4D-evidence.md) | Complete on `c6c65dff` with writer lock fix `2136c921`. Pages, retry and reconnect rechecked on screen. |
| I5A | [Offline preflight](plans/workers/I5-live.md#i5a--offline-preparation) | Complete. Private service and synthetic plan verified. No signed-in provider invoked. |
| I5 preparation | [Whole-run limits](LEAD-EXECUTION.md#run-budget) | [SwiftUI](../apps/macos/HANDOFF.md) and Rust Core integrated on `codex/run-budget-integration`. The frozen I4D package lacks these controls. A new candidate review is pending. |
| I5B | [Live approval and trial](plans/workers/I5-live.md#i5b--authorization-required) | Trial 3 passed on 2026-12-19 with Codex 0.171.0, Claude Code 2.1.353 and agy 1.6.1, all on account-default models. See the [results](plans/workers/I5B-scope.md#trial-3-result--2026-12-19--passed). |
| I6 | [Target reconciliation](plans/workers/INTEGRATION-MERGE.md) and P16 release checks | All five conflicts resolved in `4e15fd95`. The [budget integration](HANDOFF.md#run-budget-and-i6-integration) includes the I6 resolution. Target publication, reviewed hashes and distribution approval remain pending. |

Resize and empty selection wording remain desktop follow-ups. The owner deferred Tab, Shift-Tab and VoiceOver until after release. Keep the frozen P5B binaries separate. Recheck target drift and repeat the release checks on the selected candidate before distribution.

## Worker workspaces W0–W8

This track branches from Lead hardening `4aea4e52`. W0–W3 introduce an offline Rust CLI for explicit source grants and patch previews. W4–W7 connect these operations to isolated workers, providers, review and durable recovery after contract review. W8 qualifies the CLI path on Core `df910129` and checks the legacy contract with OmniKit `269b96df`. See the [acceptance report](plans/workers/ACCEPTANCE.md) before integration review. The existing Lead P5B pair stays frozen throughout this work.

| Phase | Outcome | Status |
| --- | --- | --- |
| [W0 · Architecture audit](plans/workers/W0-audit.md) | Identify every boundary between permission selection and durable delivery that depends on whole files. | Verified offline |
| [W1 · Large file snapshots](plans/workers/W1-ranges.md) | Read selected bytes from large UTF-8 files without sending whole files to a model. | Verified offline |
| [W2 · Code navigation](plans/workers/W2-navigation.md) | Find relevant code within the authorized snapshot and resolve Graphify locations without expanding access. | Verified offline |
| [W3 · Checked patches](plans/workers/W3-patch.md) | Build a complete candidate in memory from small edits to existing authorized files. | Verified offline |
| [W4 · Isolated execution workspaces](plans/workers/W4-isolation.md) | Give each approved task an independent private editing surface with a verifiable base. | Verified offline |
| [W5 · Native CLI execution](plans/workers/W5-providers.md) | Run worker operations through reviewed capabilities for Codex, Claude and agy. | Verified offline with CLI doubles |
| [W6 · Adaptive worker context](plans/workers/W6-context.md) | Keep useful task context within the approved provider budget over repeated calls. | Verified offline with CLI doubles |
| [W7 · Multi-agent merge and recovery](plans/workers/W7-merge.md) | Merge independent patches and recover verified work after interruption. | Verified offline with CLI doubles |
| [W8 · Large project acceptance](plans/workers/W8-e2e.md) | Prove the complete path on large files and an exported OmniKit tree. | [Verified offline on W7](plans/workers/ACCEPTANCE.md) |

Read the [W0 audit](plans/workers/AUDIT.md) and the [W1–W3 CLI guide](WORKER-PREVIEW.md) before wiring a worker to this path. The default coordinated run still uses the full-file protocol. [W4 isolation](WORKER-ISOLATION.md) adds an explicit CLI policy for scoped editing and checked patch responses. [W5 provider operations](WORKER-PROVIDERS.md) add an optional version check, bounded source queries and a final checked patch for editing tasks. [W6 context selection](LEAD-EXECUTION.md#w6-adaptive-worker-context) compacts old results under the same reviewed limits. [W7 private artifacts](WORKER-ARTIFACTS.md) support larger grants, anchored shared edits and recovery with verified receipts when explicitly enabled.

Keep requests, responses and tool invocations bounded independently of source size. The user or an approved plan supplies exact permissions. No query, index or model response can expand them. The project remains unchanged until an explicit delivery decision.

## Completed Core and integration milestones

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
| [P8](P8.md) | Interactive Questions with typed answers, private history and keyed receipts. [Implementation plan](plans/P08-interactive-questions.md). |
| [P9](P9.md) | Subagent cards, attempt history, safe route observations and pinned pagination. [Implementation plan](plans/P09-subagent-experience.md). |
| [P10](P10.md) | Live Lead previews and explicitly reviewed task instruction changes. [Implementation plan](plans/P10-live-conversation-steering.md). |
| [P11](P11.md) | Opt-in verified quota waits, one provider probe and explicit restart recovery. [Implementation plan](plans/P11-quota-auto-resume.md). |
| [P12](P12.md) | One-shot read-only MCP stdio and JSON plugin grants, macOS sandbox and replayable receipts. [Implementation plan](plans/P12-mcp-plugin-execution.md). |
| [P13](P13.md) | Advanced Dynamic Replanning with human-approved graph changes, checkpoint retention and agent lineage. [Implementation plan](plans/P13-advanced-replanning.md). |
| [P14](P14.md) | Explicit project notes, Lead-only context selection, advisory summary drafts, byte budgets and transactional SQLite v3 migration. [Implementation plan](plans/P14-memory-context.md). |
| [P15A](P15.md) | Offline release E2E with ten shared scenario traces and two isolation checks. [Implementation plan](plans/P15A-core-e2e.md). |
| [P15B](P15.md#p15b-adapter-results) | Rust and Swift contract integration complete. Each of two runs passed 39 tests and matched all ten scenarios, including delivery. Two-window recovery passed in both runs. [Implementation plan](plans/P15B-contract-integration.md). |

## Remaining sequence after P15B

The [verified builds](P15.md#p15b-adapter-results) meet the [P15C entry criteria](plans/P15C-full-application.md). The UI owner recorded [offline and live results](P15C.md). The [next UI handoff](SWIFTUI-INTEGRATION.md) targets the integrated build. See the [P15 overview](plans/P15-e2e-testing.md), [architecture](ARCHITECTURE.md) and [IPC contract](IPC.md).

| Plan | Milestone | Expected result |
| --- | --- | --- |
| [P15C](plans/P15C-full-application.md) | Full application E2E | Two bounded live routes passed on the baseline. Offline cases, accessibility and the integrated desktop retest remain open. Further live use requires separate authorization. |
| [P16](plans/P16-production-readiness.md) | Production Readiness | On 2026-12-19 the [release pair was rotated](P16.md) to Core `22d4effe` with extended credential screening (pin `eca429c`, prior `c9cf945`). Audit, release matrix, rollback drill, 15-minute soak, diagnostics and desktop upgrade, reconnect and rollback passed on arm64. A Discovery page sidebar clipping found in that check is fixed in the app. The [security addendum](SECURITY-PRIVACY.md#addendum--controls-added-since-c9cf945--2026-12-19) for the new controls found no blocking issue. Signing, notarization and release approval remain open. |

### Lead workflow on `codex/lead-design`

[Product design](plans/lead-design-and-delegation.md) and [CLI, contract and SwiftUI handoff](LEAD-DISCOVERY.md) cover the development branch based on `289f5ca`. Keep this work separate from the P15C retest and P16 release decision.

[Lead P0–P5 implementation handoff](plans/lead/README.md) · 2026-12-17. These labels apply only to the Lead workflow. D/E/F were verified on a combined development build. Three signed-in CLI runs reached the human decision. The [handoff](HANDOFF.md) records the evidence and limits.

[Offline preparation for P2–P4](plans/lead/READINESS.md) is isolated on `codex/lead-readiness` from P1 at `cc4dcba`. Use the 18-method sample set for client decoding and the five CLI scenarios for interactive checks. The desktop phases retain their existing entry criteria.

**Parallel Core work on `codex/lead-hardening`.** The [A–F audit](plans/lead/HARDENING.md), [G–J checkpoint and context fixes](plans/lead/HARDENING-FIX.md) and [K–P regression and integration checks](plans/lead/HARDENING-KP.md) use dedicated CLI fixtures. The next integration step is to compare the desktop revision with these Core changes, rerun P5A and verify the affected P5B rows on a new candidate. P5B results stay attached to their measured binaries.

| Lead phase | Status and next owner |
| --- | --- |
| [P0 · Preserve retry settings](plans/lead/P0-retry.md) | Verified offline on desktop `3b47c51c` with Core `7c2129a3`. Inspect the retry pane and shortcut at the next desktop walkthrough. |
| [P1 · Cross-workflow contracts](plans/lead/P1-contract.md) | Verified on the same pair. All ten scenarios matched, including delivery. The 52 contract tests include seven P0 and six D/E/F tests. |
| [P2 · Pre-run conversation](plans/lead/P2-discovery.md) | Core `6651d70c` and OmniKit `c549c375` passed 62 CLI contracts including ten discovery cases. Keyboard and accessibility walkthrough pending. |
| [P3 · Design and team](plans/lead/P3-design-team.md) | Core `9c64999e` rechecks pending recommendations against the current preset. Five offline regressions passed. The UI working copy passed four design tests and two team window tests. |
| [P4 · Thread continuity](plans/lead/P4-continuity.md) | Core `9173030c` links controls to tasks, samples CLI availability per preview and verifies worker handoff. The UI working copy passed `--require-p4` with 78 tests across the full contract run, including all nine Lead suites. |
| [P5 · End-to-end verification](plans/lead/P5-e2e.md) | [P5A passed](LEAD-E2E.md) on combined tree `438d2352` with 79 contracts and 10/10 scenarios. P5B remains open with 9/11 CLI passes. Desktop owner to verify focus (L01), accessibility and a 240 pt offscreen resize discrepancy (L11). P5C live pending separate approval. |

| Increment | Rust Core and CLI | Desktop status or remaining work |
| --- | --- | --- |
| Lead Discovery | Project threads, bounded chat, typed clarification, cancellation, paging and restart handling | Pre-run composer, thread list, receipt recovery and pending question views |
| Design Review | Generated and local revisions with explicit digest-bound decisions | Review and edit the shared design, show pending and historical states |
| Dynamic Team Assembly | Preset subset recommendation, manual selection, grant validation and atomic run link | Roster review, shared goal preview and handoff into the existing plan gate |
| A · Persistent conversations | [Linked runs, unified cursor, fork, search and archive](LEAD-CONTINUITY.md#a--a-conversation-spanning-runs) | Project library, reconnect, thread navigation and linked run history |
| B · Provider registry and routing | [Passive CLI evidence, profile preference rules and grant checks](LEAD-CONTINUITY.md#b--passive-provider-inventory-and-reviewable-routing) | Profile picker, unknown states and review of the resolved team |
| C · Worker questions | [Opt-in typed questions, Lead evidence, peer confirmation and durable answers](LEAD-CONTINUITY.md#c--worker-questions) | Task-linked questions in the Lead composer, answer receipts and stale input handling |
| D · Task scheduling | [Critical path, per-run and per-provider limits, replay and replanning](LEAD-EXECUTION.md#d--scheduling) | Implemented for direct runs. P3 reuses the controls for roster review. |
| E · Context and usage | [Task-specific editor inputs, byte limits and source-free estimates](LEAD-EXECUTION.md#e--context-and-usage) | Implemented with usage and prefilled New Run. P0 fixes generic retry. |
| F · Task worktrees | [Isolated Git staging, checkpoint verification and task diffs](LEAD-WORKTREES.md) | Implemented with per-task statistics and on-demand diff. P0 covers retention on retry. |
| Reviewer evidence | [Merged diffs and file scopes](IPC.md#coordinated-development) | Implemented for direct runs. P3 displays the configured reviewer scope in roster review. |

### How to advance a phase

1. Read the dependencies, run the proposed failing test and implement one checklist item at a time. Update the checkboxes only with verified evidence.
2. Verify the Core and CLI first. Record the implemented contract and migration behavior in `IPC.md` and the phase guide. Keep the design plan linked when moving a row into the delivered section.
3. Give the SwiftUI agent the plan's prompt and the verified contract. Record desktop checks separately. P15 and P16 need the combined evidence for release.

Keep signed-in CLI providers as the execution path. Free text alone cannot approve work, expand file access, authorize a paid call, integrate changes or publish anything.
