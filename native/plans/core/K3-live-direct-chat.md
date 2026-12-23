# K3 · One agent or a team, with live replies

- **Status:** approved by the owner on 2026-12-23. Step 1 (A and B) is ordered in [K3a](K3A-live-replies.md), step 2 (C) in [K3b](K3B-chat-or-team.md). E needs its own security review before it ships.
- **Source:** owner feedback on beta `325fce9`, and item K3 of [Chat first](../CHAT-FIRST.md).
- **Goal:** use one agent or a team in the same project and the same conversation, see an agent's words and its reasoning summary as they arrive, and read the real reason when it fails.

## Baseline

Paths are relative to `native/`.

- `launch_discovery` in `src/service.rs` calls `provider::invoke`, which returns only after the CLI process has exited. The desktop shows a spinner until then.
- A run's Lead chat already streams Claude through `src/stream.rs` and `v1.reply_preview`. Discovery chat does not use it. Codex and AGY are final-only.
- Every message starts a new CLI process and sends the history again.
- `finish_discovery` stores only a reason code. `CliExit` already holds the numeric API status, but it is dropped here, so most Claude API errors read "CLI gặp lỗi khi xử lý lượt này".
- A run needs 3 to 6 agents: a Lead, 1 to 4 workers and a reviewer (`validate_recorded_team` in `src/lib.rs`). One agent cannot do a piece of work alone.
- A conversation is tied to one CLI, model and effort. A team can take its work only if the team's Lead is exactly that CLI, model and effort (`load` in `src/store/discovery.rs`).
- The chat prompt asks for goals, design and acceptance criteria, and forces a JSON reply. A simple question is answered like the start of a project.

## Measurements

Claude Code 2.1.355 with Core's arguments and sandbox, an empty home, a fake key and a local server that streamed for about 2.2 s. No account or real model was used.

| Case | Result |
| --- | --- |
| Time to the first piece, new process | 1.1 to 1.4 s, all of it start-up |
| Time to the first piece, process kept open, second and third message | 0.01 s |
| Time from the final result to process exit | 0.5 s, which Core waits for today |
| Thinking text | Requested as a summary only with the setting `showThinkingSummaries`. Without it, a real reply may carry no thinking text. |
| API errors 400, 403 and 404 | Exit 1. The status is in the JSON on stdout. |

Not measured: real model latency, Codex and AGY. The Codex 0.171.0 app-server schema lists `item/agentMessage/delta` and `item/reasoning/summaryTextDelta`. What AGY sends piece by piece still needs a check.

## Work

### A · Show what arrives

- Discovery chat uses the observed call for every provider. Claude and AGY send reply text piece by piece. Codex sends a finished reply, with reasoning paragraphs before it. AGY documents no reasoning text.
- Core decodes the `reply` string out of the partial JSON, so the person never sees raw JSON. Design and team turns stay final-only.
- Reasoning summaries travel in a separate field with their own size limit. They are never saved, never sent back to a CLI and never treated as an answer.
- The credential filter, the held-back suffix and the generation rules of `src/stream.rs` apply to both fields.
- The whole reply is visible as soon as the final result frame arrives. Core still waits for the CLI to exit (about 0.5 s) before it saves the turn, because stopping the CLI earlier could interrupt it while it saves its own sign-in state.
- New read-only method `v1.discovery_preview {thread, version}`. It answers at once from memory, outside the state lock. The desktop polls it every 100 ms while a turn is pending, and reads SQLite far less often than today.

### B · Say what went wrong

- A failed step keeps the numeric API status and a fixed category: access denied, model unavailable, overloaded, rejected request, sign-in, quota. It never keeps provider text.
- The desktop adds the matching next step: retry, check the CLI, or choose another model.

### C · One conversation, one agent or a team

The choice belongs to each request, not to the project or the conversation. A selector under the message box offers:

| Choice | Who works | Changes files | Good for |
| --- | --- | --- | --- |
| **Trò chuyện** (default) | One CLI | No | Questions, reading code, thinking aloud |
| **Một agent làm** | The same CLI | In an isolated copy | A small fix or one clear piece of work |
| **Đội làm** | Lead, workers and reviewer | In isolated copies | Work that splits up, or needs an independent review |

- **Switch at any time between turns.** Chat, let one agent fix something, hand a larger part to a team, then go on chatting, all in one conversation. A choice cannot change while a turn or run is active: stop it or wait.
- **Context carries over.** The conversation's CLI gets a short note, the latest exchanges and a short record of earlier work: goal, changed files, test result, and whether it was accepted. It never gets a CLI's private session. A worker gets the approved goal, its task and its granted files, never the conversation.
- **"Đội làm" drafts first.** Sending a message with it asks the CLI to draft the hand-over from that message and the conversation. The team starts only on "Giao cho đội". The selector then returns to "Trò chuyện".
- **Change the CLI or model in the same conversation**, from the message box and with no dialog. Core keeps the history and gives it to the new CLI. Each reply shows who wrote it. One quiet line under the box says what the new CLI will receive.
- **The team no longer dictates the chat.** At hand-over, the conversation's current CLI leads by default, for that hand-over only. The saved team is not changed. The person may keep the team's own Lead instead. The card shows the exact team before anything runs, and says so when Lead and reviewer use the same CLI.
- **No silent escalation.** An agent may suggest a team and say why. Only the person switches. Omni never starts a team or adds a paid call by itself.
- **No team needed.** A project with no team offers the first two choices in full. "Đội làm" opens team set-up only when picked.
- The direct prompt answers in the person's language and does not steer towards a design. Project reading follows K1.
- Existing conversations open as before.

