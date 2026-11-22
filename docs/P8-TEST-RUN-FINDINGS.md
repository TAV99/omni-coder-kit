# omni-p8-test run findings and fix plan (2026-11-14)

The first real squad run (`~/Documents/omni-p8-test`, a two-task landing page) took
about 10 hours of wall clock across 14 dual sessions. Twelve ended `BLOCKED`; LANDING-1
integrated in the eleventh, LANDING-2 is still open. The goal of this plan is one
smooth session: a failure that has a known cause gets a bounded correction inside the
same session, and the orchestrator can name that cause from the tool response alone.

## 1. What happened

| Session | Hours | Ended on | Root cause | Status |
|---|---|---|---|---|
| 08d59c26 | 0.4 | `DUAL_TASK_CONTEXT_UNAVAILABLE` | context under a role skill dir is excluded from snapshots | fixed d37de79, e0a2dee |
| 199ce3e1 | 0.5 | coverage STALE, `DUAL_MCP_RESPONSE_TOO_LARGE` | inspect copied the whole receipt | fixed 4e5c840, fd89bdd |
| b5057a4c, 9e0782b2 | 0.4 | `OWNER_BUSY`, scout terminal | recovered session kept old scout state | fixed b71968a |
| 0d1e76af | 7.8 (overnight) | `DUAL_TASK_CONTEXT_UNAVAILABLE` | `.agents/skills` context excluded | fixed e0a2dee |
| 03e85233 | 0.4 | `DUAL_PRIVATE_SETUP_DRIFT` | `.vitest-cache` counted as drift | fixed 762940c |
| 6b605443 | 0.6 | `DUAL_MCP_COMPLETION_ERROR` "Isolated QC failed" | real code masked by MCP | **open (F1)** |
| bdae2cd2 | 0.4 | `DUAL_QC_WORKSPACE_MUTATION` | npm bin links | fixed c465a2a, 13c68a6 |
| b9269199 | 0.7 | `SEED_FAILED` → `DUAL_WORKER_EXECUTION_FAILED`, correction refused | seed cause dropped; code unclassified | **open (F3, F5)** |
| 584b6639 | 2.8 | `CAPABILITY_BLOCKED`, `NEEDS_PROCESS_EVIDENCE` | host sleep past the 120 s lease | fixed 4ee8a7c |
| 5f4f56ed | 1.5 | `DUAL_COVERAGE_REVIEW_INVALID`, then `REVIEW_COVERAGE_INVALID` | review brief had no coverage contract; chunk contradiction unclassified | fixed f9f31e8, 0f14cc5 |

## 2. Systemic problems

1. **One failure ends the session.** `BLOCKED` is terminal, so each new failure cost a
   re-bootstrap, a fresh scout and a coverage approval (30–60 min). Corrections were
   refused whenever the failure code was unclassified (b9269199, 5f4f56ed).
2. **Causes are hidden from the orchestrator.** MCP replaces unknown codes with a generic
   `DUAL_MCP_*_ERROR`; coverage validation errors and seed failure messages are not
   persisted, so the orchestrator read worker workspace files to find them.
3. **Chunked review is slow and blind.** A 32 KiB envelope with ~15 KiB of contract leaves
   ~17 KiB of diff per chunk: 5 chunks (attempt 1) and 10 chunks (attempt 2), about
   70 s each plus setup. A chunk sees a slice of a file, so it reports false findings at
   SVG/CSS cut points and cannot verify dimensions outside its slice.
4. **Operational traps.** `omni dual bootstrap` outlasts the Codex exec tool timeout
   (the session was created, the client saw TIMEOUT); after `omni dual daemon stop`
   the MCP server answers `DUAL_DISCOVERY_MISSING` without saying how to restart.

## 3. Fixes

Done before the next Codex window (this change set):

- **F1 — MCP keeps the original code.** When a daemon error code is not public, the
  tool error still carries it as `details.cause_code`, so `DUAL_QC_*`,
  `DUAL_CORRECTION_CLASSIFICATION_REQUIRED` and similar are visible.
