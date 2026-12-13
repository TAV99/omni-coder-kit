# Omni Native · Desktop design brief

Act as a senior macOS product designer. Design an interactive, editable prototype for Omni Native, a desktop workspace for directing a team of AI coding agents through the Omni CLI software development lifecycle. Communicate with me in Vietnamese. Use Vietnamese UI copy with familiar technical terms such as AI Lead, model, CLI, API, diff and review. Work on design only. Do not edit Rust, launch agents, connect accounts or implement a website.

## Outcome
A developer should be able to open a local project, give a goal to an AI Lead, see who is working on what in parallel, understand who can read which files, and decide what to do with the reviewed result. A Rust service owns execution and durable state. The GPUI window can close and reattach while work continues. Rust enforces policy. The AI Lead proposes assignments. The human owns acceptance and delivery.

## First deliverable
Show two distinct desktop layouts using the same example, one conversation-first and one task-first. Start at 1440 × 900 points. Show the recommended layout at 1024 × 720 as well. Explain the trade-off in Vietnamese and let me choose before expanding the system.

Use a fictional project called Atlas Store. The goal is “Thêm đăng nhập bằng Apple, giữ nguyên đăng nhập bằng email.” The Lead uses GPT via Codex CLI. Claude Code proposes the authentication change. Gemini via Antigravity CLI proposes the UI change in parallel. An independent GPT reviewer waits for both proposals. Include a believable interruption in which the Gemini model becomes unavailable. Show how I see the affected task, choose another compatible model and explicitly retry. Keep all example data clearly marked as sample data.

## Product flows
1. Open a local project, inspect existing runs or create a run. Distinguish a no-cost local rehearsal from a real provider run. Before dispatch show selected team, shared context, account type and which calls can incur costs.
2. Show the goal, Lead plan, individual assignments, concurrent activity and a compact sequence of Think → Skill → Plan → Cook → Check → Fix when needed → Accept → Ship. Selecting a task reveals its owner, inputs, scope, output and failure reason. Use a chronological, filterable activity view. Preserve the reading position during live updates.
3. Make it easy to see what needs my attention. Show review findings, a bounded correction and explicit human acceptance of a proposal. Keep proposal, applied change, test evidence and release distinct. Never imply files changed, tests passed or deployment occurred without evidence.
4. Design a reusable team editor. Start with one Lead, one to four workers and an independent reviewer. Let me name agents, choose model, provider and CLI/API individually, set instructions, skills, permissions and project-relative scope. Save as a preset and reuse it in another project. Show the impact of a Lead change and the context handed over. Changes during a running turn must never silently redirect that turn.
5. Show provider setup for OpenAI, Anthropic and Google. Favor subscriptions via Codex CLI, Claude Code and AGY. Distinguish installed, authenticated and model available. Explicit opt-in for paid API, no silent paid fallback. Hide credentials. Treat unknown quota as unknown.
6. Cover empty, working, delayed, cancelled, failed, offline, reconnecting, interrupted after Core restart, review rejected and awaiting human decision. Show a missing required reviewer as blocking. Reopening a window must never launch a second run.

## Visual and interaction direction
Native Minimalist, macOS first. Use native title bar, quiet warm neutral surfaces, system typography, restrained accents, clear information density, crisp separators, readable code and selectable logs. Support light/dark, keyboard focus, accessible contrast, non-color status cues, reduced motion and localization. No browser chrome, marketing hero, neon gradients, decorative metrics or walls of cards. Prefer one clear primary action per state. Explore collapsible navigation and a contextual inspector. Include Command-K, Command-Return and Escape behavior. Keep controls usable at compact widths. Use GPUI-feasible components, document any platform-specific elements and consider future Windows/Linux ports.

## Handoff
Deliver editable design source, linked prototype, named frames and exports at 1×/2×, plus tokens for both themes, typography, spacing, resizing rules, icon provenance, component variants, loading/error/disabled states, keyboard shortcuts and interaction notes. Include a screen-to-data table with required fields, events, user actions and permissions. Separate current Core capabilities from future concepts. The initial Core supports scoped text proposals, review and explicit retry. Direct repository edits, automatic merge, release, live quota counters and arbitrary terminal control require separate backend support. Flag any assumptions. No production code is needed.
