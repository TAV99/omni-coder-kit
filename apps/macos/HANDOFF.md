# OmniKit desktop handoff · 2026-12-23

## Chat or team in one conversation, K3 step 2 · 2026-12-25

Step 2 of [K3](../../native/plans/core/K3-live-direct-chat.md), specified in [K3b](../../native/plans/core/K3B-chat-or-team.md). Codex wrote Core. Claude wrote the desktop part, reviewed Core and ran the tests.

**What the person sees**
- **Trò chuyện / Đội làm:** a choice in the message box, "Trò chuyện" by default. A team starts only from "Giao cho đội", and the choice then returns to "Trò chuyện".
- **CLI, model and effort** can change at any time in the box, with no dialog. One quiet line says a new CLI will read the conversation. Each reply shows who wrote it.
- **Hand-over:** the first message can go straight to a team. The conversation's CLI leads it for that run, or the person keeps the team's own Lead. The card says when Lead and reviewer use the same CLI.
- **Long replies** show in full while they are written and after. "Câu trả lời bị ngắt" offers "Viết tiếp". Hidden or cut text gets one quiet line.
- **Ghi nhớ:** the short note that goes with each message can be read, edited and removed from the conversation menu.
- **Reading files:** one question per project for any CLI, with "Áp dụng cho mọi dự án" unticked. Settings has both switches.
- **Older Core:** each part appears only when `conversation_capabilities` lists it.

**Where:** `ConversationOptions.swift`, `DiscoverySession.swift`, `LiveReply.swift` and `ProjectRead.swift` in OmniCore; `ConversationText.swift`, `LeadComposer.swift`, `NewChatView.swift`, `DiscoveryView.swift` and the `Handover*` files in OmniUI.

