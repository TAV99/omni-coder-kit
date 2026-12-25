# K3b · Chat or team, and any CLI, in one conversation

- **Status:** approved by the owner on 2026-12-23. Step 2 of [K3](K3-live-direct-chat.md). It merges the design of the same day with the owner's study of long answers. Built and tested on 2026-12-25; the [review of hidden lines](../../SECURITY-REVIEW-2026-12-25.md) led to [SEC2](SEC2-hidden-blocks.md), which replaces the single hidden line with a hidden block.
- **Goal:** ask one CLI directly, hand work to a team and change the CLI, all in the same conversation, with one question about reading files per project. A valid answer is never lost because it is long.
- **Who:** Codex writes Core (`native/src`, tests, docs). Claude writes the desktop, reviews and tests. No new dependency.
- **Base:** the commit that contains K3a. Core and desktop can be built at the same time against the contract below.
- **Not here:** one agent that edits files (step 3) and keeping a CLI open (step 4). In chat, a request to change files gets a code suggestion or the advice to use a team. The selector shows two choices.

## Today

| Limit | Where in `native/src` |
| --- | --- |
| A thread has one provider, model and effort, fixed when it opens | `store/discovery.rs`, `discovery_open` |
| A team is refused unless its Lead equals the thread's CLI | `store/discovery.rs`, `Pool::load` |
| The CLI gets at most 12 exchanges within 32 KiB. Older ones are lost without a word | `store/discovery/threads.rs`, `history` |
| Reading consent is saved per project without the provider, though the first question names one | `store/discovery/reading.rs` |
| Every chat turn deletes a hand-over draft, so one question about the draft loses it | `store/discovery.rs`, "Invalidate obsolete decisions" |
| An answer over 8 KiB, or cut off, or holding a line such as `password=…`, loses the whole turn as `invalid_proposal`. The prompt never names a limit. In Vietnamese 8 KiB is roughly 3,000 to 6,000 characters | `store/discovery.rs`, `text` and `Turn::parse` |
| The live preview shows at most 16 KiB | `stream/discovery.rs`, `VISIBLE` |
| The prompt steers towards a design | `store/discovery.rs`, `Omni discovery / chat` |

## Contract

Every new field is optional. A request without it behaves as today, and an older Core is never sent one. The one exception is section 4: every chat and drafting turn gets the new choice of context. `v1.health` adds:

```json
{"conversation_capabilities":{"version":1,"direct":true,"change_lead":true,"note":true,"team_lead":["conversation","preset"],"read_scopes":["project","all"],"reply_bytes":131072,"preview_from":true}}
```

### 0. Long answers

What is kept for the person and what is sent back to a CLI are two separate limits. The first is wide, the second is tight.

- **Kept:** a chat reply up to 128 KiB. A longer one keeps its first 128 KiB, cut at a character, with `"cut":true`. The provider envelope for chat may be larger than today's 128 KiB, within the 2 MiB of retained output. Messages the person writes, designs, team choices, questions and notes keep their limits.
- **Cut off or badly formed:** when the final text is not valid JSON, Core keeps the part of the top-level `reply` it can decode and saves `"partial":true`. In direct mode, text that is not JSON at all is the reply. Never treat a `read` request, a design or a team choice this way: those stay strict. An empty result still fails.
- **Credentials:** one narrow exception. When the refused text is an assignment such as `password=…`, `api_key=…` or `client_secret: "…"` with its value on the same line, that whole line is replaced by `[Omni: line hidden, possible credential]` and `"masked"` counts the lines. The result must then pass `check_text` as a whole. Everything else is refused as today: private keys, tokens, bearer headers, URLs with passwords, AWS keys, and an assignment whose value is not on the line. A refusal has its own reason, `credential_refused`.
- **Page size:** `discovery_read` stops a page at 2 MiB of encoded entries, with at least one entry, and sets `next_before`. One entry must always fit the 4 MiB frame, control characters included.
- **Live text:** `v1.discovery_preview` accepts `"from"` (byte offset), `"generation"` and `"epoch"`. Core returns at most 16 KiB of `text` from there, with `"from"`, `"total"` and `"epoch"`. `epoch` grows when shown text is no longer a prefix of the new text. If the generation or epoch differs, or the offset is no character boundary, Core answers from 0. Without `from`, the reply is as in K3a. Thinking keeps its 16 KiB.

