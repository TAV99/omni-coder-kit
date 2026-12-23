# Chat first · 2026-12-22

- **Status:** approved by the owner on 2026-12-22. S1 to S4 and U2 are built. This replaces the desktop order in [NEXT.md](NEXT.md) and absorbs U4 and U5.
- **Details of S1 to S4:** see the [desktop handoff](../../apps/macos/HANDOFF.md).
- **Request:** the owner finds connecting Core, creating a run and running it too complicated. Omni should open ready to use and feel like chatting in Claude Desktop.

## What a person goes through today

Read from the code at `d2b0569d`, for the installed beta and a new project:

1. Open the app and choose a folder, every launch. The page shows a Terminal command for starting Core.
2. If Core is not running, for example after a Mac restart, the window fails with "Chưa kết nối Rust Core" and asks for that command.
3. The window opens on "Kiểm tra CLI" until the first check is saved.
4. Find "Trao đổi với Lead" in the sidebar, pick a CLI and model, then press "Bắt đầu hội thoại".
5. Chat, then ask for a design and approve it.
6. Leave the chat to build a preset by hand in "Đội & preset", with exact file paths per worker.
7. Return, press "Xem trước đội", then "Yêu cầu Lead lập kế hoạch".
8. Open the run on another page and approve the plan. Later, accept the result.

The sidebar mixes work with up to five configuration pages.

## Target

- **Open:** Core starts by itself. The app reopens the last project on a new conversation.
- **Talk:** type and press Return. No "start conversation" step.
- **Hand over:** one card in the chat shows goal, team, files and test. One button starts it.
- **Follow:** plan, progress, questions and result appear in the same conversation.
- **Settings:** teams, CLIs, MCP, skills and notes move to the standard Settings window (⌘,).

Three decisions stay with the person: hand the work over, approve the plan, accept the result. Chat text never counts as approval.

## Work

### Desktop, by Claude. No Core change

| Step | Result | How |
| --- | --- | --- |
| **S1 · Opens ready** | No Terminal, no folder question after the first launch | When Core does not answer, the beta app runs the installed `omni-beta restart-after-update`, which reuses the saved `PATH`, then connects. It remembers the last project. First launch is one page: folder and CLI status, with sign-in or install links. |
| **S2 · Chat home** | The window looks and works like a chat app | Sidebar: new conversation, recent conversations and runs, Settings. Composer with project, team and Lead CLI. The first message opens the thread and sends the text. The right pane stays closed until asked for. |
| **S3 · One card to start** | One button in place of steps 5 to 7 when a team is known | The card chains the existing design, approval, team preview and start calls. It shows the exact goal, files and test before the button is pressed. It stops at the first refusal and says why. It prefills the project's last team and test. |
| **S4 · One conversation** | The run continues in the chat | Plan approval, progress, questions, diff and acceptance become cards in the same thread. Tasks and Activity remain as an optional detail view. |

U2 (notification and Dock badge) followed S4 and is built. U3 (autonomy) is built ahead of S4, because B1a was ready.

### Core, by other agents

The desktop work cannot remove these limits:

| Order | Work | Limit today |
| --- | --- | --- |
| K1 | **The Lead reads the project in chat**, read-only and bounded. [Approved design](core/K1-lead-reads-project.md). Built with its desktop part and merged on 2026-12-23 | The chat prompt forbids tools and carries no project files, so the Lead cannot answer questions about the code. |
| K2 | **The Lead proposes files, team and test** (was B2c) | A new project still needs its files chosen by hand once. The person still approves the exact grants. |
| K3 | **One agent or a team in the same conversation, with live replies**. [Design](core/K3-live-direct-chat.md), approved 2026-12-23. Step 1 ([K3a](core/K3A-live-replies.md), live replies and clear errors) is built and tested. Step 2 ([K3b](core/K3B-chat-or-team.md), chat or team and any CLI) is planned | The conversation shows a spinner until the whole reply is saved, every chat is steered towards a design, and work needs a team of at least three. |

K1 and K2 change what a CLI can see, so each needs its own design and owner approval. B1a and D2 are unaffected.

## Done when

- After a Mac restart, opening the app reaches a usable composer with no Terminal and no extra click.
- In a project with an earlier run, the path is: message, "Giao cho đội", approve plan, accept.
- No configuration page appears in the main sidebar.
- If Core cannot start, the window shows the reason, a retry button and a way to copy details.
- Core receives the same requests as today and every gate still holds, checked by the contract tests.
- Each step passes a screen check at 1024 pt, in light and dark mode.

## Risks

- **S1:** the saved `PATH` can go stale when a CLI moves. The CLI status then shows it as missing, with a recheck.
- **S3:** a chain can stop halfway. Each call already has a key and a saved state, so the card resumes from what Core recorded.
- **S4:** the largest step. S1 to S3 are useful without it.
- Development builds have no installed launcher, so S1 leaves them unchanged.
