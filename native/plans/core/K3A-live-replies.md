# K3a · Live replies and clear errors in chat (Core)

- **Status:** approved by the owner on 2026-12-23. Step 1 of [K3](K3-live-direct-chat.md). Implemented by Codex and accepted after review on 2026-12-23. See [LEAD-DISCOVERY.md](../../LEAD-DISCOVERY.md) for the behaviour as built.
- **Goal:** the desktop can show a conversation's reply and reasoning summary while the CLI is still writing, and can say why a turn failed.
- **Scope:** `native/src`, its tests and docs. No Swift. No new dependency.

## Contract

The desktop is built against this text. Do not change names without saying so in the report.

`v1.health` adds:

```json
{"discovery_preview_capabilities":{"version":1,"text":["claude","agy"],"thinking":["claude","codex"]}}
```

New method `v1.discovery_preview` with strict params `{"thread":1,"version":3}`. It always answers at once from memory:

```json
{"thread":1,"version":3,"generation":1,"revision":7,"state":"answering","text":"Xin chào","thinking":"Người dùng hỏi…"}
```

| `state` | Meaning |
| --- | --- |
| `none` | Nothing in memory for this thread and version: finished, cancelled, never started, or Core restarted. Read `v1.discovery_read`. |
| `waiting` | The CLI was started and nothing has arrived. |
| `thinking` | Reasoning text has arrived, no reply text yet. |
| `answering` | Reply text has arrived. |
| `reading` | The CLI asked Core for project files. Core is reading or starting the next call. |
| `complete` | The CLI sent its final result. Core is checking and saving it. |
| `unavailable` | Preview was turned off for this call. The turn itself continues. |

- `generation` counts CLI calls in the turn (K1 allows up to four). A new call clears `text` and `thinking`. `revision` grows with each visible change and never goes back within a turn.
- `text` and `thinking` hold at most 16 KiB each. An unknown thread is `none`, not an error.

A failed step's `output` stays `{"reason":R}` and may add `"exit"`, the existing `CliExit::evidence()` object. New reasons, for discovery steps only:

| `api_status` | `reason` |
| --- | --- |
| 401 | `auth_required` |
| 403 | `access_denied` |
| 404 | `model_unavailable` |
| 400, 413, 422 | `request_rejected` |
| 429 | `quota` |
| 500, 502, 503, 504, 529 | `overloaded` |
| other or absent | as today |

`routes::failure`, run evidence and retry rules keep their results.

## Work

### 1. Decode what each CLI sends