- **F2 — the failure summary names the validation errors.** A coverage review or
  decision-log failure records its first errors in the outcome summary.
- **F3 — seed failures keep their message.** `*.seed-failure.json` stores the sanitized
  error message, so a rate limit or auth failure is diagnosable.
- **F4 — the discovery error says how to recover.** `DUAL_DISCOVERY_MISSING` tells the
  orchestrator to run `omni dual daemon start`.

Approved and done (2026-11-14):

- **F5 — seed failures are harness failures.** An outright seed failure (exit code set,
  not timed out) is `DUAL_DISCUSSION_SEED_FAILED`, classified harness/`worker_launch`;
  a kill mid-seed keeps `DUAL_WORKER_EXECUTION_FAILED` and its automatic recovery.
  Rate-limit waiting for seeds (WAITING_RUNTIME) is still open.
- **F6 (part) — chunk prompts agree with the contract.** The per-chunk text no longer
  says "never claim checks for unseen code" (it contradicted the Review coverage
  contract); a file cut across chunks is labelled "Part i of n", so a cut is not a
  defect. Still open: sending the task input once per review. Chunks share one
  conversation, but a discussion re-seed mid-review would leave later chunks without
  the task contract, so it needs a re-seed-safe design first. Budget unchanged.
- **F7 — bootstrap no longer times out.** `session.resume` waited on the 500 ms
  discovery timeout while the daemon dispatched the scout; it now waits up to 35 s.
- **F8 — unclassified failures are relayed.** `next_action` is
  `relay_failure_to_human` when the correction policy cannot classify the failure,
  instead of a `request_correction` it would refuse.

## 4. Run c2f42f52 (2026-11-14, after F1–F8)

Bootstrap, context questions (answered by the orchestrator in under a minute, twice),
a single-pass review (about 1 min, three real findings) and the automatic NEEDS_FIX
correction all worked. The session blocked on attempt 2:

- **F9 — the correction worker did not see the findings (fixed).** `correction_context`
  carried only the reason; it now carries the previous rejection's findings verbatim.
- **F10 — preserved attempts exhausted the write fence (fixed).** The fence walked the
  whole project, including 11 preserved attempt workspaces with their own
  `node_modules` (189k of 207k entries), and refused at 200k. Daemon re-dispatch of
  undelivered context then repeated the refusal every ~90 s until the orchestrator
  blocked the session. Other attempts' workspaces are no longer walked. The old
  sessions' workspaces were moved to `~/Documents/omni-p8-archive/`.
- **Still open:** context re-dispatch after a pre-launch refusal is unbounded (each
  retry walked the tree synchronously for ~80 s); the refusal message lives only in
  `worker_start.error`, not in the ledger.

## 5. Run 9d288f0b (2026-11-14, after F9–F10)

F9 and F10 worked live: attempt 1's two WARNING findings reached attempt 2's
`correction_context`, and the fence passed. Attempt 2's scout then stalled: the
discussion received the scout question for argon (agy/sonnet) at 07:55:12 but never
recorded a `dispatch_intent` (about 40 s in earlier turns), and no process started.
The watchdog aborted after 300 s (`DUAL_NO_WRITE_PROGRESS`); the discussion close
could not prove quiescence, so the run never settled, the lease expired and the
session blocked on `NEEDS_PROCESS_EVIDENCE`. No host sleep.

- **F11 — daemon diagnostics were discarded (fixed).** stderr went to `/dev/null`;
  it now goes to `.omni/runtime/dual/daemon.log`.
- **F12 — a watchdog abort with no live child now settles (fixed).** The ledger proves
  quiescence when every tracked child exited; the outcome is recorded instead.
- **F13 (run c3b7f3cb) — chunk reviews flagged what they had not seen yet (fixed).**
  Attempt 1's worker review found one real ERROR (SVG text ~6px on mobile). Attempt 2's
  review returned NEEDS_FIX on six WARNINGs that only said index.html's chunk had not
  seen src/style.css. The chunk prompt said "report missing cross-chunk context as a
  risk/finding" and gave no position; worst-wins aggregation made it NEEDS_FIX. Chunks
  now know "i of N" and report unseen code as a risk only.
