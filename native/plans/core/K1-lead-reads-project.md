# K1 · The Lead reads the project in chat

- **Status:** approved by the owner on 2026-12-23 as proposed: one question per project, off until answered, with the limits below.
- **Source:** [Chat first](../CHAT-FIRST.md), Core item K1.
- **Goal:** the Lead can answer questions about the project's code and draft a hand-over that names real files.

## Baseline before K1

Paths are relative to `native/`.

- The chat prompt in `src/store/discovery.rs` says "Do not call tools" and carries only the conversation, the linked runs and the design. The Lead has never seen a file.
- `sandbox` in `src/provider.rs` denies every read under `/Users`, except the CLI's own state and a scratch folder. This is a strong boundary and should stay.
- Core already has safe readers in `src/context.rs`: `eligible`, `source_file`, `checked_path`, `read_text` and `check_text`. They refuse links, hard links, dotfiles, credential-like names and credential-like text.
- `src/tools/planning.rs` already lets a planning Lead ask Core for a lookup and get the outcome as untrusted data.

## Design: the Lead asks, Core reads

The CLI gets no new access. In a chat or design turn, the Lead may return a read request in place of its answer:

```json
{"read":[{"list":"src"},{"search":"checkout"},{"file":"src/cart.ts","from":1,"lines":200}]}
```

Core checks each request, reads the text and calls the Lead again with the outcomes marked as untrusted data. The Lead then answers or asks again, within the limits.

**Rejected:** giving the CLI read access to the project folder. Each CLI has different tools and flags, the sandbox would have to open, and Core could not say which files were read.

### Consent

- Reading is off until the person turns it on for the project. The desktop asks once, on the first message in a project. The question says that file contents go to the chosen CLI's provider.
- The answer is stored in Core per project identity, so an app setting cannot claim consent that Core never saw. The person can turn it off at any time. Turning it off stops the next read of a running turn.
- Chat text, replies and project files cannot turn it on.

### Limits

| Limit | Value |
| --- | --- |
| Read rounds per message | 3, so at most 4 CLI calls |
| Requests per round | 6 |
| Text per message | 48 KiB in total |
| One file | 400 lines per request |
| Search | 40 matches, one line each, up to 200 characters |
| List | 200 names, one folder level |

After the last round, Core tells the Lead to answer with what it has. A further read request fails the turn as `invalid_proposal`.

### What can be read

- **Rules:** those of `src/context.rs`, applied to every path component. In a Git project, ignored files are left out as well.
- **Added:** exact manifest names that `source_file` misses: `package.json`, `tsconfig.json`, `Cargo.toml`, `pyproject.toml` and `go.mod`. Without them the Lead cannot tell how a project is built. They pass the same credential check.
- **Refused or missing files** return a short reason to the Lead, with no content. They do not fail the turn.
- **Skipped folders** in projects without Git: `node_modules`, `target`, `build`, `dist`, `vendor`.

### What is saved

- The step records each read as path, line range, byte count and content digest. It never records the text or the search results.
- Search terms are saved, because the person needs to see what was looked for. They pass `check_text` first.
- The text lives only in the turn. A later message reads again, so it sees current files.
- The desktop shows one line under the reply, such as "Đã đọc 3 tệp", which opens the list.

### Contract

- `v1.health` adds `project_read_capabilities`: `{"version":1,"rounds":3,"bytes":49152}`.
- `v1.project_read` reads or changes the setting. `{"project":"…"}` returns `{"allowed":false,"revision":0}`. Adding `allow`, `revision` and `key` changes it, with a receipt for replays and a refusal for a stale revision.
- `v1.discovery_read` adds an optional `reads` array to a step. It is absent when nothing was read.
- With reading off, prompts, digests and stored steps keep the same bytes as today.

## Risks

- **Code leaves the machine earlier.** Today it leaves only for granted files in an approved run. The consent question and the visible list address this.
- **Instructions hidden in a file.** The Lead can only return a reply, questions, a design or another bounded read. It cannot run, write or approve anything. The person still sees the exact files and text on the hand-over card.
- **A secret the filter misses.** The credential check is a pattern list, not a guarantee. The consent text must not promise more.
- **Slower and more costly replies.** One message may use up to four calls. The person sees "Đang đọc dự án…" and can cancel between and during calls.

## Steps

Write each test first and confirm it fails for the expected reason.

- [x] **1. Setting.** Off by default. Allow, replay, stale revision, another project and a replaced folder at the same path.
- [x] **2. Off means unchanged.** A golden test compares the prompt and the stored step with today's bytes. A read request returned while reading is off fails the turn.
- [x] **3. Reads.** List, search and file ranges on a fixture project. A dotfile, link, hard link, `..`, absolute path, ignored file, binary, oversized file and a file with a credential are each refused without content.
- [x] **4. Limits.** Rounds, requests and bytes are enforced across the whole message, not per call. The last round forces an answer.
- [x] **5. Record.** The step lists what was read. A marker string placed in a read file appears nowhere in the database, logs or diagnostics.
- [x] **6. Cancel, turn off, restart.** Cancel between and during calls. Turn reading off in the middle of a turn. Kill Core in the middle of a round: the turn ends as it does today, with no second answer.
- [x] **7. Control stays fast.** With a turn reading a large fixture, `cancel`, `snapshot` and `health` answer in under 500 ms. No read runs under the state lock.
- [x] **8. Docs.** `IPC.md`, `LEAD-DISCOVERY.md` and `SECURITY-PRIVACY.md`.

