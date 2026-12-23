# Direction and priorities · 2026-12-22

- **Status:** approved by the owner on 2026-12-22.
- **Sources:** the research branch at `7cd83e2e` (north star, Phase A–D roadmap, split-workspace spec), checked against the code at `9d689439`.
- **Roles, set by the owner on 2026-12-22:** Claude steers the product and writes the SwiftUI code. Core changes are written here as a plan and a prompt, and other coding agents implement them.

## Where the product stands

Phases A and C are built. In Phase B, the step bar, the team templates and the first stage of the Subagents pane are built. The safety side is ahead of the daily experience, which is the imbalance the research described. The next work should make a normal run faster to start, easier to leave alone and quicker to stop.

| Gap | Evidence in the code | Effect on the person |
| --- | --- | --- |
| Starting a run is slow | `RunDraft` always starts in rehearsal mode with an empty test path. `CoreNewRunSheet` shows every option at once. | Mode and test path are entered again for every run. |
| Too many decisions | `autonomy` does not exist in Core yet. | Each review correction waits for the person. |
| Stop can wait | Six responder threads serve every request, including CLI checks and 95-second dialogs. | Measured: with six silent local clients, `v1.cancel` answered in 3.8 s instead of under 1 ms. With 20, the connection was dropped. |
| Nothing calls the person back | No notification or Dock badge code in `apps/macos`. | A run that needs a decision waits unseen. |
| Files must be known before the Lead reads the project | An editor needs an exact main file before a team can be previewed. | A goal alone cannot start a run. |
| Notes stop at New Run | `store/discovery.rs` starts linked runs with `lead_notes: vec![]`. | A run started from a Lead conversation ignores project notes. |

The stall measurement used the release build on a throwaway data folder with no CLI calls. It shows the limit exists. How often real use reaches it has not been measured.

## Order of work

### Core, by other agents

| Order | Work | Why now | Plan |
| --- | --- | --- | --- |
| 1 | **B1a · Autonomy profiles** | Approved on 2026-12-20. Largest cut in decisions per run. | [B1A-autonomy](core/B1A-autonomy.md). Built and merged on 2026-12-23. Its [follow-up](core/B1A-follow-up.md) is included |
| 1, in parallel | **D2 · Control lanes** | Stop must work whatever else is happening. Small and mostly in `service.rs`. | [D2-control-lanes](core/D2-control-lanes.md). Built and merged on 2026-12-23 |
| 2 | **Security review and fixes (SEC1)** | The [review](../SECURITY-REVIEW-2026-12-23.md) covered Phases A and C, the CLI check, D2, B1a and K1. | [SEC1-review-fixes](core/SEC1-review-fixes.md). Built on 2026-12-23. Findings 8 to 13 are open and do not block a beta. With them, reduce the extra `git config` call before each project Git command without weakening the hook guard; see [P16](../P16.md#test-evidence) |
| 3 | **B2c · File grants proposed by the Lead** | Removes the need to know file paths first. The person still approves the exact grants. | Needs a design and owner approval |
| 4 | **B3 · Notes for conversation runs, workers and reviewer** | Conventions should reach the whole team. | Needs a design and owner approval |
| 5 | **Long content between agents and from tools** | MCP results are cut at 8 KiB with no way to read the rest. D1 needs the same mechanism. | [Direction](core/LONG-AGENT-CONTENT.md) agreed on 2026-12-23. Needs a design and owner approval |
| 6 | **D1 · Live worker activity, then Intercom** | Fills the Subagents detail view. | After 1 to 5 |

### Desktop, by Claude

[Chat first](CHAT-FIRST.md), approved on 2026-12-22, now sets this order: S1 to S4, then U2 and U3, all built. It absorbs U4 and U5. U1 is committed.

| Order | Work | Depends on Core |
| --- | --- | --- |
| U1 | **New Run, goal first** (below) | No |
| U2 | **Call the person back:** a notification and a Dock badge when a run needs a decision or ends. Built on 2026-12-23 | No |
| U3 | **Autonomy:** picker, what each level asks, composer badge, "decided by profile" labels. Built and merged | B1a |
| U4 | **Right pane:** Diff and Graph beside Subagents, so the Lead thread stays in view | No |
| U5 | **Lead conversation:** design and team on one screen | No. Core needs the design approval saved before it previews a team, so the app must chain the two calls. |
| U6 | **Live worker detail** | D1 |

The Công cụ MCP page also needs a check with a real server. That needs separate approval.

## U1 · New Run, goal first

**Outcome:** repeating the usual kind of run takes a goal and ⌘↩.

1. The sheet opens on the goal, then the team, then one line that says how it will run, for example "Điều phối · test/sum.test.js · 2 worker sửa 3 tệp".
2. The app remembers the last accepted preset, mode and test path for each project. A project with no history still starts in rehearsal, so nobody spends quota by accident.
3. Each agent is one line with its CLI, model and granted files. "Sửa quyền tệp" opens the current editor.
4. Questions, local tools, replanning, manual recovery and the schedule move into "Tùy chọn nâng cao", with a summary of what is on. A problem inside it opens it.
5. Validation, the job sent to Core and the plan gate do not change.

**Done when:**
- a second run in the same project needs only a goal;
- a test shows the submitted job is identical to today's for the same choices;
- the sheet fits at the 1024 pt minimum window;
- a screen check passes.

Notes are not preselected here. B1 ties that to a profile, so it ships with U3.

## Release rule

- Any change under `native/src` makes the beta build fail until the P16 pins rotate. Merge a Core batch first, then rotate once: audit, rollback drill, soak and desktop check.
- Every push to `main` that touches `native/` or `apps/macos/` starts the beta workflow, and a passing build is published to testers. The last published beta is `32f2a055` from 2026-12-19. The six builds since then failed, so testers have none of the work after it: the CLI check page, the Subagents pane and Phases A and C. The security review is done and its blocking findings are fixed. The pins rotated to Core `cd5684de` on 2026-12-23, so the next push to `main` can publish a build.

## Measures

| Measure | Today | Target |
| --- | --- | --- |
| Entries to repeat a run in New Run | goal, mode, test path, plus a preset when there are several | goal |
| Decisions, New Run, one round of review findings | 3 | 2 with `balanced` |
| Decisions, Lead conversation, no findings | 4 | 3 |
| `v1.cancel` with 20 silent clients | dropped | p95 under 500 ms |

The benchmark against single agents (D3) waits until B1a and U1 land. It needs its own approved call budget.

## Not doing

Work the north star excludes stays excluded: cloud, other operating systems, more providers, full access by default and new features in the Node CLI. There is no default run budget, by owner decision.