- **F15 (run c3b7f3cb) — discussion questions expired in the queue (fixed).** Attempt 3
  (byte-identical to attempt 2, typecheck and 10 unit tests green) failed review with
  `RESULT_MALFORMED`: chunk 1 was created 11:52:13 with a 300 s TTL, received 11:54:08,
  dispatched 11:56:33, and its reply landed 11:57:14, one second after expiry, so the
  relay stored `stale/message_expired` and the phase saw no JSON. 9d288f0b's scout
  question expired the same way before dispatch. Phase questions now use 900 s, an
  expiry is asked once more, and a second expiry is the harness code
  `DUAL_DISCUSSION_MESSAGE_EXPIRED`. Where the 2–4 minutes of queue delay go is still
  open (fence 0.2 s per spawn and ledger derive 15–35 ms were measured and ruled out;
  the gaps sit between short probe processes about 23 s apart).
- **F16 (open) — a correction starts from the baseline.** Attempt N+1 gets a fresh
  workspace, so a one-line fix redoes the task; c3b7f3cb carried attempt 2's files over
  only because the worker read them by absolute path.
## 6. Runs 4c2bc1ae and f2522f66 (2026-11-15)

- 4c2bc1ae: attempt 1 passed QC with one WARNING; the session blocked on two
  contradicting operator messages (stale "retry review" after attempt 3 began).
- f2522f66: LANDING-2 integrated at attempt 1 (QC APPROVE, 0 findings), the first
  `TASK_VERIFIED` of the run, then blocked at `ACCEPTANCE`:
  - **F17 (fixed)** — the UI gate had no browser runner, so a required gate was always
    `UNAVAILABLE`. The daemon now owns a fenced Playwright runner (`ui_measure: true`).
    The machine still needs `npx playwright install chromium` (Playwright 1.65 wants
    headless shell 1254; 1228 was installed).
  - **F18a (fixed)** — `omni_dual_quality` executed a cycle without recording it.
  - **F18b (fixed)** — session acceptance checks of kind command had no path to a gate.
- **Open:** why the scout turn never dispatched (needs the daemon log from a rerun);
  `DUAL_NO_WRITE_PROGRESS` and `DUAL_TURN_STALLED` are unclassified, so F8 relays them
  to the user instead of granting a correction.

## 7. Run 9daa0c14 (2026-11-15/16, LANDING-3) and open notes

- F19 (review input overflowed with approval sources) and F20 (harness correction had no
  path to its policy/classification/grant) were found and fixed live; both then worked:
  attempt 2's review chunked normally, and the correction recorded policy, classification,
  grant and request in one step.
- O6 worked live: attempt 3 (after QC NEEDS_FIX, four real 3D lifecycle findings) started
  from attempt 2's three files byte for byte, with `carried_from_attempt: 2`.
- **Open (noted by the user, fix later):**
  - The worker slot is labelled `agy` in discussion bindings (`argon agy sonnet`) and in
    phase meta (`agy_version`), while the runtime is claude/sonnet. Show the real runtime
    (for example `worker_runtime: claude`).
  - After a harness correction the new attempt re-asks the worker's earlier context
    questions; carry answered replies forward (Orca keeps the worker's conversation on a
    follow-up).

## 8. Run ae104a25 (2026-11-16): first VERIFIED session

LANDING-3 went from bootstrap to `VERIFIED` in one session: attempt 1 carried the previous
session's attempt-3 files byte for byte, the worker review needed 3 chunks (F6; the
previous session needed 10 at ~7 min each), Codex QC returned APPROVE with 0 findings,
integration at 03:48, three quality cycles and both session command checks passed
(F18a, F18b), and the UI gate measured 320/390/768/1280/1920 plus reduced motion in real
Chromium (F17) before `session.verified` at 04:02.

- The orchestrator's MCP server had to be restarted (it was loaded before F17/F18).
- The first `ui_measure` failed with `Page.captureScreenshot: Unable to capture screenshot`
  and the retry passed; it did not reproduce fenced or unfenced afterwards. Two
  `omni ui --resume` instances were running against the same Codex conversation at the
  time, so concurrent measurements are the likely cause. Open: refuse a second
  orchestrator on one session, and retry one screenshot failure inside the runner.