### 1. Direct chat

`v1.discovery_send` accepts `"mode":"direct"`.

- The prompt answers in the person's language, first and plainly. It does not ask for goals, a design or acceptance criteria. It asks questions only when it cannot answer without them. It may suggest a team and say why, and never claims to have changed a file. When it talks about existing code it names `path:line` and quotes only what matters. When the person asks for code it gives the code in full.
- An unused hand-over draft survives the turn. Its approval and team preview are cleared, so the person still approves the exact text. A draft already linked to a run is cleared as today.

### 2. Change the CLI

`v1.discovery_send` and `v1.design_propose` accept `"lead":{"provider":"codex","model":"","effort":""}`.

- Core validates it like `discovery_open`. The turn runs on it. The thread adopts it only when the turn succeeds, so a failed or cancelled first turn leaves the old CLI in place.
- Each entry of `v1.discovery_read` gains `"lead"`: who wrote it. The migration fills old steps from their thread, which had only one CLI.
- `discovery_read` and `discovery_list` show the thread's current CLI in the fields they have now.
- No automatic change of provider. A failure stays a failure.

### 3. Message to a team

`v1.design_propose` accepts `"text"`, with the limits of a chat message. It then needs no earlier chat, and neither do the steps after it: edit, decide, team and start. The text is saved in the step and counts as part of the conversation for later turns.

`v1.team_propose` and `v1.team_route` accept `"lead"`:

| Value | Lead of this hand-over |
| --- | --- |
| absent | As today: refused unless both match |
| `"conversation"` | The preset's Lead with the thread's provider, model and effort. A fallback CLI equal to the new provider is dropped. Name, instructions and skills stay |
| `"preset"` | The preset's own Lead |

- The saved preset never changes. `preset_digest` covers the saved preset and the assembly digest covers the team that will run, so a change of either still asks for another review.
- `recent_runs` adds `files` (at most 20 paths), `files_total` and `accepted`, each null when Core has no record.

### 4. The note

- A turn sends the note (at most 4 KiB) and then the latest exchanges, 32 KiB in all, measured on the encoded JSON. There is no count limit.
- The latest reply is sent up to 16 KiB. An older reply over 4 KiB is sent as its start and end. A shortened reply always says so: `{"start":"…","end":"…","omitted_bytes":9120,"version":12}`. Text is never clipped without that mark.
- When something not covered by the note would be shortened or dropped at the next turn, or uncovered exchanges pass 8 KiB, the prompt asks for a top-level `"note"` after `"reply"` in the same JSON. It covers goal, decisions, constraints and open work. No extra call.
- **Reading an old reply again.** When a reply was shortened or dropped, the prompt offers one more kind of read in K1's list: `{"reply":12,"from":0,"bytes":8192}`. It returns saved text of this conversation only, by version. It uses the same three rounds, six requests and 48 KiB, and each use is recorded. It needs no reading consent, because it is not project content, and it stays available when project reading is off. It costs one more CLI call when the CLI uses it.
- The note is data, never an instruction or an approval. It goes through `check_text`. A missing, oversized or refused note is ignored and asked for again next turn. It never fails the turn.
- Notes are saved per thread and version, with the last version they cover. A fork takes the newest note that covers nothing after its fork point.
- `discovery_read` adds what the next message will send:

```json
{"context":{"note":{"text":"…","through":14,"edited":false},"from":9,"dropped":false}}
```

`from` is the oldest exchange sent, whole or shortened. `dropped` is true when an older exchange is neither sent nor covered by the note.