### Completion evidence · 2026-12-23

The steps above are supported by the current implementation and tests, together
with the owner's report that fmt, Clippy, the full Rust suite and the Swift
contract (10/10) passed outside this sandbox. Those checks were not rerun during
this documentation-only closeout. No total Rust test count was supplied. The
original test-first/red-phase sequence is not established by the current files.

| Step | Evidence (paths relative to `native/`) |
| --- | --- |
| 1 | `tests/e2e/project_read.rs`: default/replay/stale/project-isolation and replaced-folder cases; `src/store/discovery/reading/tests.rs`: old allow receipt cannot re-enable consent. |
| 2 | `project_read_02_off_prompt_and_step_golden` compares exact prompt and stored step bytes; the adjacent off-mode test refuses model read requests. |
| 3 | E2E range, manifest, list/search, refusal, link, oversized-file and Git-ignore cases; reader unit tests cover whole-file screening, path swaps and Git subfolders/linked worktrees. |
| 4 | E2E invalid request/envelope, four-call limit and shared message-byte-budget cases; `Reader` retains its byte budget across rounds and the fourth call requires an answer. |
| 5 | `project_read_05_metadata_not_source_or_instructions_in_journal` checks the marker is absent from the response, SQLite and WAL. Reader audits store metadata only; source outcomes stay in memory. The discovery read path adds no source logging; `scripts/diagnostics.py` exports an allowlisted health projection without querying discovery/audit content. Generated replies may still quote source, as documented in `LEAD-DISCOVERY.md`. |
| 6 | E2E first/second-call cancellation, revocation and restart cases; reader unit tests cover revocation between requests, removal of earlier outcomes and scan cancellation. `run` checks cancellation between calls and restart never resumes a pending turn. |
| 7 | `src/service/project_read_tests.rs::project_read_scanning_keeps_controls_below_500ms_and_cancel_ends_scan` dispatches health, snapshot, cancel and discovery cancel during an active 2,000-file fixture scan. `launch_discovery` holds the state lock only for setting/audit database closures, outside reader and provider work. |
| 8 | `IPC.md`, `LEAD-DISCOVERY.md` and `SECURITY-PRIVACY.md` describe the implementation, including list audit fields `path`, `operation:"list"`, `bytes:0` and `outcome_bytes`; no list entry counts or returned names are stored. |

## Must not change

- The provider sandbox and the CLI arguments.
- Team proposals, runs, workers and reviewers. They get nothing from chat reads.
- Design approval, the hand-over card, the plan gate and candidate acceptance.

## Afterwards

- **Desktop, by Claude:** the consent question, "Đang đọc dự án…", the list of files read and the switch in Settings.
- **K2** builds on this. The Lead can propose each worker's files because it has seen them. The person still approves the exact grants.

## Checks

- [x] fmt — passed outside this sandbox, reported by the owner.
- [x] Clippy — passed outside this sandbox, reported by the owner.
- [x] Full Rust suite — all green outside this sandbox, reported by the owner; includes the K1 tests cited above.
- [x] Swift contract — 10/10 outside this sandbox, reported by the owner.
- [ ] Legacy-binary rollback drill — not run for this package. Additive schema review is not a substitute for running the legacy binary.

Reproduction commands:

```sh
cd native
bash setup.sh
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline --test e2e project_read
cargo test --locked --offline --no-fail-fast -- --test-threads=4
cd .. && bash native/test-swift-contract.sh --require-i4b
git diff --check
```

## Prompt for the coding agent

> Implement K1 in the Rust Core of Omni Native: the discovery Lead may ask Core to read project files, and Core reads them within fixed limits after the person has allowed it for that project.
>
> Work in the Git worktree and branch you were given. Read `AGENTS.md`, `native/ARCHITECTURE.md`, `native/LEAD-DISCOVERY.md`, `native/SECURITY-PRIVACY.md` and `native/plans/core/K1-lead-reads-project.md` first. Confirm the section "Baseline before K1" against the code before you design, and say if any point is wrong.
>
> Follow the plan's steps in order. For each step, write the test first, see it fail for the expected reason, then write the smallest change that passes. Put the reader in a new module, `native/src/store/discovery/reading.rs` or similar. Reuse `src/context.rs` and the existing bounded Git helper. Add no dependency.
>
> Limits:
> - Change only `native/`. Do not edit Swift, `native/scripts/release.py`, `native/scripts/diagnostics.py`, `native/evidence/` or `scripts/core-reliability/`.
> - Another agent is changing `src/engine.rs`, `src/interaction.rs`, `src/graph/`, `src/store.rs` and the policy parts of `src/store/discovery.rs`. Keep your edits in `discovery.rs`, `service.rs` and `store.rs` small and local.
> - Do not change the provider sandbox or the CLI arguments. The CLI never gets access to the project.
> - Use CLI doubles only. Do not call a real Claude, Codex or Antigravity CLI, sign in, or change credentials.
> - Do not touch `~/.omni-native`, `~/.omni-native-dev` or any running Omni app. Stop only processes you started.
> - Do not commit or push. Leave the changes in the worktree for review.
>
> Report in English: what changed in each file, the result of each check with test counts, any departure from the plan, and what is still unverified. If a consent, privacy or permission rule is open, stop and ask.