- Not done by omni: the integrated LANDING-3 files are uncommitted in the project.
- **Open (found 2026-11-16 at shutdown):** an orphaned p8 daemon (pid 59664, started
  2026-11-14) was still running beside the current one. `omni dual daemon stop` stops
  only the daemon its discovery file names, so a daemon that lost its discovery and lock
  lived on through every later restart. It had to be stopped by signal. Check whether
  a daemon that loses its lock exits, and whether it could still append to the ledger.
- **Fixed (2026-11-18): orphaned daemon.**
  - **How it can happen.** Production passes no health probe, and a live pid counts as the lock holder, so a live daemon's lock is never taken through acquire. What produced the orphan is the shutdown path:
    - `closeServer` closes HTTP first, so `daemon stop` sees the connection refused and reports the daemon stopped.
    - The process then waits for its drains, releases the lock and resolves `stopped`.
    - `omni-daemon.js` never exited after that, so any lingering handle (a timer, a child, a socket) kept a process with no lock, no discovery and no port alive.
    - It still held the authority store and could append to it. The same follows when the runtime files vanish under a live daemon.
  - **The fix, following Orca's orcad** (`onExclusivityLost` → shutdown with a deadline → `process.exit`):
    - **Lock check.** The lock handle can say whether the file on disk still names this daemon (`isHeld`).
    - **Write guard.** The authority store refuses every append while the guard says the lock is lost. Revision-scoped stores share the guard, and a daemon that lost its lock keeps the ledger closed to the end.
    - **Watchdog.** Every 5 s (`OMNI_DUAL_LOCK_CHECK_MS`) the daemon checks its lock; once it is lost, it logs `daemon.lock.lost` and shuts down.
    - **Exit.** The entrypoint exits once a daemon that ran has stopped, and after a 60 s deadline when the shutdown hangs.
    - **Stop reaches orphans.** `omni dual daemon stop` also stops the other `omni-daemon.js --workspace <root>` processes of the workspace: SIGTERM, then SIGKILL after 3 s. It leaves alone the daemon it just stopped, which exits on its own.
  - **Tests.** `test/dual-daemon-orphans.test.js`, including the real entrypoint exiting after a stop and after its runtime dir is removed.

## LANDING-4, session 46e7d119 (2026-11-20): review hung, controller blocked the session

- **What happened.**
  - Bootstrap, coverage reconnaissance, the worker's context questions (four questions, answered by context reply), scout and implement all ran cleanly. Implement wrote 1035 lines of Playwright tests in 5.4 min, and phase meta recorded `resolved_model: claude-sonnet-5-5`, so M2 works live.
  - The worker review was split into five chunks. Chunks 1–3 returned APPROVE, and chunk 4 got its APPROVE response at 06:31:16Z.
  - Then the daemon went silent: no chunk-4 evidence and no chunk 5. It had no child process and 0% CPU, while lease renewals went on.
  - At 06:41Z the controller called `session.blocked` with that lease still active, so the attempt became terminal.
- **Diagnosis**, from the inspector of the live daemon and `sample`:
  - The libuv threadpool was wedged. `fs.promises.stat('/')` and `dns.lookup('localhost')` inside the daemon never answered, and a `FSReqPromise` stayed pending, while `setImmediate` ran and all four libuv workers sat idle in `uv_cond_wait`.
  - The turn watchdog had already logged `turn-complete` for chunk 4, so nothing watched the wedged step.
  - The load behind it: `check()` re-hashed the private `node_modules` (313 MB, 16,831 files, about 8 s with a ledger `derive()` every 50 files) before and after every relay call and before every spawn. That is about nine times per review chunk, and it was also the silent ~28 s after every chunk.
  - 40 back-to-back fingerprints in a separate process did not wedge, so the exact trigger is still unknown.