- `v1.thread_note` with `thread, version, key, text` returns a normal receipt and is recorded as a step with `op` `thread_note`, which is not part of the talk. It saves the person's version. Empty text removes it. It is refused while a turn is pending and does not touch a draft or an approval. The next update must keep what the person wrote unless the conversation changed it.
- The note goes to the conversation's CLI only: chat and drafting. It never reaches a worker, a run, a log or a diagnostic export. Search does not cover it.
- The live preview never shows note text.

### 5. One reading question

`v1.project_read` replies add `"covers"`, `"scope"` and `"all"`, and a change accepts `"scope"`:

```json
{"allowed":true,"revision":2,"covers":"any","scope":"project","all":{"allowed":false,"revision":0}}
```

| `scope` | Meaning |
| --- | --- |
| `project` | Any CLI the person picks in this project |
| `all` | The same for every project without its own answer |

- `covers` is `"any"`, or a list of providers for an answer from before this change. Such an answer covers the providers that have already completed a chat or design turn in that project. Another provider needs one new answer.
- In a reply, `scope` says whose answer applies here: `project` for this project's own answer, or when nobody has answered; `all` only when a "yes" for all projects applies because this project has none. `allowed` is the answer that applies. `revision` is always this project's own (0 without one). `all` is the other setting with its own revision.
- A change with `"scope":"all"` is checked against `all.revision` and touches no project's own answer. Without `scope` a change is for the project, and a new answer covers `"any"`.
- **Core enforces it.** A turn on an uncovered provider runs without project reads, whatever the app shows.
- A project's own "no" wins over `all`, and also holds when the folder at that path is replaced.
- Turning either setting off stops the next read of a running turn, as in K1. Limits, filters and the list of files read stay the same.

## Core work, in this order

First order:

- [x] **0. Long answers**: kept reply, partial reply, masked line, page size, live text from an offset.
- [x] **1. Direct chat** and the surviving draft.
- [x] **2. Change of CLI**: migration, `lead` on steps, adoption on success only.

Second order, after review of the first:

- [x] **3. Hand-over**: `text`, the Lead choice, facts of earlier runs.
- [x] **4. Context**: selection, note, storage, edit, fork, reading an old reply.
- [x] **5. Reading consent**: scopes, old answers, enforcement.

`conversation_capabilities` lists only what is built.

Each part starts with failing tests, using CLI doubles only.

| Part | Must be shown |
| --- | --- |
| 0 | Replies of 8, 9, 100 and 200 KiB, in ASCII and Vietnamese, from each CLI: saved, shown live to the end, read back. Ten large replies page without passing 4 MiB. JSON cut at every byte of a sample keeps only reply text. A cut `read`, design or team choice still fails. Each credential shape of the existing matrix: masked only in the narrow case, else refused, and never visible live, in the database or in the WAL |
| 1 | The direct prompt has no design wording. A draft survives a question but its approval does not. Without `mode`, the instructions and the result are the same as today |
| 2 | Claude to Codex to AGY in one thread: each receives note and history, each step names its writer. A failed, cancelled or crashed first turn keeps the old CLI. An unknown model is refused before any call |
| 3 | A first message sent straight to drafting. Both Lead choices, a dropped duplicate fallback, an unchanged saved preset, a stale digest refused. A worker's prompt contains neither the conversation nor the note |
| 4 | Twenty short exchanges are all sent. A 100 KiB reply does not push out the rest. An old reply is read again by offset, within the K1 limits, never from another thread, and with project reading off. A decision from exchange 3 is still sent, through the note, after 40 exchanges. A bad, missing or credential-bearing note leaves the reply intact. A long exchange sets `dropped` truthfully. An edit survives a restart and is given to the next update. A fork gets no later fact. The preview stays free of note text at every byte cut |
| 5 | One answer covers three CLIs. An old answer covers only providers already used. A direct call without coverage reads nothing. "No" beats `all`. Turning off in the middle of a turn stops the next read |
| All | Old databases open, and a copy made before the change still reads the same. Replayed keys return the first receipt. K3a, K1 and run tests pass |

## Desktop work