**Open**
- **Real CLIs:** Core passed a [trial of 11 calls](../../native/plans/core/K3B-chat-or-team.md#trial-with-real-clis--2026-12-25) with Claude, Codex and AGY. The app itself and a team run have not been tried with them.
- **P16 pins:** this changes `native/src`, so the beta build fails until they rotate.

**Found and fixed in review**
- **Hidden credentials:** the rule that hid one line could show part of a password and freeze Core on a very long reply (see the [review](../../native/SECURITY-REVIEW-2026-12-25.md)). [SEC2](../../native/plans/core/SEC2-hidden-blocks.md) hides the whole block and every block that repeats the value. The page now says "Omni đã ẩn đoạn này". The four known limits are in [SECURITY-PRIVACY](../../native/SECURITY-PRIVACY.md#k3b-replies-notes-and-reading-consent).
- **Notes:** a fork takes the newest note that covers its starting point, also when it was edited later. A note Core did not ask for is ignored, so it cannot replace the person's edit.
- **Very long replies:** in the first version the end of the page was empty, and following stopped at 4 KB. The cause was lazy lists guessing heights. The conversation and its replies no longer use them. A long reply is laid out in 1 KB blocks: next to nine short turns, one of 120 KB opens in about 0.6 s, against 10 s with 12 KB blocks. Ten replies of 150 KB would take about 5 s.

**Limits**
- Selecting text stops at the edge of a block in replies over 4 KB. "Chép cả câu trả lời" copies all of it.
- After a hidden block, live text waits until the reply is complete. A settings block with a password is hidden as a whole.

**Verification**
- Desktop: 302 + 26 + 222 tests pass. The kit, its tests and the Release app build with warnings as errors. No script or workflow enforces that setting.
- Swift–Rust contract (`--require-i4b`): 10/10 scenarios across 119 tests, seven of them new, three runs in a row, and once more after SEC2.
- `w5RunUsesExactlyTheReviewedTen` failed at random in two earlier contract runs. macOS checks a new program the first time it runs, and with many fixtures at once that took up to 3.95 s. Core allows 4 s for a CLI's version, so the worker was refused before its first call. The new tests of this step had made the queue longer. The Swift fixtures now share one CLI file and run it once before Core starts. Core's limit is unchanged.
- Core, outside the agent sandbox, `fmt` and `clippy` clean: 399 unit, 206 e2e, 50 lifecycle, 9 live-reply, 33 reading-rule, 10 worker-preview, 8 policy, 5 release and 1 privacy tests pass.
- `npm test`: 3425 pass, 0 fail, 12 skipped. An earlier run, made while Swift was building, failed one worker watchdog test in `test/dual-isolated-runner.test.js` (`no_evidence` after 108 ms). That file then passed three times alone and in this full run. No Node code changed in this step.
- Every row of the [K3b](../../native/plans/core/K3B-chat-or-team.md) plan was compared with its tests. Eight Core tests and two desktop tests were missing and have been added. They found no defect. Four deliberate faults in Core made five tests fail as they should.
- On screen, in the Release app at 1024 × 772 in dark and light mode with scripted CLIs: a database from before the migration, three CLIs in one conversation, the hand-over card, long replies and the privacy switches. In dark mode only: partial, hidden and failed replies, "Viết tiếp", the reading question, and a 100 KB reply followed to its last line while it was written, which also covers the final scrolling of step 1. In light mode only: "Ghi nhớ", opened from the line about older turns, edited and saved.
- The new words for a hidden block were checked by tests, not on screen.
- In off-screen pictures only: the line shown after picking another CLI, because its menu cannot be opened without taking over the screen.

**Changed old expectations:** a one-line `password: …` or `apiKey: '…'` in a reply is now hidden instead of refusing the reply. `v1.project_read` and the Lead contract samples only gained fields.

## Live replies in chat, K3 step 1 · 2026-12-23

Step 1 of [K3](../../native/plans/core/K3-live-direct-chat.md). Core ([K3a](../../native/plans/core/K3A-live-replies.md)) was implemented by Codex and reviewed and tested here. The desktop part is in `LiveReply.swift`, `DiscoverySession.swift`, `LiveReplyView.swift` and `ScrollFollow.swift`.

**What the person sees**
- **Reply:** the text grows in the conversation while Claude or AGY writes it. Codex sends no partial text, so its reply still appears whole.
- **Reasoning summary:** open while the CLI thinks, folded to "Đã suy nghĩ 7 giây" once the reply starts. Claude and Codex send one; AGY does not. It lives in memory and is gone when the conversation closes.
- **Scrolling:** the end stays in view while text arrives. Scrolling up stops that, and returning to the end starts it again.
- **Failures:** the reason in words and the provider's error number, with "Gửi lại" and, where it helps, "Kiểm tra CLI và model…".
- **Older Core:** without `discovery_preview_capabilities` the app shows the spinner as before.

**How it works:** the app reads `v1.discovery_preview` every 100 ms while a turn is pending, and the saved turn once a second. The saved turn is the only record.

**Limits**
- Core holds back the last 64 characters until the reply is complete, so a password split across two pieces is never shown. A short reply therefore appears at once at its end.
- A turn still ends only when the CLI process exits, some time after its last word.
- Replies are shown as plain text: `**bold**` and code fences keep their marks. This was so before.

**Verification**
- Core, outside the agent sandbox: 343 unit, 205 e2e, 50 lifecycle and 7 live-reply tests pass, with fmt and clippy clean. The unit and lifecycle suites need the machine to themselves: 13 of their timing tests failed while three suites ran at once, and passed alone.
- Review found that the first version stopped the text at common words such as "nghĩ", "ghi" and "Claude", and at the first colon. `k3a_01_ordinary_prose_keeps_streaming` now covers this, and every credential form Core refuses is still held.
- Desktop: 286 + 26 + 208 tests pass, built with warnings as errors. The Swift–Rust contract (`--require-i4b`) matches 10/10 scenarios across 112 tests, three of them new for live replies.
- On screen, in the Release app at 1024 × 772 in dark mode, with a slow scripted CLI: waiting, reasoning, partial reply, finished reply, cancel, failure 529 and "Gửi lại".
- Scrolling: the first version followed on screen only in part, and a test with a real scroll view then showed it losing the end. The final version passes that test (follow, leave alone when scrolled up, follow again) and was seen on screen with step 2.
- `npm test`: 3425 pass, 0 fail, 12 skipped.

**Not covered:** real CLIs, which need the owner's approval. Light mode was seen on screen with step 2.

**Before a push to `main`:** this changes `native/src`, so the beta build fails until the P16 pins rotate to the new Core.

## Sidebar motion and conversation names · 2026-12-23

Owner feedback on beta `325fce9`. No Core change.

- **Extra icon at the right:** macOS clipped its own sidebar button while the sidebar slid in and showed the overflow arrow for about 135 ms, which pushed the two right-hand buttons 44 pt aside and back. An empty `NavigationSplitView` does the same. The window now removes that button and puts its own beside the title.
- **Column width:** the chat column takes its width from the window, with room for the sidebar whether that is open or not. Text keeps its line breaks while the sidebar slides. `Metrics.chatColumn` and `Metrics.scrollBar` hold the rule.
- **Window size:** the minimum size now has an open maximum, so the animation does not measure the whole window for each frame. The 1024 pt minimum still holds.
- **Name:** the window title shows a conversation's whole name. It used to stop at the first comma, so "chào, bạn là model nào ?" read "chào".

Measured in a debug test window with a 12-message conversation, median of six moves:

| 1024 pt window | Before | After |
| --- | --- | --- |
| Frames with the extra icon, opening | 9 | 0 |
| Longest main-thread stall, closing / opening | 31 / 32 ms | 17 / 21 ms |
| Main-thread work, closing / opening | 198 / 270 ms | 154 / 214 ms |

Opening at 1024 pt still has about 16 updates over 8 ms, so a 120 Hz display does not reach its full rate there. An empty window has a first stall of about 25 ms.

- `swift test`: 277 + 26 + 199 tests pass, built with warnings as errors.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- The Release build was opened on sample data at 1024 × 772 in dark mode: the right-hand buttons keep their place with the sidebar open and closed. Light mode was not checked on screen.
- In an inactive window the scrolled text shows more strongly behind the title than in an active one. Whether that predates this change was not checked.

## Calling the person back, U2 · 2026-12-23

Step U2 of [the plan](../../native/plans/NEXT.md): a notification and a Dock badge when a run needs a decision or ends. SwiftUI only, with no Core change. It is on `claude/phase-c-mcp-gateway`. The code is in `OmniUI/Calls/`.

**What changed**
- **A notification for each decision:** plan, review findings, recovery, steering, a question or lookup, and the result. Also when a run fails, is interrupted, or finishes with nothing to accept. Cancelling, rejecting and accepting are the person's own acts, so they send nothing.
- **Once each** (`RunCallCenter`). A new plan version is a new decision. There is one notice per run, replaced by the next and withdrawn when the run moves on.
- **Quiet while the person is looking.** Nothing is sent for the run shown in the active window. A result already waiting when the project opens is only counted.
- **Dock badge:** the number of runs that wait. A decision stays until it is made. An ending leaves once it is seen.
- **Any run, not only the one on screen** (`RunWatch`). It reads `v1.snapshot` for unfinished runs every 3 seconds, beside the history read the sidebar already does. No CLI is called.
- **A closed window** does not lose its run. The app follows it until it ends. Quitting the app stops this.
- **Clicking a notice** brings its window forward, or opens the project, and shows the run in its conversation when that is known.
- **Permission** is asked once, when the first run starts. Refusing leaves the conversation and the sidebar as they were.
- The sidebar says "Chờ bạn" for a run at a decision. It said "Đang chạy".

The notice shows the project's folder name and the first clause of the goal, at most 80 characters. macOS decides whether it appears on the lock screen.

**Verification**
- `swift test`: 277 + 26 + 197 tests pass, no warnings.
- The Swift–Rust contract (`--require-i4b`): matches 10/10 scenarios across 109 tests.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- New live cases with CLI doubles: a run nobody watches calls at its plan and its result, and a run still calls after its window closes. The second one found that a window closed while showing the run kept it silent. Fixed.
- **On a real Mac,** with the Release app signed ad hoc like the beta and an isolated Core with CLI doubles. macOS showed banners for a plan, a recovery, a result and a failed run, and withdrew them after a decision and a cancel. The badge followed each step. Both were read from the system log and the Dock's label.
- **S4 on screen,** in dark mode at 1024 × 772: hand-over, plan, recovery and result cards, approving, accepting, a retry in the same conversation, "Chi tiết run", "Về cuộc trò chuyện", scrolling, and "Chờ bạn" in the sidebar. Accepting left the project's files unchanged.

**Not covered**
- Opening the right run from a real click. During the check macOS opened an older build in `native/target/desktop-empty` that has the same bundle ID. Test with one copy per bundle ID. A test covers what happens after the click.
- S4 on screen in light mode, seen only in the off-screen pictures, and the bar at the top, whose card never left the view.
- The Developer ID signed app and real CLIs.

**Next:** the desktop order in [NEXT.md](../../native/plans/NEXT.md) leaves U6, which waits for D1. Before a push to `main`: rotate the P16 pins once for this Core, and finish the security review of Phases A and C, D2, B1a and K1.

## Chat first, S4 · 2026-12-23

Step S4 of [Chat first](../../native/plans/CHAT-FIRST.md): the run continues in its conversation. SwiftUI only, with no Core change. It is on `claude/phase-c-mcp-gateway`.

**What changed**
- **"Giao cho đội" stays in the conversation.** The run appears under the hand-over step that started it. Opening a conversation reads its newest run, and a retry stays there too (`RunPlace` in `Lead/RunMoment.swift`).
- **One card at the end of the run** (`RunMoment`, `Lead/RunCards.swift`): the plan, the reviewer's findings, a recovery or steering choice, the result, or why it stopped. While nobody has to decide, it is one line that says who is working.
- **Plan card:** tasks in order, who does each, the files it writes, changes since the last version, reviewer, test and autonomy level. Schedule, quota and tools are folded.
- **Result card:** files with their changes, the review, the test, "Chấp nhận" and "Từ chối…". After accepting, "Đưa vào dự án…" opens the run page, where export and apply still live.
- **Same requests as before.** Approval is bound to the plan version on screen and acceptance to the reviewed digest. Chat text approves nothing. ⌘↩ decides only in the inspector, never on a card.
- **One message box.** It goes to the run's Lead while the run takes messages, then back to the conversation.
- **A bar at the top** points to the decision when its card is scrolled away.
- **The run page is the detail view.** "Chi tiết run" in the toolbar opens it, and "Về cuộc trò chuyện" returns. Pause and cancel are in the toolbar of both. Earlier runs of a conversation keep a link to their page.
- **At launch** an unfinished run opens in its conversation. Reading an old run no longer replaces it as the project's last run.
- The run page's Lead tab shows the same rows and cards (`Lead/RunRows.swift`). Correction, recovery and steering reuse the inspector forms through `InspectorPane`.

**Fixed on the way**
- A conversation is centred over its message box in a wide window.
- An agent that takes over a second task is named once.
- "Đã duyệt" comes from Core's approval event, not from the plan being readable (`DesktopState.approvedPlan`).

**Verification**
- `swift test`: 277 + 26 + 187 tests pass, no warnings.
- The Swift–Rust contract (`--require-i4b`): matches 10/10 scenarios across 107 tests.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- New live cases with CLI doubles: hand over, plan, approve, result and accept in one conversation, and a retry that stays there. Width tests cover every decision card in the narrowest column.
- **Pictures, not a screen check.** The Mac was locked, so the real run window was drawn off screen at 1024 × 740 and 1300 × 800 with CLI doubles: hand-over card, plan, working, result, accepted and stopped, in light or dark mode. The temporary test that drew them is removed.

**Not covered**
- Parts of the screen check. U2 above lists what was seen later and what is still open.
- Real CLIs.

## Lead reads the project (K1) and autonomy (B1a) · 2026-12-23

The desktop half of [K1](../../native/plans/core/K1-lead-reads-project.md) and [B1a](../../native/plans/core/B1A-autonomy.md). Both Core halves are merged into `claude/phase-c-mcp-gateway`, together with [D2](../../native/plans/core/D2-control-lanes.md). Nothing is pushed. Each part shows only when the connected Core offers it, so this build still works with today's Core.

**Reading the project**
- **Asked once per project,** before its first message (`Lead/ProjectReadViews.swift`). "Cho đọc" and "Không, chỉ trò chuyện" both save the answer and send the message. "Hủy" keeps the draft. The question says that file contents go to the provider of the chosen Lead CLI, and that the credential check does not catch everything.
- **Every turn lists what was read:** "Đã đọc 3 tệp · tìm 1 lần". It opens to paths and line numbers. Failed and cancelled turns keep their list.
- **Settings › Quyền riêng tư** has the switch. The conversation's right pane says whether reading is on.
- A read that Core refuses is not recorded, so the app cannot show it.

**Autonomy**
- **"Mức tự chủ"** is on the hand-over card and in New Run for coordinated runs (`Welcome/AutonomyPicker.swift`): Không đặt, Chặt, Cân bằng, Tin cậy trên máy. One sentence says what the level asks.
- **Defaults:** a project with no runs starts at Cân bằng. One with runs stays at Không đặt until the person picks. The choice is saved per project when it is picked and when a run is accepted.
- **It is checked like the rest of the card.** If Core reviews the team with another level, nothing starts.
- **The journal says who decided:** "Core tự gửi yêu cầu sửa vòng 1 theo mức Cân bằng", not "Bạn gửi yêu cầu sửa".
- The run's message box shows the level. The plan shows it in the reviewed policy.
- **A finding with no task** can go to the task the person chooses, when Core reports `assign_findings` ([B1a follow-up](../../native/plans/core/B1A-follow-up.md), on the B1a branch). With an older Core the run page says it cannot be sent and suggests cancelling.

**Verification**
- `swift test`: 277 + 26 + 177 tests pass, no warnings.
- The Swift–Rust contract (`--require-i4b`) matches 10/10 scenarios across 105 tests on the merged tree, and on Cores without K1 and B1a. New cases cover the read question, the list of files, switching off, two windows, and a profile reaching the plan gate.
- The merge had two conflicts, in `native/IPC.md` and `native/tests/e2e.rs`. Both sides only added lines, and both were kept. On the merged tree the full Rust suite (534 tests), clippy, fmt and `npm test` pass.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- **Screen check** at 1024 × 772, dark mode, with a renamed Release app, the merged Core and CLI doubles: the question and its three answers, the list of files, the picker on the card, the level in the plan and the message box, and the Settings switch, whose change Core confirmed.

**Not covered**
- On screen: the picker in New Run, an automatic correction in the journal, choosing a task for a finding, and light mode. Tests cover the labels and the rules.
- Real CLIs.


## Chat first, S3 · 2026-12-22

Step S3 of [Chat first](../../native/plans/CHAT-FIRST.md). SwiftUI only, with no Core change. It is on `claude/phase-c-mcp-gateway`.

**What changed**
- **One card** (`Lead/HandoverCard.swift`) replaces the design form and the team preview. It shows the goal, approach, done criteria, team, each worker's files and instructions, and the test.
- **One button.** "Giao cho đội" saves the text, approves it, checks the team, then asks the Lead for a plan. `DiscoverySession.handOver` makes the same Core calls as before, in the same order. The plan gate is unchanged.
- **What was shown is what starts.** The team is checked again on every press. If Core's team, test, options or goal differ from the card (`HandoverOrder.difference`), nothing starts and the card shows the current values.
- **It stops at the first refusal** and says why. Finished steps stay in Core, so the next press continues from there.
- **Prefilled** with the project's last team and test. The menu lists only teams that Core would accept for this Lead.
- **Problems show before the press:** no fitting team, a missing test file, no worker chosen, or another unfinished run in the project, with a button to open that run.
- **"Sửa và giao lại…"** hands the work over again after a run. It keeps the workers chosen last time. A worker added to the team since then appears unticked.
- **Shorter talk.** A finished hand-over is one line with the team and run number (`HandoverTalk`). Core still keeps every step.
- **"Tùy chọn nâng cao"** holds the schedule, worker questions, the exact text sent and the single steps.

`DesignReviewView` and `TeamReviewView` are gone. `FoldRow` is now shared with New Run.

**Verification**
- `swift test` with warnings as errors: 263 + 26 + 172 tests pass.
- The Swift–Rust contract (`--require-i4b`) matches 10/10 scenarios across 103 tests. New cases cover one press reaching the plan gate with an edited goal, handing over again, and a changed team stopping the chain and then resuming.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- **Screen check** at 1024 × 772 with a renamed Release app, a throwaway Core and CLI doubles. One press reached the plan gate with two workers. A team changed behind the card stopped the chain with no new run. The card and its values survived a relaunch.
- Light mode covered the card, its edit fields and the talk. The refusal bar, the worker instructions line and the "run chưa xong" line were seen in dark mode only.

**Not covered**
- Picking from the team menu and the file picker, and typing into the multi-line fields on screen. The background tools cannot do these.
- Resuming to a new run on screen: run #2 still held the project. The contract test covers it.
- Real CLIs.

**For S4:** the run page still uses the whole hand-over text as its headline.

## Chat first, S1 and S2 · 2026-12-22

Steps S1 and S2 of [Chat first](../../native/plans/CHAT-FIRST.md). SwiftUI only, with no Core change. It is on `claude/phase-c-mcp-gateway`.

**S1 · Opens ready**
- **Core starts by itself.** When nothing answers on the socket, the installed beta runs `omni-beta restart-after-update` (`Shell/CoreStarter.swift`), then connects. Windows that open together share one start. Development builds and a custom `OMNI_NATIVE_HOME` are left alone.
- **The last project reopens** (`Shell/LastProject.swift`, `ProjectHome`). The first launch is one page: CLI status with sign-in or install links, and a folder button.
- **A failed start** shows the reason, a retry button and "Sao chép chi tiết", with the home path shortened to `~`.

**S2 · Chat home**
- **The first message starts the conversation.** `DiscoverySession.startConversation()` opens the thread, names it from the first line and sends the text. A refused start keeps the draft.
- **Message box:** project, team and Lead menus sit inside it (`Lead/NewChatView.swift`). `ChatDefaults` remembers the Lead and team per project. A picked team brings its own Lead, because Core refuses any other.
- **Sidebar:** new conversation, conversations, handed-over runs and Settings. Teams, CLIs, skills, MCP and notes moved to a Settings window (`Shell/SettingsWindow.swift`, ⌘,). ⌘N starts a conversation and ⇧⌘N opens New Run.
- **The right pane** stays closed for conversations and opens for runs.
- **The design form** waits behind "Soạn bản giao việc" until there is a design to read. The step bar appears at the same moment.
- **A lost Core** now shows while chatting, with "Khởi động lại Core". `WorkspaceModel.coreIsDown` follows the periodic history read, and the conversation reads itself back once Core answers.

Requests to Core and every gate are unchanged. Chat text never counts as approval.

**Found on screen and fixed**
- The hint under the message box could wrap without limit. The split view then grew taller than the window and pushed the sidebar rows out of sight. `DiscoveryLayoutTests` now checks the height.
- macOS restored the settings window in front of the project on launch. Its restoration is now off.

**Verification**
- `swift test` with warnings as errors: 260 + 26 + 164 tests pass.
- The Swift–Rust contract (`--require-i4b`) matches 10/10 scenarios across 101 tests. New cases cover the first message, a refused start and a Core that stops and returns.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- **Screen check** at 1024 × 772, in light and dark mode, with a renamed Release app, a throwaway beta install and CLI doubles. It covered: first launch with Core stopped, folder choice, relaunch, first message, reopening a conversation, design draft, Settings, and stopping then restarting Core.

**Not covered**
- Picking from the project and team menus on screen; the background tools cannot open menus. The team rule has a unit test.
- The run view after a hand-over in the new shell, a real Mac restart and real CLIs.
- `native/beta/install.sh` still tells people to restart Core by hand after a Mac restart. It is now unnecessary but harmless.

## U1 · New Run, goal first · 2026-12-22

Item U1 of [the direction](../../native/plans/NEXT.md). SwiftUI only, with no Core change. It is on `claude/phase-c-mcp-gateway`.

**What changed**
- **Goal first.** The sheet opens on the goal, then the team. "Cách chạy" and "Tùy chọn nâng cao" are folded rows with a one-line summary, for example "Điều phối · test.js · 2 worker sửa 2 tệp".
- **Remembered per project.** `RunDefaults` keeps the preset, mode and test path of the last run Core accepted, in the app's own `UserDefaults`. It never stores the goal, grants, notes or advanced options. A project with no history still starts in rehearsal with "Cách chạy" open.
- **One line per agent.** Each line shows the CLI, model and granted files. "Sửa quyền tệp" opens the existing `AgentGrantEditor` under that agent.
- **Status line.** A fixed line above the buttons says what still stops the run. It replaces the problem list at the end of the form. With several problems it shows the first and a count; the tooltip lists all.
- **Problems open their fold.** A problem inside the advanced options opens them and turns their summary red.
- **Size.** The sheet is 640 × 600. At 680 its buttons fell below a window at the minimum size.

Validation, the submitted job and the plan gate are unchanged. The fold rows are plain buttons because `DisclosureGroup` ignored accessibility presses here.

**Verification**
- `swift test` with warnings as errors: 147 + 26 + 260 tests pass. `RunDefaultsTests` checks that a draft built from defaults submits the same job as the same choices made by hand.
- The Swift–Rust contract (`--require-i4b`) matches 10/10 scenarios across 99 tests. It covers saving defaults after an accepted run and not after a refused one.
- `npm test`: 3425 pass, 0 fail, 12 skipped.
- **Screen check** at 1024 × 772 with a renamed Release app, a throwaway Core and CLI doubles. The first run was set up by hand and reached the plan gate. After an app restart, the second needed only a goal and also reached it. A create refused by Core kept the sheet and the goal.

**Not covered:** light mode, repeating a stopped run on screen, and real CLIs. Tab order and VoiceOver stay deferred until after release.

## Phase C · MCP gateway and Tools settings · 2026-12-20

Branch `claude/phase-c-mcp-gateway` from `b6e77425`. It carries the uncommitted Phase A working tree plus Codex's Phase C work, which stopped mid-task when Codex ran out of tokens. Read the [Phase C notes](../../native/PHASE-C.md). Option A merges B1b standing grants into C3.

- **Settings:** **Công cụ MCP** (`MCPSettingsView`, `MCPServerCard`) appears only when Core negotiates `v1.mcp_inventory` and `v1.mcp_configure`. It imports found declarations or a pasted `mcpServers` entry. It also toggles the server, roles and per-tool grants, stores credentials, authorizes, and sets the 1 to 3 call limit. The grant switch is hidden unless Core reports `standing_eligible`.
- **Core:** every enabling change and every unapproved call goes through a Core-owned macOS dialog. Swift never runs a server or touches the Keychain.
- **Verification:** Rust 418 tests pass, 8 are ignored. Of these, 6 are new run-session tests. Removing the live permission recheck makes two of them fail. Swift 422 tests pass with warnings as errors. The Swift–Rust contract matches 10/10 scenarios across 99 tests. `npm test`, fmt, clippy and `git diff --check` are clean. Run `bash native/setup.sh` first in a fresh worktree, or the pinned TypeScript tests fail.
- **Homebrew Node fix:** beta CI on `0a2cca4f` failed in `test_relocated_typescript` with `Library not loaded: @rpath/libnode.137.dylib`. The TypeScript and test sandboxes only allowed the `node` file itself. [dylibs.rs](../../native/src/dylibs.rs) now walks the runtime's Mach-O load commands and allows reads of each non-system library by exact path. A C fixture with `@rpath` and `@loader_path` reproduces the failure offline. The next CI run (`5cfc2321`) loaded libnode, then failed because Homebrew's OpenSSL could not read `/opt/homebrew/etc/openssl@4/openssl.cnf`. The sandboxes now set `OPENSSL_CONF=/dev/null`, and a test shows that an unreadable config is fatal while `/dev/null` starts. Only CI has a Homebrew Node to confirm the real runtime.
- **Not covered:** a screen check of the Settings page and the live manual acceptance listed in the Phase C notes.

## Phase A working tree on 296698cd

Read the [acceptance notes](../../native/PHASE-A.md) before the historical entries below. New editing runs use isolated checked patches and CLI preflight. Ship can request local branch creation with a Core-owned macOS confirmation. The installed beta and release pins are separate from this candidate.

## B2 · Think–plan–cook surface and team templates · 2026-12-20

Roadmap item B2 from the research branch (`guides/upgrade-roadmap-agent-reference.md`). It is SwiftUI only, on branch `claude/b2-office-surface`. It avoids every file Codex was editing for Phase A in the main checkout, and there is no Core change.

**What changed**
- **Six SDLC steps.** `OmniCore/Run/OfficeStage.swift` folds Core's eight run stages into Think → Plan → Cook → Check → Review → Ship: skill joins Plan, fix joins Cook, and accept becomes Review. `OfficeStage.discovery(snapshot)` places a Lead conversation:
  - talking is Think;
  - a design, approval or team is Plan;
  - a started run is Cook.
- **The bar.** `StageLine` and `StageProgress` now show six marks, with a person glyph at Plan, Review and Ship. The run header uses it as before, and the Lead page shows it under its header.
- **Team templates.** `Config/TeamTemplates.swift` and the "Mẫu đội › Dùng mẫu đội" menu on a new preset offer three templates:
  - Codex dẫn · Claude làm · Codex duyệt;
  - Claude dẫn · Codex + AGY làm · Claude duyệt;
  - Một CLI · Codex.

  Templates fill roles, CLIs and edit permission for workers; models and effort stay at the CLI default. A template stays listed but disabled, with the reason, when a CLI is not ready or when the template's Lead differs from the conversation Lead. Applying one suggests a valid preset name and notes that each worker still needs its main file.

**Limits:**
- Core needs exact editor paths and a test file, so templates cannot reach "goal only, under 60 s" until A2 lands.
- Skills are not pre-wired, because pins are made in the terminal.
- There is no default budget (owner decision 2026-12-19).
- Quick model swaps on the team bar wait for Codex's edits to `TeamReviewView` and `CoreNewRunSheet`.

**Stage 1 of the split Subagent workspace** (`guides/subagent-workspace-ui-spec.md` on the research branch, added to B2 on 2026-12-20). SwiftUI only.
- On a run's AI Lead tab, the inspector column becomes the **Subagents pane** (`Lead/SubagentsPane.swift`), with a "Subagents | Lead" switch. Lead shows the old `LeadInspector`.
- **The roster** (`Lead/SubagentRoster.swift`) groups cards as Cần bạn, Đang chạy, Xong, Lỗi / Dừng.
  - Cần bạn is pinned first and holds tasks with a worker question or a review finding.
  - Each row shows: a role avatar with the provider initial, the name, the task and status, the observed CLI and model, and a timer.
- **The timer** ticks locally from the time of the latest attempt's `started_seq` event in the loaded log. A settled attempt shows `elapsed_ms`, and a reused checkpoint shows "—". When the start event is not loaded, the timer shows nothing rather than a guess.
- **The detail view opens in place.** It has back, the name and route, the unchanged `AgentCardRow` (so Codex's isolated-proposal rows show there), and the agent's own log events. The left thread never moves.
- **The thread** (`ConversationView`) folds the full cards into `Lead/DelegationCluster.swift`: one "A, B và C đã cập nhật" line that expands to one line per agent, each opening the detail view.
  - The legacy Lead view, used without `v1.conversation`, keeps the full cards.
  - `AgentCards.swift` is untouched; the detail view repeats its small proposal, receipt and dialogue filters.
- **Not in Stage 1:**
  - streaming narrative, grouped command and read blocks, and `Thinking…` (Stage 2 / D1, which needs Core);
  - the autonomy badge (B1);
  - Diff and Graph tabs in the pane (A1).
- **Screen check:** a copy of the finished I5B `live2` run (one worker failed, one completed) on a scratch Core with CLI doubles, at 1024 × 772 with the sidebar.
  - Groups, timers (0:34, 0:04), full routes, the cluster, the rail opening the detail view, back, and the Lead switch all behaved correctly.
  - Before fixing, the routes were cut off and the detail view sat at the bottom; both are fixed.

**Verification**
- Swift: 133 + 26 + 249 tests with warnings as errors (`StageLineTests` 6, `TeamTemplateTests` 4, `SubagentRosterTests` 5); the contract test passes.
- Screen check in the scratch trial app:
  - the Lead page shows "Think · bước 1 trên 6 · tiếp theo Plan" and the sidebar stays in place;
  - the template menu listed the two Claude templates as disabled ("Claude Code chưa đăng nhập");
  - the Codex template filled "Chỉ Codex" and blocked saving until the worker had a main file, then Core saved it.
- The pull-down menu needs foreground control, which the owner approved for that step.

## CLI check page and model picker · 2026-12-20

Owner decisions (interview 2026-12-20):
- A "Kiểm tra CLI" page replaces "Nhà cung cấp".
- Sign-in runs in Terminal.
- Models come only from the list the CLI returns.
- Core owns the checks and the catalog cache (approach A).
- Effort is chosen next to the model, from that model's levels.

Spec and plan: `.omni/sdlc/design-spec.md` and `todo.md`, both gitignored.

**What changed**
- **Kiểm tra CLI.** `Config/CLICheckView.swift` has one section per CLI: Codex, Claude Code, Antigravity.
  - States: ready, signed out, not installed, unknown.
  - Each section has the install page, the sign-in guide, "Đăng nhập trong Terminal" and a model list you can expand. The list shows each model's efforts, the scan time and source, and "Quét lại".
  - The page opens by itself on a project's first launch (`CLICheckText.opensFirst`). The sidebar shows a warning when a CLI the loaded preset uses is not ready (`needsAttention`).
- **Sign-in.** `SignInLauncher` writes a 0700 `.command` that runs only fixed argv words (`[a-z-]+`) and opens it in Terminal. It was not clicked in the screen check, because it would run the real `claude auth login`.
- **Pickers.** `Config/ModelPicker.swift` (`CatalogModelPicker`) handles the Lead, Worker and Reviewer in Đội & preset, each fallback CLI, and the discovery start screen.
  - Choices are "Mặc định của CLI" plus the catalog models; free text is not allowed. Effort offers the model's default plus its levels.
  - When a saved choice is no longer listed, the picker shows it as "· không dùng được" with a red line, and the save bar blocks saving.
  - Changing the model keeps the effort only if the new model allows it.
- **Lead and team review.** The discovery thread stores the Lead effort. Thread rows, the inspector and the composer show "CLI · model (effort)". Team review blocks proposing a preset with a stale choice and offers "Sửa preset".
- **Old Core.** `supportsCLICheck` and `supportsModelCatalog` gate everything. Without them the app keeps the Nhà cung cấp page and the free-text model field.

**Sidebar regression found and fixed.** In the screen check, the catalog pickers on the discovery start screen narrowed the sidebar by about 11 pt. A `Form` wrapper, and later the fixed-size popups, reached the split view. The picker stack now sets `frame(minWidth: 0, idealWidth: 320, maxWidth: .infinity)`. After rebuilding, the sidebar sat at its normal place with the pickers both empty and filled.

**Screen check** (scratch Core with C doubles, renamed trial app `dev.omni.native.clitest`). Passed:
- first-launch auto-open, and none on the second launch;
- the three states;
- the model list expanding and rescanning;
- the sidebar warning with preset Pool;
- picker options;
- effort reset on a model change;
- the stale-effort block, then a successful save after fixing it;
- discovery start pickers and the provider reset;
- the thread stored with effort "high" (read back over RPC), and its labels.

The team-review warning is covered by unit tests only, because it needs an approved design.

**Not done:** the live read-only check on the owner's Mac, and P16 qualification of the effort flags. Testers get the new Core only after a pin rotation.

## Beta launch window and in-app updates · 2026-12-19

The beta bundle (`dev.omni.native.beta`) no longer shows the sample preview.
- **Launch window.** `LaunchStart.resolve` picks launch variables, the sample, or the project picker. The beta's main window is `ProjectStartView`: a short text and a Mở dự án… button. It opens the folder picker once on appear and dismisses itself when a project opens. Choosing a folder was not screen-checked, because the background picker ignores Go to Folder. Other builds keep the sample.
- **Updates.** `OmniUI/Update/BetaUpdater.swift` reads the repository's `beta-<build>` prereleases and validates `update.json`. It downloads and checks the zip, runs the package's `install.sh --check`, and hands over to `install.sh --after-app-exit PID --open`.
- **Prompts.** `UpdatePrompt` shows the NSAlert dialogs: a quiet check three seconds after launch, **OmniNative › Kiểm tra cập nhật…**, and the error left by a failed update.
- **Build number.** The installed build is `CFBundleVersion`, set by `native/scripts/beta.py`.
- **Tests and checks.** `BetaUpdaterTests` (7) and `LaunchStartTests` (4). The full suite passes, 115 + 26 + 231, with warnings as errors. Screen-checked in a scratch home: the start view and picker, the update offer from build 100 to 200, and the up-to-date message. See [native/BETA.md](../../native/BETA.md).

## Discovery page squeezed the sidebar · 2026-12-19

**Found** during the P16 desktop check on Core `22d4effe`. At the default 1024 × 772 window, opening "Trao đổi với Lead" and showing the sidebar pushed the split view past the window. The sidebar was clipped on the left, and the inspector on the right. Selecting a run looked normal.

**Cause.** `c3d4702f` was already on this branch through I1. It bounded the page's minimum width, but the provider picker on the start screen still forced the column wider. `Picker` with `.segmented` style is an AppKit segmented control: with its label it needs about 540 pt and cannot shrink. The split view then grew past the 1024 pt window; in a test window it reached 1243 pt. AppKit also saved that state ("NSSplitView Subview Frames"), so later launches restored the overflow, even on threads that do not show the picker.

**Fix.** The picker hides its own label (the "Chọn CLI Lead" group title names it, and the accessibility label stays). A `ViewThatFits` falls back to a menu picker when even the three segments do not fit.

**Verification**
- New `DiscoveryLayoutTests.startScreenKeepsTheRunWindowAtItsMinimumWidth` lays out the run window's three columns around the page in a 1024 pt window. The window keeps 1024 pt; with the old picker it grows to 1243 pt.
- `swift build --build-tests -Xswiftc -warnings-as-errors` reported 0 warnings. `swift test` passed 104 + 26 + 231 tests.
- The Release `xcodebuild` succeeded with signing off and bundle `dev.omni.native.emptyresize`. Executable SHA-256: `213fdb671f23a36babe7feadd86c5aa1c41352c2a03a2feee61e671b1c2705e2`.
- **Screen check.** The app ran against Core `22d4effe` on the upgraded P16 fixture with saved split positions cleared. At 1024 pt, Discovery with the sidebar shown laid out as sidebar 0–240, detail 240–684 and inspector 684–1024, with nothing clipped. Switching between run #1 and Discovery kept that layout, and AppKit saved a 240 + 1024 pt split.

**Known limit.** A Mac that already saved the overflowing split state with an earlier build keeps restoring it on Discovery at 1024 pt with the sidebar shown. Clearing the saved split frames for the bundle recovers it; other recovery paths were not tested. The run page is not affected.

## Empty window wording and resize check · 2026-12-19

**What changed.** A window whose project already has runs, with none selected, no longer says "Chưa có run".
- The main pane now says "Chưa chọn run". Its description asks you to pick a run in the sidebar, talk to the CLI Lead or create a new run.
- The inspector also says "Chưa chọn run".
- A project with no runs keeps "Chưa có run" and its existing description.
- `RunWindow.emptyRunState(hasRuns:discovery:)` chooses the wording, keyed on whether the workspace history is empty. `ShellStatusTests.emptyWindowAsksForAChoiceWhenRunsExist` covers it.
- The sidebar's "Chưa có run nào." row is unchanged. It only appears for a project that has no runs.

**Verification**
- `swift build --build-tests -Xswiftc -warnings-as-errors` reported 0 warnings.
- `swift test` passed 103 + 26 + 231 tests.
- The Release `xcodebuild` succeeded with signing off and bundle `dev.omni.native.emptyresize`. Executable SHA-256: `cea902b7ea49e191e6b01cf06ea4b92b0050e68a89d29d27c35aa4ebdd2847b4`.

**Screen check**
- **Setup.** The app ran against Core `62985616…` from the I5B package on an isolated offline fixture (`prepare.py small`, CLI double, no real CLI). One run waited at the plan gate. The window was driven in the background.

| Item | Result |
| --- | --- |
| Launch with runs and no selection | Pass. The main pane and the inspector both say "Chưa chọn run", with "Trao đổi với Lead" and "Run mới…". |
| Second window (File › New › Omni window) | Pass. Same wording. |
| Resize without a selection | Pass. Window widths 1024 → 1440 (Zoom) → 1202 → 1198 → minimum each settled exactly, with no growth. The minimum width is 1024. Below 1200 pt the sidebar hides; showing it at 1024 pt keeps the window at 1024 pt. |
| Resize with run #1 selected | Pass. At 1024 pt with the sidebar and inspector open, the Tasks and AI Lead tabs fit without shifting or clipping, and the toolbar keeps every control. Zoom to 1440 and back to 1024 settled exactly. |

- **Animation.** One capture taken while the sidebar was sliding in showed clipped inspector text. The settled frame was correct.
- **Not covered on screen.**
  - The no-runs wording, which the test covers.
  - Discovery at narrow widths, which was checked on 2026-12-18.
  - Keyboard access and VoiceOver, which are deferred.
- **Cleanup.** The fixture run was cancelled after the check, Core stopped and its socket was removed.

## Run Budget · SwiftUI · 2026-12-19

### Integration · `codex/run-budget-integration`

The integration combines Core `402c9113`, this SwiftUI work (`d1c2eb20`) and the I6 resolution `884a6d9d`. It is a pending merge, not yet committed. The Rust sources, tests and `Cargo.*` match `402c9113` exactly. Changes made during integration:
- **Approval** (`RustSession.requireApprovable`) now also refuses a missing or unreadable run policy, any gate that differs from the run's normalized policy, and a budgeted gate outside the bounds of the current connection after a reconnect.
- **Replays.** `retryOutstanding` checks the full policy of the assembly with the saved digest for both `design_start_plan` replay entry points. This replaces the budget-only check in `retryStartPlan`.
- **Counters.** `RunBudgetUsage.matches` bounds the counters before any arithmetic, so oversized counters mark the report malformed instead of trapping.
- **Tests.**
  - New mock cases: `approvalRejectsMissingOrUnreadableRunAndNarrowerConnection` and `reportRejectsOverflowWithoutLosingOtherUsage`.
  - New real-Core case `routingPreservesZeroRetriesThroughPlanApprovalGate` for `v1.team_route`. It uses one rule per worker, like Core's contract case. A single rule selected only Backend, and the P15 Lead double then failed the run with "Unknown task worker".
  - A trailing blank line was dropped from `RustRunBudgetTests.swift`.

Verified on the integrated working tree. Core `ada213836075d49e02ecea7e59489b9d45f00ffa93a82ac904f49bc1bc5e8bdb` was built offline from it.

| Check | Result |
| --- | --- |
| Rust | fmt and release Clippy (`-D warnings`) passed. The six I6 sign-in regressions passed 3/3 per command. The release suite passed 354 tests with 0 failures and 8 ignored. 28 Python support tests passed. |
| Swift | Strict build with 0 warnings. `swift test` passed 359 tests (102+26+231). |
| Contract `--require-i4b` | Exit 0. P15B 10/10 across 97 passing tests, I3 8/8, I4B 6/6, `RustRunBudgetTests` 8/8 |
| `LegacyCoreRunBudgetTests` (I6 Core `a714867d…`) | 1/1 passed |
| Release `xcodebuild`, signing off | Succeeded. Executable `2d45677cca8c38c408fad0664e006d89f2228b58d4fa39303fadb076a6ee318b` |
| `npm test`, normal and loaded runs | 3,437 tests each: 3,425 passed, 12 skipped, 0 failed |
| `git diff --check`, `git diff --cached --check` | Clean |

**Uncommitted, for review.** Branch `codex/run-budget-ui` from `402c9113` (`codex/worker-i4-integration`), worktree `~/.codex/worktrees/run-budget-ui`. Only `apps/macos/` changed. Rust, contract runners, fixtures and pins are untouched. No live provider, GUI automation, I5B, merge or commit. The spec is `native/target/budget/Run-Budget-SwiftUI.md`, with the [Run budget](../../native/LEAD-EXECUTION.md#run-budget) contract.

### What changed

- **Wire.** `CoreIPC.RunBudget` (`max_calls`, `max_auto_retries`) is a new optional `ExecutionPolicy.runBudget`. It is omitted when off, and zero retries is kept as 0.
  - Decoding is strict but never fatal. A null, a missing field, a fraction, an overflow, a string or an unknown field keeps the run readable.
  - The raw value stays visible (for example `run_budget={maxCalls=1}`), and `isRepresentable` blocks approval, retry and resubmission.
  - `isValid`, `submitted`, `normalized` and `matchesReview` include the budget, so a gate without it, or with other numbers, never matches the review.
- **Per-connection support.**
  - `Health.runBudgetCapabilities` and `WorkerSupport.runBudget` take the advertised bounds intersected with Core v1 (calls 1–1024, retries 0–1024). They also need `v1.execution_report`.
  - A missing, malformed, wrong-version or incoherent capability turns the controls off.
  - It also makes `issues()` refuse any budgeted write and name the kept limits. Nothing is clamped, stripped or raised.
  - Support is rebuilt from each connection's health.
- **Every write path.**
  - `v1.start` (New Run), `v1.team_route` and `v1.team_propose`, `design_start_plan` and retries already go through `WorkerSupport.issues`. `design_start_plan` stays digest-only, and the app injects no policy there.
  - Key replays after an uncertain reply now recheck the connection before resending: `retryRun` with a pending child and `retryStartPlan`.
  - Plan approval (`requireApprovable`) refuses an unrepresentable policy, a gate that differs from the run's stored policy, and a budgeted gate on a connection without support. Requesting changes or cancelling still works.
- **Editor.** `ExecutionPolicySection` is shared by New Run and Team Review. It has an opt-in toggle, "Ngân sách toàn run", off by default, with separate controls:
  - "Tổng lượt gọi mô hình" and "Số lần tự thử lại", each a text field plus a stepper. Typed values are kept exactly.
  - Notes on what shares the allowance and what is outside it, and on how retries are charged.
- **Review.** `ExecutionPolicySummary` (Team Review, plan approval, plan inspector and run tasks) shows both exact integers, for example "0 (không tự thử lại)". It adds a note that planning already reserved calls before approval.
- **Usage.** `ExecutionReport.runBudget` reads Core's `calls_reserved`, `remaining_calls`, `auto_retries_reserved` and `remaining_auto_retries`, shown beside the limits.
  - Missing counters show "chưa biết".
  - Malformed or inconsistent counters show "không đọc được". Inconsistent means reserved plus remaining does not equal the limit, or a value is negative.
  - Nothing is inferred from calls or events.
- **Failures.**
  - `run_call_limit` and `auto_retry_limit` have distinct Vietnamese messages and task reasons. Each says it is a local limit and not account quota, sign-in or the W5 per-dispatch limit.
  - Both are in `WorkerText.policyRefusals` and the new `limitRefusals`.
  - The retry pane makes "Run mới với giới hạn khác…" primary, with editable prefilled settings and a fresh review. It explains that a retry child gets fresh counters but the same limits.

### Verification

Core `0f8df9ac8a259801374215fbd7105160361fc9f926098168b93f0690c4572004`, built offline from this worktree's unchanged `native/`. macOS 26.6.2 arm64. Checks ran one at a time.

| Check | Result |
| --- | --- |
| `swift build --build-tests -Xswiftc -warnings-as-errors` | 0 warnings |
| `swift test` | 356 passed (102+26+228). Real-Core suites skip without `OMNI_CONTRACT_NATIVE` |
| `bash native/test-swift-contract.sh --require-i4b apps/macos/OmniKit` | Exit 0. P15B 10/10 across 96 passing tests, I3 8/8, I4B 6/6, `RustRunBudgetTests` 7/7 |
| `LegacyCoreRunBudgetTests` with `OMNI_RUN_BUDGET_LEGACY_CORE` = I6 Core `a714867d…` | 1/1 passed |
| Release `xcodebuild` (`CODE_SIGNING_ALLOWED=NO`, `native/target/desktop-budget`) | Succeeded. Executable `3cea6b2260fa33bfab40e6fa37d4a3d9b6e542b7c2bedc309431eecdd8fbeaca` |
| `npm test`, normal and loaded runs | 3,437 tests each: 3,424 passed, 13 skipped, 0 failed |
| `git diff --check` | Clean |

**Real Core with isolated doubles (`RustRunBudgetTests`).**

| Case | Observed |
| --- | --- |
| Health | v1 bounds 1–1024 and 0–1024. Invalid budgets are refused locally, with zero CLI launches. |
| `w5-claude`, isolated, task context, no fallback, four calls per editor, 10 calls and 0 retries | 1 call reserved at the plan gate. Tasks used 4+4, review took the tenth, and the run reached `awaiting_human` with 0 calls and 0 retries left. A SIGKILL and relaunch kept the counters exactly. Project unchanged. |
| Same with 9 calls | Both tasks completed, then `run_call_limit` with 9 reserved and 1 blocked. No replan. |
| `sum`, Backend as fallback for B, 6 calls and 0 retries | `auto_retry_limit` with 3 reserved, task A completed once, no replan. An explicit retry child kept 6/0, restored the plan without a Lead call (0 reserved, 6 left), and the parent's counters were unchanged. |
| `sum`, 6 calls and 1 retry | One replan. A ran once and B twice, 6 calls in all, `awaiting_human`. |
| Key replay | The same key returned the same run (`replayed`). The same key with 7 calls was refused. One run and one Lead launch. |
| Team Review → `design_start_plan`, two windows | The budget is in the assembly. Changing it changed the digest, and the stale window could not start the old digest. The gate carried 2/0. One approval succeeded and the second window's was refused. `run_call_limit` with 2 reserved and one editor launched. |
| I6 Core (legacy) | No `run_budget_capabilities`. New Run refused with the kept limits, and history stayed empty with 0 launches. A raw budgeted `v1.start` was refused by that Core. The same draft without a budget started normally. |

**Mock-only.**
- `RunBudgetTests` (9): omitted versus zero, the exact round trip, the boundaries, malformed stored budgets, capability downgrade, reconnect, future and narrowed bounds, approval mismatch, retry retention and refusal, wording and report counters.
- `RunBudgetPresentationTests` (4): summary rows, usage rows, the retry note, and the editor and summary in the narrow detail column, with and without support.

### Not covered, limits and Core needs

- No desktop walkthrough, VoiceOver, keyboard pass or live qualification. Tab, Shift-Tab and VoiceOver remain deferred until after release.
- The two-window case is client-level (two `RustSession`s and two Discovery sessions), not two app windows.
- `v1.team_route` now has a real-Core case (integration above).
- Swift's `JSONDecoder` may accept an integral float such as `1.0`, which Core's serde rejects. Core never emits one.
- **Core needs:**
  - Chat refused by the budget only returns the generic "Lead could not answer this message." with no code, so the desktop cannot name the budget there.
- The new `LegacyCoreRunBudgetTests` lives outside the contract runner's `Rust…Tests` filter, because the runner treats a skipped case as a failure.

## I4 recheck · Lock fix and exact limits · 2026-12-18

`codex/worker-i4-integration` now sits at merge `c6c65dff` (tree `563fff1b`).
- It fast-forwarded to the Core writer-lock fix `2136c921`.
- It merged the desktop exact-limit fix `9ed88fad`.
- The two touch separate trees.
- Against `3.2.0` (`7d4ded53`), `git merge-tree` still reports the [same five files](../../native/plans/workers/INTEGRATION-MERGE.md).

Every step ran in order on one machine (macOS 26.6.2 arm64), with no overlapping checks.

| Check | Result |
| --- | --- |
| Rust | `cargo fmt --check` and release Clippy with warnings denied passed. The lock regression `service::restart_can_lock_while_a_forked_provider_has_not_execed` passed. The two-thread release suite passed 341 tests with 0 failures and 8 ignored. |
| Swift | The strict test build had zero warnings. `swift test` passed 335 tests (98+26+211). `--require-i4b` matched P15B 10/10 across 89 tests. |
| Support | 28 Python support tests passed. `npm test` passed 3,425 tests with 12 skipped and 0 failures. |
| Readiness | All five modes ran on Core `3597904d…`, unchanged from start to end. The prior reference was `5e8ac86f…`.<br>• **stress:** 21 of 21 passed.<br>• **storage:** eight bodies (1,761,360 bytes) survived restore, and replay made no calls.<br>• **profiles:** Unicode search hit p95 was 12.2 ms at 5,000 steps and 49.7 ms at 20,000.<br>• **soak:** 600 s, 10 runs reached human review, 200 cancellations, no findings or timeouts, health p95 0.47 ms.<br>• **candidate:** 12 P15 checks passed with no leaked children or sockets.<br>`distribution_ready` stays false: desktop checks, signing, notarization and release approval are open. |

The new frozen copy is `native/target/i4c-c6c65dff` (manifest `db7b64f2…`). It is ignored build output, local to this Mac.
- Core is `3597904d…`. The Release app executable is `3f037515…`, built with `CODE_SIGNING_ALLOWED=NO` and bundle identifier `dev.omni.native.i4cc6c65dff`.
- It uses the reviewed `-DP15` double `42362165…`. A local rebuild of the unchanged `recovery.c` produced different bytes, so the reviewed file was copied instead.
- The scripts and policies match `i4c-364700c6` byte for byte. `check.py` passed all four cases.

The desktop check ran on the pages case:
- The plan review shows "Giới hạn đầu vào: 9.622 byte".
- A SIGTERM to the test Core, then an immediate relaunch on the same home, acquired the lock without "Another Core owns this data directory". The app reconnected by itself.
- The interrupted run read in Vietnamese. One "Chạy lại run" made one child that kept 9,622 bytes, six calls and three pins. Its review also read "9.622 byte".
- After approval in the app, both tasks reported compaction at `awaiting_human`.
- Cleanup: no socket remained, no provider child survived, the project was unchanged and no private body appeared in logs.

**Deferred by the owner until after release:** Tab, Shift-Tab and VoiceOver. Do not count them as open I4 work.

Still open: resizing on this pair, the "Chưa có run" copy for a window without a selection, I5 live qualification, the I6 target merge and P16 review.

## I4C · Frozen pair walkthrough · 2026-12-18

This walkthrough followed the [I4C handoff](../../native/plans/workers/I4C-handoff.md) on `codex/worker-i4-integration` at `364700c6`. It used the local frozen copy `native/target/i4c-364700c6`.
- The manifest hashed to `898ebbe5…`. Core was `49ad7e02…`, the app executable `e921347e…` and the `-DP15` double `42362165…`. All matched the table before and after.
- `check.py` passed all four CLI cases.
- Each case ran in a home made by `prepare.py`, with `env.json` as the entire environment. No live provider was used, and no candidate was accepted, exported or applied.
- The app was driven in the background through accessibility. Full-screen input was used only for the folder chooser and shortcuts.

The [Core restart lock change](../../native/HANDOFF.md) on `codex/core-restart-lock` is not in this pair. During this walkthrough, every restart after a SIGTERM to the test Core succeeded. The desktop needs no change for that lock. Qualify the desktop again on the next integrated binary.

| Case | Result |
| --- | --- |
| small `w5-claude` | **Pass.** The New Run policy was built in the sheet.<br>No CLI ran before the explicit version check, and each check ran each CLI once. "Tạo run" stayed disabled until both editor CLIs were pinned.<br>The gate policy matched `worker-tools.json` field by field, and all ten review rows were correct. Approved in the app.<br>Reached `awaiting_human` with two distinct isolation digests, the same as Core. Diffs loaded only on opening. |
| small `w5-read-denied` | **Pass.** Submitted through CLI with the same policy, because the New Run sheet starts fresh. Approved in the app.<br>`worker_tool_denied` reads in Vietnamese with "Core không tự chạy lại". There was no retry and no project write. |
| pages `w5-w6` | **Pass after the fix below.** Seeded with the handoff snippet (9,622 bytes, 6 calls, three pins).<br>Both tasks ran six calls. "Ngữ cảnh đã rút gọn" lists both tasks and notes that omitted bytes are not counted again. |
| large `w5-w7-large` | **Pass.** Four receipts of 215 KiB (above 200,000 bytes): two on the tasks and two on the merged proposals. Their hashes match Core's events.<br>Quitting and reopening the app showed the same hashes. No private body appeared in Core or app logs. |
| Reconnect, retry and windows | **Pass.**<br>• Killing the test Core shows "Mất kết nối… đang kết nối lại", keeps choices and disables commands. Restarting Core reconnects without a click.<br>• The interrupted run reads in Vietnamese. One "Chạy lại run" made one child that kept the reviewed policy.<br>• Cancelling from window 2 closed window 1's open cancel question and cancelled only that run.<br>• `project2` opened in a new window with no runs, and the sidebar switched back.<br>• ⇧⌘N and Escape open and close New Run. |
| Tab, Shift-Tab, VoiceOver, resizing | **Deferred or untested.**<br>• Tab, Shift-Tab and VoiceOver are deferred by the owner until after release.<br>• Resizing was not repeated on this pair. |

Fixed after the walkthrough on `codex/worker-ui-integration`, outside the frozen pair:

- **A reviewed input limit read rounded.** `ExecutionText.bytes` rounds to whole KiB, so the gate showed 9,622 bytes as "9 KiB" and the person could not confirm the reviewed value. `ExecutionText.exactBytes` keeps whole KiB and MiB short and shows other values in full, for example "9.622 byte". It is used in three places: the review summary, the New Run picker (which keeps a loaded odd value) and the retry note on an input-limit stop. Measured sizes keep the rounded `bytes`. Covered by `ReviewedByteLimitTests`. The I3 summary test missed this because its fixture used 64 KiB.

Still open: a window with runs but no selection says "Chưa có run", both at launch and in a second window.

Checks after the fix:
- The strict Swift build passed.
- `swift test` passed 328 tests (98+26+204).
- `--require-p4` matched P15B 10/10 across 83 tests, and `RustWorkerPolicyTests` passed.

## I4C · Screen check of the I3 desktop · 2026-12-18

Release app built from `a4ff9c06` plus the fixes below. It ran as a renamed copy (`dev.omni.native.i4ctest`) on a private `OMNI_NATIVE_HOME` under `/private/tmp/omx-i4c`, against release Core `251c5231` (SHA-256 prefix `a291ed957f7060f3`). CLI doubles came from `native/tests/fixtures/recovery.c -DP15`, with `--version` reporting "offline 1.0". No real CLI, credential or paid call was used. The window was driven through accessibility in the background, and with full-screen input for keystrokes, pop-up menus and the folder chooser. I4A and I4B have not run yet, so repeat this on the integrated pair.

| Item | Result |
| --- | --- |
| Worker policy editor in New Run | Pass after a fix. With a Core that advertises all four features, the workspace menu offers snapshot, own Git worktree and isolated. Turning on worker tools shows the pin rows. "Tạo run" stays disabled until Claude Code and Antigravity CLI, the editing workers' CLIs, are pinned. Storage, rollback and event-limit notes read correctly. |
| Explicit version check | Pass. Opening and editing the sheet launched no CLI (0 launches per double). Each "Kiểm tra phiên bản" ran every CLI once. Rows show "Có thể ghim “offline 1.0”" and, once pinned, "khớp lần kiểm tra". |
| Plan review | Pass. Core stored isolated, task context, 4 calls, 60 s, pins for `agy` and `claude`, and artifacts. The gate summary showed all ten rows verbatim. No worker ran before approval. |
| Keyboard | Partial. The sheet opens with focus in the goal. ⌘↩ creates the run. ↓ and Return choose in a pop-up menu. With macOS "Keyboard navigation" off on the test Mac, Tab cycles text fields only. Tab through every control was not checked. Esc on a sheet could not be sent in the background. |
| Reconnect | Pass. With Core stopped, the plan pane says commands need Core, choices are kept and approval is disabled. After restart the app reconnects by itself. The run shows as interrupted, and "Chạy lại run" creates child #2 with the identical policy at the plan gate. |
| Two windows | Pass after a fix. Both windows on run #3. Cancelling from window 2 updates window 1: the plan banner goes away, pause and cancel are disabled, and its open cancel question closes. |
| Project switching | Pass. "Mở dự án…" opens `project2` in a new window with no runs, and "Dự án khác" lists `project` with 3 runs. Choosing it there switches the window back with its history. |
| VoiceOver | Not checked. Toolbar, sidebar and sheet buttons carry Vietnamese labels in the accessibility tree. The background tool shows no title for switch toggles and the team pop-up. Whether VoiceOver reads their visible labels needs VoiceOver itself. In-process inspection returned no SwiftUI elements. Reading another app's tree needs an Accessibility grant, which was not given. |

Fixed during the check, with tests:

- **Pin rows drawn over the per-CLI limit pickers.** Both loops in one Form section used the plain `Runtime` as identity, so SwiftUI swapped rows ("Claude Code / Có thể ghim" where "Tối đa cho Claude Code" belonged). Rows now use `limitRowID` and `pinRowID` (`WorkerPolicyRowIdentityTests`). Checked again on screen.
- **English Core text.** `service_interrupted` now reads "Core đã dừng trước khi run này xong…". The reply "Run is not active" to pause, resume or cancel now reads "Run này không còn chạy…". Other Core replies stay verbatim (`CoreTextTranslationTests`).
- **Stale cancel question.** "Hủy run này?" stayed open after the run ended, and confirming it showed the raw error. It now closes when the run stops being active. Checked across two windows.

Not fixed: a new window says "Chưa có run" while the project has runs but none is selected. Treat the copy as a design follow-up.

## I3 · Worker workspace integration · 2026-12-18

**Worktree** `/Users/ben/.codex/worktrees/worker-ui-integration/omni-coder-kit`, branch `codex/worker-ui-integration`, HEAD `251c5231`. I1 (`5ab665a7`, 44 files) and I2 (`251c5231`, 23 files) were committed by the owner during this work, on top of W8 `2dff5b02`. I3 is the commit that adds this section: 19 modified sources and 4 new files under `apps/macos/OmniKit`, plus this handoff. Read the [I2 contract](../../native/WORKER-IPC.md) and the [I3 assignment](../../native/plans/workers/I3-desktop.md) first.

### What changed

- **Decoding.** Before the change, the RPC decoder rejected `v1.run` and `v1.snapshot` of `worker-snapshot.json` at `execution_policy.workspace` (reproduced first, `invalidResponse`). `ExecutionPolicy` now reads `isolated`, `worker_tools` (`versions`, `max_calls`, `timeout_seconds`) and `worker_artifacts`. An unknown workspace becomes `.unknown(raw)`, never snapshot. Unknown fields and unknown `order` or `worker_context` values are kept in `unrecognized`. The run stays readable; `isRepresentable` is false, and approval, retry and resubmission are blocked with a Vietnamese reason. Pins compare by UTF-8 bytes. `submitted` drops an empty provider map, the snapshot workspace and `worker_artifacts: false`. `normalized` and `matchesReview` compare against Core's stored form (serde fills order, parallelism, provider limits and context).
- **Capabilities.** `Health.workerCapabilities` is optional. A malformed object never fails health; it sets `workerCapabilitiesMalformed`. `WorkerSupport` (in `WorkerPolicy.swift`) is rebuilt from each connection's health. It requires capability version 1, treats features and providers as sets, ignores unknown entries, clamps advertised bounds to Core's static ranges, and still requires the method names. Isolation needs `v1.execution_report`, `v1.task_workspaces`, `v1.task_diff` and `isolated_workspace`. Worker tools also need `worker_tools`, `v1.probe`, coherent call, timeout and version bounds, and a provider list. Artifacts also need `worker_artifacts`. Without the object, scheduling and Git worktrees keep their old method checks. `issues(policy, team:)` lists every reason in Vietnamese. With a team it also requires a pin for each editing worker's CLI and each named replacement.
- **Checks at every write.** `createRun`, `retryJob`, `teamPropose`, `teamRoute` and `DiscoverySession.startPlan` use the same check. Routing has no team yet, so the returned assembly is checked with its own team before `v1.design_start_plan`. Plan approval is refused for a gate policy that cannot be represented; requesting changes and cancelling still work. Identical retries keep their key. Nothing is resent on reconnect.
- **Editor.** `ExecutionPolicySection` (New Run sheet and team review) keeps everything off by default. It offers isolation, tools and artifacts only when advertised, and keeps a loaded value in its picker. Pins come only from the "Kiểm tra phiên bản" button (`WorkspaceModel.checkWorkerVersions`). The check is bound to the health pid and dropped for another connection. A pin requires `available` and `worker_pin_eligible` both true, a CLI in the provider list and a valid pin. The exact string is stored. Rendering, reconnect, the passive registry and routing never probe. The section separates the context limit, storage and rollback, and event and review limits. `ExecutionPolicySummary` shows workspace, context, pins verbatim, calls, timeout and the artifact choice before approval. The team review uses `matchesReview`, so a changed pin needs a new preview.
- **Evidence.** `TaskWorkspace.isolationDigest`, `UsageAttempt.compaction` (shown separately, never added to totals) and `Event.artifactReceipt` (only `sha256` and `bytes` from `task_completed` and `proposal`). Receipts collect in `DesktopState.artifactReceipts` and show on task cards and in usage. Diffs are still fetched on demand and never cached.
- **Failures.** `worker_tools_unavailable`, `worker_tool_denied`, `worker_tool_limit`, `worker_context_limit` and `workspace_failed` each say, in Vietnamese, what they are not (quota or sign-in) and ask for a new reviewed run. After any of them the retry pane makes "Run mới với lịch khác…" (or "…giới hạn khác…") primary and demotes the plain retry without ⌘↩. `retryPolicyIssues` explains why the connected Core cannot take the stored policy again.

### Verification

Core: release `omni-core` built offline from `251c5231` with a clean `native/`, SHA-256 `a291ed957f7060f3c50f10a697881eba3979967139215f7dcd641bd512ce31b6`, the same as the I2 record.

| Check | Result |
| --- | --- |
| `swift build --build-tests -Xswiftc -warnings-as-errors` | 0 warnings |
| `swift test` without Core | 325 passed (96 + 26 + 203), Rust suites skipped |
| `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p4 apps/macos/OmniKit` | P15B 10/10 across 83 passing tests, 0 failures. Nine Lead suites: RetryPolicy 7, Execution 6, Discovery 6, DiscoveryWindow 4, DesignReview 4, TeamWindow 2, Thread 4, WorkerDialogue 4, ContinuityWindow 2. |
| `RustWorkerPolicyTests` in that run | 4 tests, 7 cases, all passed: `healthIsPassiveAndPinsComeOnlyFromAnExplicitCheck`, `policyIsReviewedAtThePlanGateAndCancelled` × 4 policies, `retryKeepsTheReviewedPolicyAndOlderConnectionsOnlyRead`, `assemblyIsVerifiedBeforeThePlanStarts` |
| Release `xcodebuild` (signing off) | Succeeded. Executable SHA-256 `cba286c8ac5b1a735ce98d491dc3e274083c63360cadea67584ab9822a45b8a9` |
| `npm test` | 3437 tests: 3425 passed, 12 skipped, 0 failed |
| `git diff --check`, `git diff --cached --check` | Clean |

New offline suites: `WorkerPolicyDecodingTests` (the recorded snapshot, and all four policies as run and as snapshot, in gate, graph, assembly and report, with a snake_case round trip and underscore task IDs); `WorkerSupportTests` (published, missing, partial, wrong-version and malformed capabilities, missing methods, editor and replacement pin coverage, bounds, long, multiline, control, multibyte and NFC/NFD pins, probe eligibility, unknown CLI rows, stale pid); `WorkerPolicyCompatibilityTests` (unknown values readable but blocked, retry on old and new connections, exact submitted fields); `WorkerEvidenceTests` (the W6 and W7 samples, invalid receipts, refusal wording); `WorkerPolicyPresentationTests` (summary rows, kept choices, pin status, the editor in a 440 pt column). Missing fixtures fail through `WorkerFixtures`.

### Not covered and open

- No GUI launch, on-screen check, VoiceOver, live CLI or signing was done for I3. P5B on screen, VoiceOver, live qualification and distribution need separate approval.
- Real-Core runs stop at the plan gate. No approved isolated, tool or artifact run reached `awaiting_human` from Swift, so W5 tool refusals, W6 compaction and W7 receipts are covered only by the sanitized samples. That needs a CLI double that speaks the W5 handshake, as `native/tests/e2e/worker_budget.rs` and `worker_merge.rs` use.
- Two-window stale decisions rely on the existing gate version, assembly digest and preview comparison. No new two-window case was added for the worker fields.
- **For Rust Core.** (1) `health.worker_capabilities` lists CLIs but not which ones Core will accept as replacement editors, so coverage of fallback workers is inferred from the team. (2) The plan gate and assembly do not say which pins Core last confirmed; the app can only show a probe the person ran. (3) `v1.probe` rows for a CLI the app does not know are skipped; a future CLI needs a desktop update. (4) Map keys under the snake_case decoder (`provider_limits`, `worker_tools.versions`, `shared_files`) would be rewritten if a key ever contained an underscore. The three CLIs do not, but a raw key form in IPC, or a list instead of a map, would remove the risk. (5) There is no RPC to read a stored artifact's metadata by task; receipts come only from event messages.

## Desktop roadmap · 2026-12-18

The desktop branch is `claude/lead-roadmap-ui`. It starts from `agy/lead-execution-ui` at `269b96d` (Lead P2–P4 and the P5B fixes by Antigravity) and adds one roadmap fix. Neither `claude/lead-execution-ui` nor `agy/lead-execution-ui` changed. The user decides what is merged where.

The Core roadmap is `native/ROADMAP.md` on `codex/worker-workspace`. The table below states what each part asks of the desktop.

| Core track | Core state | Desktop work |
| --- | --- | --- |
| Lead P0–P4 | Verified | Done. All nine Lead suites pass against hardening Core `4aea4e5` (below). |
| Lead P5B | 9/11 CLI rows; desktop owner checks L01 focus, accessibility and the L11 240 pt resize | Fixed in source at `269b96d` (`P5BRegressionTests`: L11 resize, L10 fork and rename popovers, L01 question validation). Screen check passed on `d8bf245` (below); VoiceOver still to do. P5C live runs need separate approval. |
| Lead hardening A–P (`codex/lead-hardening` `4aea4e5`) | Verified offline | `IPC.md` changed in three places. Two already matched the desktop: an early `task_completed` next to pending worker questions, and `auth_required` before quota wording. The third is fixed here: a `restored` map lists checkpoints that still match, and only `task_reused` proves reuse. |
| Worker workspaces W0–W3 (`5ea66ac`) | Verified offline as a local `omni-core worker-preview` CLI | None. Each plan says "Leave SwiftUI, IPC, live execution and storage formats unchanged". `health.methods` does not change, and coordinated runs keep the full-file protocol. |
| W4–W8 | Committed through W8 `2dff5b02`; I1 `5ab665a7` and I2 `251c5231` (contract in `native/WORKER-IPC.md`) | I3 and the I4C fixes committed here, integrated at `364700c6`. Rechecked at `c6c65dff` with the lock fix and exact limits. Tab and VoiceOver are deferred until after release (see the I4 recheck above). |

### Verification on this branch

- Contract runner with `--require-p4` against `codex/lead-hardening` `4aea4e5` (release Core sha256 prefix `de5a8683c91e5c22`): P15B matched 10/10 scenarios across 78 passing tests. Suites: `RustRetryPolicyTests` 7, `RustExecutionTests` 6, `RustDiscoveryTests` 6, `RustDiscoveryWindowTests` 4, `RustDesignReviewTests` 4, `RustTeamWindowTests` 2, `RustThreadTests` 4, `RustWorkerDialogueTests` 4, `RustContinuityWindowTests` 2.
- `swift build --build-tests -Xswiftc -warnings-as-errors` has 0 warnings. `swift test` without Core passes 179 Swift Testing tests in 40 suites, and the Rust suites skip. The Xcode app builds.
- `npm test` passes 3437 tests with 0 failures.
- `DesktopProjectionTests.restoredCheckpointsAreNotCountedAsReuse` covers the restored map without `plan_restored`.
- Not covered: VoiceOver itself, and live CLI runs.

### Screen check · 2026-12-18

Release app built from `d8bf245`. It ran as a separate test bundle (`dev.omni.native.defretest`) on an isolated `OMNI_NATIVE_HOME`, against release Core `codex/lead-hardening` `4aea4e5`. Offline CLI doubles came from `native/tests/fixtures/recovery.c -DP15`. No real CLI, credential or paid call was used. The window was driven in the background through the accessibility API. VoiceOver could not be driven; only the accessibility tree was read.

| Item | Result |
| --- | --- |
| P0 retry pane after `worker_context_limit` (run with a 1 KiB worker limit) | Pass. The Tasks tab shows "Run mới với giới hạn khác…" as the primary action and "Chạy lại với giới hạn cũ" demoted, plus the 1 KiB warning and the no-carry text. The usage section has no second new-run button. ⌘↩ opens the New Run sheet prefilled with run #1's team, Review read scope and policy (1 KiB, longest chain first, 2 parallel, task files only, own Git worktree). The sheet was cancelled. Caveat: in an inactive window both buttons render gray, so their prominence was not judged. |
| P0 retry of a cancelled run | Pass. Only "Chạy lại run" is shown, with no limit warning. ⌘↩ created child run #3 ("chạy lại từ #2"), which waited at plan v1. |
| L01 discovery question focus and keyboard | Pass. Sending `p2-brief` puts focus in the first question ("Goal?"). Tab moves to the single choice and Space selects it. The hint names Tab, ↑/↓, Space and ⌘↩. ⌘↩ submits the answers as v2. After the turn settles, focus returns to the composer. "Hủy lượt" on a slow turn cancels it ("Đã hủy lượt"), and focus returns to the composer. No run or worker started. |
| L10 rename and fork popovers | Pass. Fork opens with "P5B thread (nhánh)" and "Tạo và mở nhánh" enabled, then opens thread #2 linked to its parent. Rename on that thread opens prefilled with "Lưu tên" enabled. On an untitled thread the field is empty and "Lưu tên" is disabled until text is typed. Search took input, but its filtering was not confirmed on screen. Archive and restore were not checked. |
| L11 resize across 1200 pt | Pass. Window widths 1024 → 1440 (Zoom) → 1201 → 1199 → 1440 → 1024 each settled exactly, with no 240 pt growth. Below 1200 pt the sidebar hides; showing it at 1024 pt keeps the window at 1024 pt. |

Layout issues found at 1024 pt, fixed afterwards in `DiscoveryView.swift`:

- The split view rendered about 110 pt to the left, clipping the sidebar and the inspector text. Cause: the discovery header needed more width than the detail column has (about 450 pt with sidebar and inspector open). Its thread menu did not shrink. `DiscoveryHeader` now picks the widest of three layouts that fits: every action as a button, then an "…" menu beside "Run mới…", then the "…" menu alone. Only the last layout lets the thread title shrink, and the header then needs 197 pt. A minimum width on the thread menu brought the overflow back (the detail column asked for about 578 pt), so the menu has none.
- The same header truncated its buttons ("Đổi…", "Tá…") and wrapped the project name. The project name and path now keep one line, and share the width with the actions. The rename and fork popovers point at the thread menu in every layout.
- Two "Hủy lượt" buttons showed while a Lead turn was pending. The pending row now shows only its progress line; the composer bar keeps the one cancel button.
- `DiscoveryLayoutTests` checks that the start screen and a header with long titles fit in 440 pt.
- Checked on screen with a rebuilt test app: at 1024 pt with sidebar and inspector open, the discovery view fits without shifting, using the "…" layout. With the inspector hidden it uses the "…" and "Run mới…" layout. At 1440 pt it shows every button. "Đổi tên" and "Tách nhánh" open their popovers under the thread menu, prefilled and enabled. A slow turn shows one "Hủy lượt", above the composer. The "…" menu itself was not opened, because background control cannot open menus.

## Start here

The desktop branch for new work is `claude/lead-roadmap-ui` (above). Earlier baselines were `claude/lead-execution-ui` at `3cd53b8` and the combined `codex/lead-design` at `8e44904`. Keep the app and Core revisions in every test report. Do not replay the previous commits. For contract runs, resolve `core` to the Core branch being integrated, currently `codex/lead-hardening`.

Read [Graphify](../../GRAPHIFY.md) after the project handoff. Run `scripts/graphify check` here, then `scripts/graphify def retryRun`. The desktop graph contains client references. To find the current plans, use the combined checkout directly, including its working copy before commit.

```sh
core=$(git worktree list --porcelain | awk '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/codex/lead-design" {print p}')
test -f "$core/native/plans/lead/README.md" && cat "$core/native/plans/lead/README.md"
(cd "$core" && scripts/graphify explain v1.start)
```

## Continue in another tool

Codex and Antigravity could not pick up this branch for four reasons:

- Git allows a branch in only one worktree. `claude/lead-execution-ui` is checked out in Claude's worktree, so checking it out again fails with `already used by worktree`.
- That worktree is under `.claude/worktrees/`, which is hidden and listed in `.gitignore`. In strict mode, Antigravity respects `.gitignore` and keeps the agent inside its workspace, so an agent opened on the main checkout cannot see it.
- The Lead plans and the Core are in a different worktree, `$core` (`codex/lead-design`). That is outside the workspace of a tool opened on the desktop checkout.
- `AGENTS.md`, which both tools load, pointed only to the 3.2.0 handoff.

Each tool has its own worktree, outside `.claude/`, on its own branch started from this one. Open that folder itself as the workspace.

| Tool | Worktree | Branch |
| --- | --- | --- |
| Codex | `~/Documents/omni-coder-kit-agents/lead-execution-ui-codex` | `codex/lead-execution-ui` |
| Antigravity | `~/Documents/omni-coder-kit-agents/lead-execution-ui-agy` | `agy/lead-execution-ui` |

```sh
# From the folder above. Grant the combined checkout so the contract runner can build its Core.
core=$(git worktree list --porcelain | awk '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/codex/lead-design" {print p}')
codex -C "$PWD" --add-dir "$core"   # Codex keeps .git read-only, so each commit asks for approval
agy --add-dir "$core"               # Antigravity CLI; in the IDE, add $core as a second workspace folder
```

For another tool, start one more worktree from the latest commit of this branch. Never use the branch itself.

```sh
git worktree add -b <tool>/lead-execution-ui ~/Documents/omni-coder-kit-agents/lead-execution-ui-<tool> claude/lead-execution-ui
```

In a new worktree, run `scripts/graphify build` once. Each tool commits only to its own branch. The user decides whether and when it is merged into `claude/lead-execution-ui`. Before continuing, merge this branch into yours, so that no later Claude commit is missed.

## Lead P0–P5 assignments

The paths below are relative to `$core/native/plans/lead/`. Start with `README.md` and `$core/native/HANDOFF.md`. The existing desktop features D/E/F stay available through direct New Run.

| Plan | Desktop work |
| --- | --- |
| `P0-retry.md` | First fix the missing execution policy in [RustSession.retryRun](OmniKit/Sources/OmniCore/IPC/RustSession.swift). Verify the child and its plan gate after byte refusal and cancellation. Keep the separate editable New Run flow. |
| `P1-contract.md` | Core owner runs combined tests in parallel. Supply the desktop regression suite name and use the shared runner with the exact kit path. |
| `P2-discovery.md` | Launch one Lead conversation before team selection. Preserve pending messages and typed answers across reconnects. |
| `P3-design-team.md` | Review the exact design and roster, then request a plan. Keep plan approval separate. |
| `P4-continuity.md` | Add thread history, passive routing and task-bound worker questions in the same chat. |
| `P5-e2e.md` | Verify the integrated build offline. Record accessibility, privacy, replay, retry, cleanup and remaining gaps. Live runs require separate authorization. |

## P3 & P4 result · 2026-12-17

Lead P3 (Design review & team assembly) and Lead P4 (Thread continuity, passive provider routing & worker questions) are implemented on `agy/lead-execution-ui` (working tree on top of `0e92d057`). All five new contract suites are in place: `OmniCoreTests.RustDesignReviewTests`, `OmniUITests.RustTeamWindowTests`, `OmniCoreTests.RustThreadTests`, `OmniCoreTests.RustWorkerDialogueTests`, and `OmniUITests.RustContinuityWindowTests`.

### Lead P3 — Design review, team assembly & atomic plan handoff

- [DesignReview.swift](OmniKit/Sources/OmniCore/IPC/DesignReview.swift) adds capability-gated client methods for `v1.design_propose`, `v1.design_edit`, `v1.design_decide`, `v1.team_propose` (omitting `workers`, `worker_questions`, and `execution_policy` when unset; gating policy on `v1.execution_report` and worktrees on `v1.task_workspaces` + `v1.task_diff`), and `v1.design_start_plan`. `CoreIPC.DesignProposal` reproduces Core's exact shared-goal string and 8,192-byte UTF-8 bound.
- [DiscoverySession.swift](OmniKit/Sources/OmniCore/IPC/DiscoverySession.swift) and [WorkspaceModel.swift](OmniKit/Sources/OmniUI/Shell/WorkspaceModel.swift) manage explicit receipt recovery for design/team/plan-start calls (`startDiscoveryPlan`, `retryDiscoveryStartPlan`), attach the returned run ID without ever calling `v1.start`, and retain the active discovery thread selection.
- [DesignReviewView.swift](OmniKit/Sources/OmniUI/Lead/DesignReviewView.swift), [TeamReviewView.swift](OmniKit/Sources/OmniUI/Lead/TeamReviewView.swift), [DiscoveryView.swift](OmniKit/Sources/OmniUI/Lead/DiscoveryView.swift), and [PlanInspector.swift](OmniKit/Sources/OmniUI/Inspector/PlanInspector.swift) present editable `goal`/`approach`/`acceptance` with exact shared-goal preview and byte counter, separate Lead proposal vs local edit vs digest-bound approve/reject actions, historical decisions, preset & explicit worker selection vs Lead recommendation (never auto-triggered on approval), reused `ExecutionPolicySection`, authoritative Core assembly preview (shared goal, grants, reviewer read scope, skill pins, retained/removed fallbacks, policy summary), staleness invalidation on any change, and `PlanInspector` policy + planned waves.
- [DesignReviewTests.swift](OmniKit/Tests/OmniCoreTests/DesignReviewTests.swift) (5 offline unit tests), [RustDesignReviewTests.swift](OmniKit/Tests/OmniCoreTests/RustDesignReviewTests.swift) (4 Core contract tests decoding all 14 `design-team.json` pairs, 8,192/8,193 byte limits, rejection + recreate new digest, slow-draft cancel & receipt replay, competing window decisions, preset drift during recommendation, shared-file dual owners, changed skill pins, policy, privacy), and [RustTeamWindowTests.swift](OmniKit/Tests/OmniUITests/RustTeamWindowTests.swift) (2 window tests racing two starts, dropping one start reply via a `0o700` Unix relay, reconnecting & recovering one run ID, verifying zero workers before `v1.approve_plan` on the displayed plan version, rejecting late second approval, and confirming unchanged direct New Run).

### Lead P4 — Thread continuity, passive routing & worker questions

- [ThreadLibrary.swift](OmniKit/Sources/OmniCore/IPC/ThreadLibrary.swift) implements capability-gated `v1.thread_rename`, `v1.thread_archive`, `v1.thread_fork`, `v1.thread_timeline`, and `ThreadTimelineProjection` (pinned `through` + `next_after` paging until `has_more == false`, tail polling without `through`, cursor deduplication, missing-cursor detection, in-place pending discovery settlement, and worker control task/turn references).
- [ProviderRegistry.swift](OmniKit/Sources/OmniCore/IPC/ProviderRegistry.swift) implements passive `v1.provider_registry` (zero CLI launches, separating configured, observed and unknown states) and deterministic `v1.team_route` (no new grants, capability-gated `worker_questions` and `execution_policy`).
- [WorkerDialogue.swift](OmniKit/Sources/OmniCore/IPC/WorkerDialogue.swift), [CoreIPC.swift](OmniKit/Sources/OmniCore/IPC/CoreIPC.swift), [DesktopState.swift](OmniKit/Sources/OmniCore/State/DesktopState.swift), [RustSession.swift](OmniKit/Sources/OmniCore/IPC/RustSession.swift), [TimelineActivity.swift](OmniKit/Sources/OmniCore/IPC/TimelineActivity.swift), and [AppModel.swift](OmniKit/Sources/OmniUI/AppModel.swift) decode live `v1.snapshot.worker_questions[]`, read `v1.worker_dialogue` bounded by `through_seq`, bind `v1.worker_answer` to exact `(id, task_id, turn_id, request_id)` with per-request receipt recovery (`WorkerAnswerKeys`) that never crosses attempts, and keep raw dialogue and answers out of Activity logs.
- [SidebarView.swift](OmniKit/Sources/OmniUI/Shell/SidebarView.swift), [DiscoveryView.swift](OmniKit/Sources/OmniUI/Lead/DiscoveryView.swift), [TeamReviewView.swift](OmniKit/Sources/OmniUI/Lead/TeamReviewView.swift), [ConversationView.swift](OmniKit/Sources/OmniUI/Lead/ConversationView.swift), [QuestionViews.swift](OmniKit/Sources/OmniUI/Lead/QuestionViews.swift), and [AgentCards.swift](OmniKit/Sources/OmniUI/Lead/AgentCards.swift) wire project-scoped thread search, archive/restore (blocking active linked work), rename, fork (switching to child), linked run history, passive provider inventory, preference routing picker, opt-in `worker_questions` toggle, inline task-bound `WorkerQuestionGroupView` (retiring on pause/stop/reassignment), and read-only task-card `WorkerDialogueHistoryView`.
- [RustThreadTests.swift](OmniKit/Tests/OmniCoreTests/RustThreadTests.swift) (4 tests), [RustWorkerDialogueTests.swift](OmniKit/Tests/OmniCoreTests/RustWorkerDialogueTests.swift) (4 tests), and [RustContinuityWindowTests.swift](OmniKit/Tests/OmniUITests/RustContinuityWindowTests.swift) (2 window tests covering underscore task ID `api_route`, `dialogue-transfer` reassignment + stale/crossed ID rejection + pause/resume + restart replay + changed payload under same key + unchanged completed sibling `a`, two pending workers `dialogue-both` + cancel, peer veto `dialogue-veto`, and zero private logs).

### Verification & P5 handoff inputs

- Shared offline contract run against `codex/lead-readiness` at `9173030c` (release Core SHA-256 `d36075f1fdd47cb6e3c58c6172881ccf692d8d50d48137b694aed9c5a2de956a`):
  - `--require-p3`: passed 68 tests, 10/10 P15B scenarios.
  - `--require-p4`: passed **78 tests**, **10/10 P15B scenarios**, and all 9 Lead suites (`RustRetryPolicyTests` 7, `RustExecutionTests` 6, `RustDiscoveryTests` 6, `RustDiscoveryWindowTests` 4, `RustDesignReviewTests` 4, `RustTeamWindowTests` 2, `RustThreadTests` 4, `RustWorkerDialogueTests` 4, `RustContinuityWindowTests` 2).
- `swift build --build-tests -Xswiftc -warnings-as-errors` (0 warnings) and offline `swift test --skip-build` passed (178 tests in 40 suites; Rust suites skip cleanly without `OMNI_CONTRACT_NATIVE`).
- `xcodebuild -project OmniNative.xcodeproj -scheme OmniNative -configuration Debug build CODE_SIGNING_ALLOWED=NO` succeeded (`** BUILD SUCCEEDED **`).
- Private logging audit: zero `print(` / `NSLog` / `os_log` / `Logger` calls across all P3/P4 Swift sources.
- **P5 handoff:** Two-window offline fixtures are available in [RustDiscoveryWindowTests.swift](OmniKit/Tests/OmniUITests/RustDiscoveryWindowTests.swift), [RustTeamWindowTests.swift](OmniKit/Tests/OmniUITests/RustTeamWindowTests.swift), and [RustContinuityWindowTests.swift](OmniKit/Tests/OmniUITests/RustContinuityWindowTests.swift). Capability gates checked on `health.methods`: P2 (`v1.discovery_open/list/read/send/cancel`), P3 (`v1.design_propose/edit/decide`, `v1.team_propose`, `v1.design_start_plan`, optional `v1.execution_report`, `v1.task_workspaces` + `v1.task_diff`), P4 (`v1.thread_rename/archive/fork/timeline`, `v1.provider_registry`, `v1.team_route`, `v1.worker_dialogue` + `v1.worker_answer`).
- Not covered: live GUI / VoiceOver screen walkthrough and live provider runs (deferred to P5).

## P2 result · 2026-12-16

P2 Discovery chat is implemented on `agy/lead-execution-ui` (working tree on top of `3b47c51c`). Both P2 contract suites are in place: `OmniCoreTests.RustDiscoveryTests` and `OmniUITests.RustDiscoveryWindowTests`.

- [Discovery.swift](OmniKit/Sources/OmniCore/IPC/Discovery.swift) adds capability-gated client methods for `v1.discovery_open`, `v1.discovery_list`, `v1.discovery_read`, `v1.discovery_send` (separate text and typed-answer payloads) and `v1.discovery_cancel`, omitting unused fields, preserving integer IDs, decoding nullable output/`next_before`/questions/state/`run_id`, and keeping unknown entry states read-only.
- [DiscoverySession.swift](OmniKit/Sources/OmniCore/IPC/DiscoverySession.swift) tracks project identity, thread ID, last read version, chronological version-deduplicated entries, paging (`before`, `limit` 1–10), multiline drafts, typed question drafts and exact persisted outstanding parameters (`DiscoveryOutstanding`). Pending turns poll in place even when the version stays unchanged. Uncertain sends block conflicting sends, refresh without resubmitting, and offer explicit receipt recovery only with the original key and payload. Stale versions refresh without resubmitting; cancellations re-read; interrupted turns stay interrupted; late replies for another project or thread are ignored. `handoffForP3` stays nil until the thread is settled with completed chat, zero pending questions, writable state and no uncertain request.
- [WorkspaceModel.swift](OmniKit/Sources/OmniUI/Shell/WorkspaceModel.swift), [WelcomeView.swift](OmniKit/Sources/OmniUI/Welcome/WelcomeView.swift), [DiscoveryView.swift](OmniKit/Sources/OmniUI/Lead/DiscoveryView.swift), [LeadComposer.swift](OmniKit/Sources/OmniUI/Run/LeadComposer.swift), [QuestionViews.swift](OmniKit/Sources/OmniUI/Lead/QuestionViews.swift), [SidebarItem.swift](OmniKit/Sources/OmniUI/Shell/SidebarItem.swift), [SidebarView.swift](OmniKit/Sources/OmniUI/Shell/SidebarView.swift) and [RunWindow.swift](OmniKit/Sources/OmniUI/Shell/RunWindow.swift) connect project switching, CLI Lead selection, one pre-run composer destination with 8,192 UTF-8 byte enforcement, P8 typed question controls (required, optional, single, multiple, text, `allow_other`), localized status/failure labels (pending, quota, auth_required, invalid_proposal, cancellation, interruption), focus recovery (`⌘L` + settlement/cancel recovery) and a disabled P3 placeholder. Ordinary New Run and active run conversations remain available when discovery is absent.
- [RustDiscoveryTests](OmniKit/Tests/OmniCoreTests/RustDiscoveryTests.swift) (6 tests) decodes all 20 pairs in `native/tests/lead/discovery.json`, verifies zero CLI calls on open/list/read without any preset/worker/test, verifies missing-method fallback keeps ordinary New Run working, settles same-version pending turns, drops one `v1.discovery_send` reply after acceptance via a private Unix socket relay and recovers manually with exactly one Lead launch, enforces 8,192 vs 8,193 UTF-8 bytes, and covers cancel, `invalid_proposal` failure and interrupted restart.
- [RustDiscoveryWindowTests](OmniKit/Tests/OmniUITests/RustDiscoveryWindowTests.swift) (4 tests) exercises competing windows and stale answers, lost-receipt manual recovery, cancellation, restart reconnect with preserved multiline drafts, project switching, directory replacement and late-reply rejection with zero worker launches, zero runs and zero private text in logs.
- Offline unit tests in [DiscoveryTests.swift](OmniKit/Tests/OmniCoreTests/DiscoveryTests.swift) (5 tests) and [DiscoveryPresentationTests.swift](OmniKit/Tests/OmniUITests/DiscoveryPresentationTests.swift) (3 tests) run without Core.
- Shared offline contract run against `codex/lead-readiness` at `7cf9eb8d` (release Core SHA-256 `02abe990cac39980d5a51f3844f929885348f752cdcdc830ce478d8279d8a7a3`) with `--require-p2`: matched P15B 10/10 scenarios across 62 passing tests (`RustRetryPolicyTests` 7, `RustExecutionTests` 6, `RustDiscoveryTests` 6, `RustDiscoveryWindowTests` 4).
- Package & app checks: `swift build --build-tests -Xswiftc -warnings-as-errors` (0 warnings), `swift test` without Core passes all offline suites (161 tests in 36 suites in `OmniCoreTests` + `OmniMockTests` + `OmniUITests`; Rust suites skip cleanly), `xcodebuild -project OmniNative.xcodeproj -scheme OmniNative -configuration Debug build CODE_SIGNING_ALLOWED=NO` succeeded, and `scripts/graphify build && scripts/graphify check` succeeded (12,847 nodes, 28,330 edges). `npm test` was skipped due to absent `node_modules` in this fresh worktree (no JS files changed).
- Not covered: live interactive GUI / VoiceOver walkthrough of `DiscoveryView` and the P0 retry pane on screen (P0 retry pane shortcut placement was verified in source in [CoreRecoveryInspectors.swift](OmniKit/Sources/OmniUI/Inspector/CoreRecoveryInspectors.swift)).

## P0 result · 2026-12-16

P0 is done on this branch. The P1 regression suite is `RustRetryPolicyTests`, kept apart from the six D/E/F probes in `RustExecutionTests`.

- [RustSession.retryJob](OmniKit/Sources/OmniCore/IPC/RustSession.swift) builds the explicit retry. It resends the parent's reviewed `execution_policy` under a new key and parent. A run without a policy is still retried without one. A Core that lacks `v1.execution_report`, or the worktree methods for a `git_worktree` policy, gets no request and the parent stays. Local tools, structural replans and note references are never carried. The replay of a lost reply is unchanged and resends the saved job.
- The retry pane in [CoreRecoveryInspectors.swift](OmniKit/Sources/OmniUI/Inspector/CoreRecoveryInspectors.swift) changes after a `worker_context_limit` stop. "Run mới với giới hạn khác…" becomes the main action and takes ⌘↩. The retry becomes "Chạy lại với giới hạn cũ", with no shortcut, and the pane explains why it would likely be refused again. Retry is disabled when the connected Core cannot keep the policy (`DesktopState.retryKeepsPolicy`). The prefilled New Run has no parent and raises no limit.
- [RustRetryPolicyTests](OmniKit/Tests/OmniCoreTests/RustRetryPolicyTests.swift) has 7 tests and 9 cases. It covers the desktop retry after byte refusal and after cancellation, and the explicit-resubmission control for both. It also covers a shared handoff, `retryTask` falling back to a run retry, an interrupted parent, a replayed key giving one child, and a legacy run without a policy. Each case checks the child, its plan gate and zero worker launches before approval.
- With the fix temporarily removed, both regression cases failed on the child and on the gate. So did the shared, task and interrupted cases. The two controls and the legacy run still passed. Core echoes an empty `provider_limits` map, so that comparison uses `submitted`.
- `ExecutionTests` has four offline tests. They cover the retried job and its JSON, refusal per missing capability, a legacy run on an old Core, and the retry control state. A changed New Run draft has no parent.
- Not covered: a screen check of the new retry pane, and a real lost reply in the session (only the Core replay of the same key is tested).

Run the shared offline contract from this worktree after resolving `core` above.

```sh
CARGO_NET_OFFLINE=true bash "$core/native/test-swift-contract.sh" "$PWD/apps/macos/OmniKit"
```

Record all ten baseline cases and each new suite separately. A mock-only pass cannot close a phase. Do not modify the installed app, use real credentials for offline tests, accept a candidate or publish anything. Leave commits, merges and pushes to explicit user instructions.

## Earlier D/E/F evidence · 2026-12-15

This branch, `claude/lead-execution-ui`, carries only the SwiftUI side of D/E/F. The Rust Core changes are on `codex/lead-design`, and so is the full handoff in `native/HANDOFF.md`. Read that handoff first. Every app commit here also exists on `codex/lead-design`, so keep this history as a reference.

## App commits on this branch

| Commit | Change |
| --- | --- |
| `3b4f142`, `d3c631a` | Wire types for the execution policy, usage report and task worktrees, then the policy section, task proposals and usage in the desktop |
| `37ee8bb`, `0d2d81c` | Proposals bound to their run, the usage off state, and a test isolated on the main actor |
| `9100f57` | CLI usage reachable from every run stage, and the parallel stepper aligned |
| `9cc3732` | Prefill a new run from a run stopped by `worker_context_limit` |
| `a9789ff` | Reviewer read scope ("Phạm vi đọc") in the New Run sheet |

## Verification

- `swift build --build-tests -Xswiftc -warnings-as-errors` has 0 warnings, and the Xcode app builds.
- `swift test` without Core passes 150 Swift Testing tests in 34 suites, and both Rust suites skip.
- The shared contract runner, against `codex/lead-design` at `cc4dcba`, matched P15B 10/10 across 52 passing tests: 39 baseline, 6 D/E/F and 7 P0.
- `npm test` passes 3437 tests with 0 failures.
- Screen checks and three live runs (Claude Code + AGY) used the combined branch, `codex/lead-design`. The results are recorded in its `native/HANDOFF.md`.

## Rules

- Do not push or accept runs.
- Never touch the user's own Omni app or its state folders.
- Test with a renamed copy of the app, with a separate Core home and CLI doubles.