- **Fixes:**
  - The private dependencies are verified once at the start and once after each worker run (relay dispatch, implement, final collection) instead of in every check.
  - The daemon probes its own fs every 30 s. After two probes unanswered within 20 s it logs `daemon.io.wedged` and stops, and the entrypoint deadline makes it exit, so the lease lapses into a classified harness failure.
  - `session.block` is refused while any lease is active (`DUAL_SESSION_BLOCK_LEASE_ACTIVE`), and the controller workflow says so.
- **Not fixed:** the exact libuv trigger. The next run will show whether one verification per worker run removes it.
- **Found while recovering the run:**
  - The wedged daemon did not exit after `daemon stop`, nor after SIGTERM. The log shows `shutdown exceeded 60000ms — exiting`, so the deadline fired, but `process.exit` itself hung, because Node joins the threadpool on exit.
  - The deadline now SIGKILLs its own process.
  - The daemon was killed by hand, and session 46e7d119 was archived to `dual-history/` with its attempt workspace intact.

## LANDING-4 with an agy worker, session 1e06e19c (2026-11-21)

The user switched worker-1 to `agy / gemini-3.8-flash-high / high` while Claude was out of quota. The controller stopped the daemon and archived the waiting session `06ca1786` as pristine. The hook rightly stopped it from editing the binding itself, so the user ran setup. Three attempts then failed on omni issues:

1. **`DUAL_DISCUSSION_SEED_FAILED`: the Claude CLI was started with a gemini model.**
   - `createDaemonDiscussionHost` resolved the worker runtime once, when the daemon started (claude at the time), but read the model on every run.
   - Fix: without an explicit runtime, the isolated slot and the shared worker adapter follow the binding on every use, with one adapter cached per runtime.
2. **`RESULT_MALFORMED`: agy ended its scout with an empty reply.**
   - agy read the workspace and ran typecheck and tests. Then it tried to read `turn-progress.ndjson` outside its workspace, was refused (isolation working as designed), and ended the turn with an empty `response`.
   - The relay rejects such a reply before it becomes a message, so the phase failed at once, without the bounded nudges a malformed body gets.
   - Fix: a rejected reply is nudged too. The nudge first records a reply that closes the open question (questions and replies must alternate), then asks for the full phase JSON. It is nudged at most twice.
3. **`OUTCOME_UNKNOWN`: both agy scout calls timed out.**
   - The discussion turn limit was 110 s under a 120 s ceiling. The same scout had taken 128 s in attempt 2.
   - Fix: the ceiling is now 300 s, and an agy discussion turn defaults to 270 s. Claude and Codex keep 110 s.
4. **Attempt 3 left the session stuck in `NEEDS_PROCESS_EVIDENCE`.**
   - Both agy calls were killed at the turn limit and recorded `exited` with `exit_code: null`.
   - Only watchdog stops counted ledger exit evidence as quiescence, so the run never settled: the operation stayed active and the lease expired under the live daemon.
   - Fix: `OUTCOME_UNKNOWN` joins the watchdog codes that settle on ledger exit evidence of every child. It is then classified as a harness failure (`worker_launch`), so the bounded harness retry takes over.
   - The stuck session `1e06e19c` (source untouched) is archived and LANDING-4 is rerun on the fixed omni.

## LANDING-4 with an agy worker, session 4e90ce56 (2026-11-21)

1. **Attempt 1 ran cleanly.** agy asked one context question (Chromium for Playwright), the orchestrator answered, and the reply reached the resumed attempt. The handoff held the three allowed files. The orchestrator's own review rejected it with seven test-harness findings (L4-F1..F7).
2. **The independent reviewer ran beside the orchestrator's review and was wasted.** It started on attempt 1 at handoff. The orchestrator rejected the attempt 75 s later, so the reviewer's result belonged to a superseded attempt and was refused as `DUAL_REVIEW_INPUT_INVALID`. No budget is lost (the reviewer role sets no `max_turns`), but about 2 minutes of reviewer time are. Open: stop a running review when its attempt is rejected, recorded as superseded and not counted against the budget.
3. **Attempt 2 failed `DUAL_ISOLATED_EVIDENCE_INVALID` although the worker was right.**
   - The correction carried attempt 1's candidate (all three files) forward. agy fixed only `tests/landing.spec.ts` and claimed only that file.
   - The runner measures changes against the original baseline, so it saw three files, and required the claim to match exactly.
   - The failure is unclassified, so the authority asked the user to reopen the task, and the orchestrator read it as the worker listing too few files.
   - Fix: a carried correction may leave carried files out of its claim. Every claimed file must still be measured, and every measured file must be claimed or carried.