- [x] **Selector** in the message box: "Trò chuyện" (default) and "Đội làm". It returns to "Trò chuyện" after a hand-over, on a new conversation and on reopening. Without a team, "Đội làm" opens team set-up only when picked. During a pending turn or an active run it cannot change, and says why.
- [x] **CLI, model and effort** stay a menu in the box for the whole conversation. Today it becomes a plain label after the first message. Picking another provider shows one line: "Codex sẽ nhận bản ghi nhớ và các lượt gần nhất." No dialog. The choice can be undone before sending.
- [x] **Who wrote it:** each reply is headed by its own CLI. A quiet divider marks a change.
- [x] **Hand-over card** lists every CLI team, not only those with the same Lead. It has a Lead menu, names the exact team, and says when Lead and reviewer use the same CLI. A draft stays visible while the person asks about it.
- [x] **Long replies** show in full. A reply marked `partial` says "Câu trả lời bị ngắt" with "Viết tiếp", which sends an ordinary message. `cut` and `masked` each get one quiet line. A `credential_refused` failure says what happened.
- [x] **"Ghi nhớ"** in the conversation menu: read, edit, remove. A small line appears only when `dropped` is true. Nothing asks for confirmation.
- [x] **Reading question** once per project, with "Áp dụng cho mọi dự án" unticked. Settings shows both switches.
- [x] Words follow the choice: "Nhắn cho Claude Code" in chat. "Lead" appears only with a team.
- [x] Tests for each point, the real-Core contract suite, and a screen check at 1024 pt in light and dark mode, including the final scrolling of step 1.

## Where each part is shown

Checked against the code on 2026-12-25. Core tests are in `native/src/store/discovery/tests.rs` unless another place is named. All use CLI doubles.

| Part | Tests |
| --- | --- |
| 0 | `k3b_long_replies_each_cli_saved_previewed_and_read_back` (`k3_live_replies.rs`), `k3b_encoded_paging_controls_and_reads`, `k3b_partial_reply_every_byte_and_strict_envelopes`, `k3b_cut_design_and_team_choice_are_refused_and_lead_choice_is_exact`, `k3b_masks_never_persist_source_or_failed_reply`, `masking_review_tests.rs` |
| 1 | `k3b_direct_prompt_and_surviving_draft`, `project_read_02_off_prompt_and_step_golden` (e2e) |
| 2 | `k3b_every_cli_gets_the_note_and_the_earlier_replies`, `k3b_lead_adoption_replay_cancel_failure_and_migration`, `k3b_interrupted_new_cli_and_design_change_adopt_only_on_success`, `k3b_unknown_model_is_refused_before_a_cli_call` (`k3_live_replies.rs`) |
| 3 | `k3b_second_draft_first_text_then_edit_decide_and_redraft`, `k3b_cut_design_and_team_choice_are_refused_and_lead_choice_is_exact`, `k3b_lead_choice_starts_only_what_was_reviewed_and_keeps_the_talk_private` (e2e: both choices, stale digests, a finished run with no private text in its prompts) |
| 4 | `k3b_second_context_twenty_exchanges_and_large_latest`, `k3b_second_saved_reply_read_without_project_consent`, `k3b_a_reply_of_another_conversation_is_never_read`, `k3b_second_note_forty_turns_bad_notes_and_partial_note_cut`, `k3b_bad_notes_that_were_asked_for_leave_the_reply_intact`, `k3b_context_says_truthfully_what_was_dropped`, `k3b_edited_note_survives_a_restart_and_reaches_the_next_update`, `k3b_second_fork_copies_only_own_past_and_note`, `k3b_review_code_masking_live_every_byte_and_note_never_visible` |
| 5 | `reading/tests.rs`: `k3b_second_read_scope_all_project_no_and_replacement`, `k3b_second_old_read_coverage_is_frozen_once`, `k3b_no_beats_all_and_a_direct_turn_without_coverage_reads_nothing`, `revocation_between_reads_scrubs_all_earlier_outcomes_even_after_reallow` |
| Desktop | `RustConversationTests`, `ConversationTests`, `ConversationViewTests`, `DiscoveryLayoutTests`, `ScrollFollowWindowTests`, `HandoverCardTests` |