- **Claude:** `stream_event` lines, `content_block_delta` with `text_delta.text` and `thinking_delta.thinking`. Discovery adds `--settings {"showThinkingSummaries":true}` to the stream mode. Without it the CLI sends no thinking text. A local test with Claude Code 2.1.355 and Core's own flags and sandbox accepted it. Use a separate guard mode, so a run's Lead chat keeps its exact arguments.
- **AGY:** Core already runs it with `stream-json`. Its [documentation](https://antigravity.google/docs/cli/headless/) gives `{"event":"step_update","step_update":{"step_index":1,"step_type":"agent_response","state":"ACTIVE","text_delta":"…"}}` with incremental text. It does not say whether the `DONE` event repeats the text. Join deltas per `step_index`. A `DONE` delta that starts with everything already received for that step replaces it. Arguments stay the same.
- **Codex:** `item.completed` with an item of type `reasoning` and a `text` string adds a thinking paragraph. There is no partial reply text. Arguments stay the same.
- Unknown events, fields and types are ignored. A malformed line turns the preview off, never the turn.

### 2. Show only reply text

- A chat reply is JSON: `{"reply":"…","questions":[…]}`. Decode the top-level `reply` string while it is incomplete: escapes, `\uXXXX`, surrogate pairs, and a cut in the middle of any of them. A `reply` key at another depth does not count. `questions` text is not shown early.
- A top-level `read` key gives `reading` and no text. Design and team turns never publish `text`, but may publish `thinking`.
- Screen the raw and the decoded text with `check_text` and keep the 64-character held-back suffix of `src/stream.rs` for both fields. When the final result frame arrives, screen the whole text again, release the suffix and set `complete`.
- A credential in `thinking` hides thinking for that call only. A credential in the reply turns the whole preview off.
- `Preview` in `src/stream.rs` serves run chat and keeps its results. Share helpers where it is simple. Do not change its behaviour.

### 3. Keep a long stream from failing a turn

`capture_live` stops at 2 MiB of output. Partial messages repeat about 300 bytes of envelope for each piece, so a reply that passes today could fail once streamed. For discovery, do not retain Claude's `stream_event` lines or AGY's `ACTIVE` text updates once they have been observed. Keep the 2 MiB limit for retained output and add a 32 MiB limit for observed bytes. A tool step must still reach `parse_reply` and be refused.

### 4. Classify failures from the result, not from the conversation

With streaming, stdout holds model text. `execute_observed` searches all of stdout for words such as "rate limit", and `CliExit::from_process` parses all of stdout as one JSON value. For Claude's stream mode, both must use only the last line whose `type` is `result`. A failed turn about rate limits must not be reported as a quota error, and `api_status` must survive.

### 5. Where the preview lives

- In memory, one entry per active turn, outside the state lock, so a slow SQLite write does not delay it. Never take the state lock while holding the preview lock.
- `finish_discovery` removes the entry after the step is saved. Cancel removes the text at once. Late output from an old call or a cancelled turn is ignored.
- Nothing from a preview reaches SQLite, logs, diagnostics, prompts or evidence.
- The method uses the ordinary lane. The desktop polls it every 100 ms for each open pending conversation.

## Tests

Write them first, with CLI doubles only.

1. Unit: Claude, AGY and Codex frames cut at every byte, Vietnamese and emoji, `\u` pairs cut in half, `reply` nested deeper, `questions` before `reply`, a `read` request, a repeated AGY `DONE`, malformed and unknown lines.
2. Unit: a credential split across two pieces is never visible in either field, including one written with JSON escapes. Late output after cancel changes nothing.
3. E2E: a double that writes in steps with pauses. The first words are readable within 150 ms of being written. States go `waiting`, `thinking`, `answering`, `none`, and the saved step equals the final reply.
4. E2E: a project-read round shows `reading`, then a new generation.
5. E2E: more than 2 MiB of small stream pieces with a short final reply succeeds. More than 32 MiB fails with the existing output-limit path and leaves no process.
6. E2E: each `api_status` in the table, a failed turn whose text mentions "rate limit", and a crash with no JSON. The saved step has the right `reason` and `exit`, and no provider text.
7. E2E: a marker in thinking text appears nowhere in the database, WAL or logs. Kill Core in the middle of a reply: the turn ends as it does today and the preview is `none`.
8. Control: with four conversations streaming and polled every 100 ms, `v1.cancel` and `v1.health` stay under 500 ms.
9. Golden: arguments for Codex, AGY, Claude `turn` and Claude run `stream` are unchanged.

## Must not change

- The provider sandbox, denied tools, the prompt text, K1 consent and limits, run chat and `v1.reply_preview`.
- What is saved for a successful turn.
- Core waits for the CLI to exit before it settles the turn. Stopping it at the result frame could interrupt the CLI while it saves its own sign-in state.

## Checks

```sh
(cd native && cargo fmt --check && cargo clippy --locked --offline --all-targets -- -D warnings)
(cd native && cargo test --locked --offline --no-fail-fast -- --test-threads=4)
bash native/test-swift-contract.sh --require-i4b "$PWD/apps/macos/OmniKit"
```

Update `IPC.md`, `LEAD-DISCOVERY.md`, `P10.md` and `SECURITY-PRIVACY.md`. Report anything left undone. Do not commit or push.