**Decided by the owner on 2026-12-23**

- **One reading question per project.** It covers every CLI the person picks there. Changing the CLI asks nothing, because picking it is the consent. The question has an unticked box "Áp dụng cho mọi dự án". A project allowed under the old question, which named one provider, asks once more on the first change to another CLI. The cost is that one CLI cannot be blocked on its own.
- **A note instead of a 12-exchange limit.** Exchanges are kept word for word until the space is used. Before older ones drop out, the CLI updates a short note (goal, decisions, constraints, open work) inside its ordinary reply, so there is no extra call. Core keeps the note, so it follows a change of CLI. The person can read and edit it but is never asked to. The full conversation always stays readable.
- **Long answers are kept.** A chat reply is saved and shown up to 128 KiB. Only what goes back to a CLI stays small, and the CLI can read an old reply again. Details in [K3b](K3B-chat-or-team.md).
- **Workers stay fresh.** Each call is a new process in a disposable directory, with no reused session. This is already so.

### D · Keep the CLI open

- Core keeps one process per open conversation for Claude (`--input-format stream-json`) and, after its own review, Codex app-server.
- It closes after 5 idle minutes, on cancel, on a change of model, effort or project, and when Core stops. At most two stay open.
- The CLI's memory is only a cache. SQLite stays the record, and a lost process is replaced by a new one with the saved history.
- For chat only, never for workers. The process is also renewed when Core renews the note, so old context does not pile up inside the CLI.
- It ships last, because it changes process ownership and recovery.

### E · One agent does the work

- A new run kind with exactly one agent. Team runs keep their 3 to 6 agents and every rule they have now.
- The agent proposes the files it needs. The person confirms the list once. This uses the file proposal part of K2 for a single agent.
- It works in an isolated copy, and Core applies its edits there. Project files stay unchanged until the person accepts the diff.
- There is no Lead plan and no reviewer, so there are fewer calls. The result says "Chưa có agent khác rà soát" and offers "Nhờ agent khác xem lại", which adds one read-only review by a CLI the person picks.
- A test is optional here. With one, Core runs it as it does for a team. Without one, the result says "Chưa kiểm thử" and is never shown as verified.
- If the work grows, "Chuyển cho đội" starts a team run with the same goal. An unaccepted diff is not carried over silently: the person accepts it, drops it, or stays with one agent.
- The autonomy setting, Stop, retry, credential filter and evidence records apply as in a team run.

## Order

1. A and B: live replies, reasoning summary and clear errors. Built and tested on 2026-12-23.
2. C: the selector with chat and team, and changing the CLI in a conversation.
3. E: one agent does the work, after its own security review. Until it ships, the selector shows two choices, not a disabled third.
4. D: keep the CLI open.

## Must not change

- Core never reads, copies or stores CLI credentials, and never calls a provider with a subscription token.
- The CLI binary stays unmodified and the person signs in inside it.
- The provider sandbox, denied tools, run gates and the control lane limits.

## Terms of use

Read on 2026-12-23. This is a reading, not legal advice.

| Provider | What its page says | Effect |
| --- | --- | --- |
| [Claude Code](https://code.claude.com/docs/en/legal-and-compliance) | Other products may not offer Claude.ai login or route requests through a person's plan. A person may sign in to the unmodified Claude Code binary with their own plan. | Launching the person's own CLI is the closer fit, but the page does not name an app like Omni. Ask Anthropic before a public or paid release. An API key is the documented route for products. |
| [Antigravity](https://antigravity.google/terms) | Its credentials may not be used in outside software. A third-party interface around the unmodified CLI, and headless use, are allowed. | Current design fits. |
| [Codex app-server](https://learn.chatgpt.com/docs/app-server) | Offered for integration inside other products. The pages, read partly in summary, did not settle the use of a ChatGPT plan. | Ask OpenAI before a public release. |

## Done when

- With a scripted CLI, the first words appear in the desktop within 150 ms of the CLI sending them. **Not met as written:** Core holds back the last 64 characters, so the first words wait for the next 64. The delay in the desktop was not measured. Owner to accept or change.
- A cancelled, failed or restarted turn leaves no partial text behind.
- A credential split across two pieces is never shown.
- `v1.cancel` stays under 500 ms with previews open in several windows.
- A direct question gets a direct answer, with no design prompt and no team.
- One scripted conversation goes chat, one agent, team, chat. Every turn sees the earlier results, and nothing is retyped.
- A conversation moves from one CLI to another and keeps its note and latest exchanges. A failed first turn on the new CLI leaves the conversation usable with the old one.
- One agent alone never changes a project file before the person accepts, and an untested result is never labelled as verified.
- The existing discovery, run and contract tests pass.