## Risks

- **The note can be wrong or miss something.** It is written by a model. The person can edit it and the full conversation stays. Doubles prove what is sent, not how good the answers are. That needs a comparison on real CLIs, with the owner's approval.
- **A turn that updates the note ends later than its last visible word**, because the note follows the reply.
- **More content reaches a second provider** when the person changes the CLI. The line under the box says so, and picking the CLI is the consent.
- **One question covers more than before.** The wording must say that file contents go to whichever CLI the person picks, now or later.

## Why not simply a larger number, or none

- A larger number moves the cliff. A 17 KiB answer would fail at 16 KiB.
- No limit breaks other things: a conversation over the 4 MiB frame could not be opened again, and one long reply would push out the rest of the context.
- 128 KiB is the size `provider.rs` already accepts from a CLI.

Checked on 2026-12-23: [T3 Code](https://github.com/pingdotgg/t3code) limits what an agent reads back (30,000 bytes a page, with an offset to continue) and records what it left out of a handoff. [Claude Code](https://code.claude.com/docs/en/mcp) saves a tool result over 50,000 characters, or 25,000 tokens, to a file and gives the model a reference. In Omni a saved reply already has a stable address, its thread and version, so chat needs no separate store. Results between agents and from MCP tools do, and are [planned on their own](LONG-AGENT-CONTENT.md).

## Must not change

- The person alone hands over work, approves the plan and accepts the result. Neither chat text nor the note is an approval.
- The provider sandbox, denied tools, K1 limits, run gates and the control lane limits.
- Workers get only the approved goal, their task and their granted files.
- No credential is read, copied or stored. Apart from the narrow masking rule in section 0, `check_text` keeps its results, and part 0 gets its own security review before a release.

## Checks

```sh
(cd native && cargo fmt --check && cargo clippy --locked --offline --all-targets -- -D warnings)
(cd native && cargo test --locked --offline --no-fail-fast -- --test-threads=4)
bash native/test-swift-contract.sh --require-i4b "$PWD/apps/macos/OmniKit"
```

Run the Rust suites one after another: their timing tests fail when several run at once. Update `IPC.md`, `LEAD-DISCOVERY.md`, `LEAD-CONTINUITY.md` and `SECURITY-PRIVACY.md`. Core changes, so the P16 pins rotate before the next beta. Do not commit or push without the owner's word.

## Trial with real CLIs · 2026-12-25

The owner approved at most 12 calls on a throwaway project. 11 were made, with Claude Code 2.1.355, Codex 0.171.0 and AGY 1.6.4 at their default models, straight against Core. All ten turns ended `done`.

| Checked | Result |
| --- | --- |
| Claude, Claude, Codex, AGY, Claude in one conversation | Each one knew the earlier decisions |
| Long reply | 16.8 KB from Claude kept whole. The next turn asked for a note. |
| Note, written by Codex | 4 of 4 decisions right, and the guide marked as not confirmed. The one after it needed no new note. |
| Detail from the middle of the long reply | AGY read the old reply again by itself, two calls, and gave the three right numbers |
| Hidden blocks, Claude and Codex | The settings and the command that repeated the value were hidden, live and in the database. Text and code around them stayed. |
| Ordinary login code, Express and React | Nothing hidden |
| Hand-over written by AGY and by Claude | Both valid on the first try. No team was started. |

| Turn | Whole turn | First text |
| --- | --- | --- |
| Claude, short | 5 to 14 s | 3 to 8 s |
| Claude, 16.8 KB | 68 s | 10 s |
| Codex | 12 and 84 s | 1 s before the end |
| AGY, with one re-read | 44 s | 41 s |

**Seen:** Codex showed neither text nor a reasoning summary for 83 s in one turn. Core gets nothing from it until the reply is whole.

**Not tried:** the desktop app with real CLIs, a team run from a hand-over, a reply cut in the middle, project reading, and more than five turns in one conversation.