4. **The context replies of earlier attempts do not reach a new attempt.** Attempt 3 (started from the baseline after the reopen) asked the WebGL2/SwiftShader question attempt 2 had already asked and had answered. Its `worker-contract.json` holds the goal and the findings, but no earlier reply; the Chromium text seen in attempt 2 came from the goal. Cost: one extra context round trip per attempt. Open: give a correction the answered questions of the same plan revision.
5. **After the reopen, attempt 3 was rejected (L4-F8, L4-F9) and the correction to attempt 4 was refused by the MCP tool schema.**
   - The authority allows it: a reopen starts a new budget series after its base attempt.
   - But `omni_dual_resume` capped `correction.expected_attempt` at 2, and status (`last_outcome`, `handoffRejection`) and the reject response capped `attempt` at 3.
   - The orchestrator read the schema error as an exhausted budget and blocked the session (`BUDGET_EXHAUSTED`). BLOCKED has no way back, so session 4e90ce56 cannot continue; attempt 3's candidate is preserved.
   - Fix: task attempts in the MCP server are bounded only by the authority (`TaskAttemptSchema`).
   - Fixed: `omni dual session unblock --reason …` (human-only, TTY, session id prefix typed back) returns a block taken while EXECUTING to EXECUTING when no lease is active (`session.unblocked`).

### LANDING-4 attempts 4–7 (2026-11-21/22)

6. Unblock and the MCP fix worked live: attempt 4 was accepted with `expected_attempt: 3`. The resumed orchestrator first still had its old MCP server (started before 9d517aa); daemon restarts do not reach it. Open: the MCP server should notice it runs stale code, as the daemon does with `build_id`.
7. Findings fell 9 → 3 (attempt 4) → 1 (attempt 6) → APPROVE (attempt 7).
8. Attempt 5 failed `DUAL_DECISION_LOG_INVALID`: the agy worker logged values for five user-decided dimensions, against its prompt. Worker fault, correctly classified; it exhausted the automatic budget and needed a user reopen. Open: name the delegated dimensions explicitly in the worker prompt.
9. After the reviewer approved attempt 7 the idle orchestrator was not woken; the user had to prompt it. Open.
10. Status exceeded the 64 KiB client cap (previous attempts and executions of one task); fixed by summarizing task history in status.
11. omni ui: its pane runs the orchestrator, not a shell, so after codex exits nothing can be typed; Start overwrote the saved Resume id with a fresh session. Open. `omni dual status` shows "Attempts : 0". Open.
12. Acceptance (2026-11-22): the first quality cycle failed `DUAL_QUALITY_SOURCE_DRIFT` and the controller's acceptance correction then failed `DUAL_ACCEPTANCE_CORRECTION_SCOPE_EXCEEDED`: the E2E validation rewrote `playwright-report/` and `test-results/`, and ignored files count as source by design. Fixed: test tool report directories are runtime paths; a correction that recorded them at start no longer counts them.
13. The production review needs Lighthouse, but the acceptance policy had no daemon-run measurement and the hook blocks the controller from running package binaries. The person had Claude measure it outside the daemon (median LCP 755 ms, CLS 0, initial JS 2.7 KB gzip). Open: a way to declare a measurement that needs a running server (preview + Lighthouse) as a daemon-run check.
14. Re-reviewing unchanged source after that measurement was refused (`DUAL_ACCEPTANCE_EVIDENCE_CONFLICT`: prepare returned the consumed execution). Fixed: a review that reported BLOCKED/UNAVAILABLE and nothing FAILED may be repeated with a fresh execution; decided verdicts stay immutable.
