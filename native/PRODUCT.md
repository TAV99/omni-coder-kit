# Omni Native product direction

Confirmed on 2026-12-20 in `research@7cd83e2e`, compared with `main@296698cd`. The independent research worktree is read-only for implementation. Consult its PROJECT-NORTH-STAR.md and guides/upgrade-roadmap-agent-reference.md for the rationale. Verify proposals against current code before adopting them.

## What the product should do

Give a solo developer on a Mac one place to run a cross-provider AI Agent Office. The developer sets a goal with a Lead, delegates bounded work across Claude Code, Codex and Antigravity, then inspects independent review and tested changes. Shared skills and scoped MCP tools should make the same engineering discipline available to each role.

Evaluate every change against three outcomes together.

- **Control.** Rust Core owns permissions, isolated workspaces, durable recovery and call limits. Keep exact file grants, sandbox boundaries, reviewed and tested digests and explicit human consent for irreversible actions. A chat reply cannot authorize delivery.
- **Engineering quality.** Compare teams with individual agents on identical tasks and starting revisions. Record defects, passing tests, human interventions, time and calls. [One successful mixed team trial](plans/workers/I5B-scope.md) establishes feasibility only.
- **macOS usability.** Measure time to first run and decisions per task. Keep the normal path in SwiftUI, show blockers before calls and make recovery visible. Revisit repetitive prompts without granting wider privileges.

Current scope is local-first SwiftUI and Rust Core on macOS. Hosted IDEs, cloud orchestration and ports to other operating systems are outside this phase.

## Research priorities and current gaps

| Phase | Evidence on main | Next outcome to verify |
| --- | --- | --- |
| A · Daily use | The [Phase A candidate](PHASE-A.md) adds native branch delivery, isolated defaults, preflight and portable TypeScript tools. | Verify native delivery with explicit digest checks, inline corrections and reversible checkpoints. Qualify isolated defaults and portable tools on a clean Mac. |
| B · Guided runs | [Discovery](LEAD-DISCOVERY.md), [execution](LEAD-EXECUTION.md) and [memory](P14.md) have separate decisions. | Evaluate a split Lead and subagent workspace, autonomy profiles, ready-to-use teams and reviewed project notes with a frozen run snapshot. |
| C · Shared tools | [P12](P12.md) limits tools to approved Lead lookups. | Evaluate T3 Code's discovery and gateway approach with explicit import, Core-held credentials, role limits and redacted receipts. |
| D · Collaboration | [Core](ARCHITECTURE.md) mediates the team. | Test short replies inspired by Ui_Nexus_Agent with authenticated roles, run boundaries and hop caps. Measure cancellation under stalls and benchmark team quality. Avoid private app stores and unlimited replies. |

These are research targets. [IPC](IPC.md) and negotiated capabilities define what a client can use today.

## Legacy transition

1. Keep the [Node CLI 3.2.0 guide](../README-CLI.md), runtime and existing tests available for compatibility. Direct new product work to the native app. The [beta workflow](../.github/workflows/omni-beta.yml) already builds independently of the legacy npm suite.
2. Preserve and test the workflow concepts below as native presets evolve. Keep the shared SDLC template in the beta inputs.
3. Before any removal, inventory remaining consumers, provide migration instructions, verify the native replacements and obtain owner approval for an archive tag and retirement notice. No retirement date is set.

| Stage | Reusable source | Native responsibility |
| --- | --- | --- |
| Think | [Requirement analysis](../templates/workflows/requirement-analysis.md) | Lead clarifies goals and acceptance criteria. |
| Plan | [Task planning](../templates/workflows/task-planning.md) | Review dependencies, team, grants and budgets. |
| Cook | [Execution](../templates/workflows/coder-execution.md) | Workers implement scoped tasks. |
| Check | [QA](../templates/workflows/qa-testing.md) | Bind test evidence to candidate content. |
| Review | [Code review](../.agents/skills/requesting-code-review/SKILL.md) | Independent reviewer checks evidence and requests bounded corrections. |
| Ship | [Shipping](../templates/workflows/shipping.md) | Human verifies the reviewed candidate and authorizes delivery. |
