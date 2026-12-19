# I5B · Proposed live trial scope

**Approved by the owner in chat on 2026-12-19 ("Duyệt toàn bộ").** The approval covers Option A, account-default models for Codex and agy, the aliases `codex-main`, `claude-main` and `agy-main`, use of the three existing subscriptions with no API key or extra spend, and the steps, limits and stop conditions below. Model calls still wait for the owner's "chạy" after step 1. Any change or repeat needs new written approval. This proposal fills the [I5B approval table](I5-live.md#i5b--authorization-required) for one trial on the [selected candidate](I5B-candidate.md). Items marked **Owner to fill** have no default. The trial cannot start while any of them is empty.

## 1 · Build and environment

| Item | Proposal |
| --- | --- |
| Build | Package `native/target/i5b-7dcccc2d`, manifest `966f19d6…3d04`, Core `6c633c7b…ebd9`, from `c0e518ac` on `codex/worker-i4-integration`. Verify the manifest before and after. Stop on any mismatch. |
| Machine | This Mac: macOS 26.6.2 arm64, Node 24.16.0 (pinned in the package). |
| Launch-environment check | Rerun the [preflight](../../../scripts/core-reliability/i5_preflight.py) and its tests from the same shell immediately before the trial. A failure blocks the trial. |
| Operator | Claude Code in this session, CLI only. No GUI automation and no desktop app. |
| Stop authority | The owner, at any time, by saying "dừng" in chat. The operator also stops on its own at any [stop condition](#5--stop-conditions). |
| Core state | A new private `OMNI_NATIVE_HOME` under the session scratch directory, with its own socket. `~/.omni-native`, `~/.omni-native-dev` and the installed Omni app are never used. |
| Project | A new disposable directory recreated from the three [audit sources](../../../scripts/core-reliability/audit.py). Record its digest before and after. No Git remote, no other files. |
| CLI credentials | The CLIs use their existing sign-ins from the real home directory. The operator does not read, copy, print or change any credential or CLI configuration, and does not open `~/.gemini`. No login, logout, update or API key. |

## 2 · Roles, CLIs and models

The team matches the preflight: four roles and empty fallback lists.

| Role | CLI | Scope | Model sent to the CLI | Intended model (owner) | Account alias (non-secret) |
| --- | --- | --- | --- | --- | --- |
| Lead | Codex | Plan only | none (account default) | Sol 6.1 | `codex-main` |
| Editor A "Backend" | Claude | Edits `a.js` only | `claude-sonnet-5-5` | Sonnet 5.5 | `claude-main` |
| Editor B "Frontend" | agy | Edits `b.js` only | none (account default) | Gemini Hydrogen | `agy-main` |
| Reviewer | Codex, separate role | Review only | none (account default) | Sol 6.1 | `codex-main` |

**Owner decisions, 2026-12-19:**
- The Reviewer stays on Codex.
- The owner named Sol 6.1 for Codex and Gemini Hydrogen for agy, but does not know the exact model IDs.

Core passes a non-empty `model` verbatim as `--model`. A display name that the CLI rejects would fail the first call and, with zero retries, end the trial. This proposal therefore sends no model for Codex and agy, so each CLI uses its account default. Core runs Codex with `--ignore-user-config`, so the default comes from the account's model catalog, not from the local Codex configuration.

The report records the model a CLI reports in its output, if it reports one. If the reported model differs from the intended one, or none is reported, the route qualifies only as "account default on this date", not as Sol 6.1 or Gemini Hydrogen. This deviates from the [I5 plan](I5-live.md#i5b--authorization-required), which asks for explicit model IDs, and needs the owner's explicit approval. To qualify a named model later, supply its exact `--model` string and rerun under a new approval.

The Lead and the Reviewer both run on Codex. If Codex has no quota left, the trial cannot pass. Changing the team means a new reviewed preflight, not a substitution during the trial.

## 3 · Version checks

- **One explicit probe** before the run: `codex --version`, `claude --version` and `agy --version`, run once each from the reviewed executable paths. Record the exact output as the pins. Stop on an unexpected path, a missing CLI or output that is not a plain version string.
- **Automatic W5 probes** run before each editor call. These are local four-second `--version` checks and make no model call. A changed version stops the run.
- No other probe, help command or update check.

## 4 · Call, retry, time and cost limits

**Run policy** (fixed before planning, included in the assembly digest and checked at the plan gate):

```json
{
  "workspace": "isolated",
  "worker_context": "task",
  "max_parallel": 2,
  "max_worker_bytes": 65536,
  "worker_tools": {"max_calls": 4, "timeout_seconds": 60, "versions": {"claude": "<probed>", "agy": "<probed>"}},
  "run_budget": {"max_calls": 10, "max_auto_retries": 0}
}
```

**Why 10 calls.** Lead plan 1 + Editor A up to 4 + Editor B up to 4 + review 1 = 10. This is the exact ceiling for a clean run with no correction. The offline candidate used exactly 10, and stopped with `run_call_limit` at 9. Zero automatic retries means:
- no worker recovery;
- no CLI fallback;
- no quota wait;
- no correction round after failed tests.

Any of these stops the run instead.

**Risk with 4 calls per editor.** A real editor that needs more than four W5 calls fails its task. With zero retries, that ends the trial as a recorded failure. Option B below raises the limit.

**Owner decision, 2026-12-19: Option A.** Option B is kept for reference only.

| Limit | Option A (selected) | Option B |
| --- | --- | --- |
| W5 calls per editor dispatch | 4 | 6 |
| Run `max_calls` | 10 | 14 |
| `max_auto_retries` | 0 | 0 |

**Calls outside the run counter.** The plan uses a fresh Discovery thread before the run, and those Lead turns are not counted by `run_budget`. The operator caps them manually: **at most 8 Lead model calls in Discovery**. That includes questions, the design proposal and the team proposal. The operator counts them from the thread timeline and stops at the cap without asking for more.

**Model calls for the whole trial (Option A)**

| CLI | Discovery | Run | Total |
| --- | --- | --- | --- |
| Codex | at most 8 | 2 | at most 10 |
| Claude | 0 | at most 4 | at most 4 |
| agy | 0 | at most 4 | at most 4 |
| All | at most 8 | at most 10 | at most 18 |

Option B raises the Claude and agy runs to 6 each, for at most 22.

**Time.** 45 minutes wall clock from the preflight to cleanup, and 60 seconds per W5 call. When the deadline passes, the operator cancels the run and cleans up, whatever state it is in.

**Cost.**
- Only the existing CLI subscriptions are used. No paid API route, API key, credit purchase, plan upgrade or extra usage.
- If any CLI asks for payment, offers to switch to API billing or reports exhausted quota, stop at once.
- **Owner to fill:** confirm that using this quota on the three subscriptions is acceptable.

## 5 · Stop conditions

Stop immediately, preserve completed work and do not retry if:
- the manifest, a version or an executable path changes;
- any CLI asks to sign in or reports an expired sign-in;
- a quota, payment or API-billing message appears;
- a provider or route outside the table runs;
- a write lands outside `a.js` or `b.js`, or in the original project;
- the plan gate differs from the reviewed assembly;
- `run_call_limit`, `auto_retry_limit` or `worker_tool_denied` appears, or a tool frame is invalid;
- the Discovery cap or the 45-minute deadline is reached;
- the owner says "dừng".

To reconcile an uncertain response, read the existing run and timeline first. Never start another run to reset a limit. A repeat of any failed step needs new written approval.

## 6 · Trial steps

1. Rerun the preflight tests and preflight, verify the manifest and run the single version probe. Then report the paths, versions and project digest to the owner and wait for "chạy" before any model call.
2. Open a fresh Discovery thread with the Lead and ask for two independent JavaScript modules whose exported numbers sum to three. Answer questions within the Discovery cap. Review the design and record its digest.
3. Propose the team and policy above. Check the assembly: roles, scopes, empty fallbacks, pins, limits and the run budget. Start the plan, then confirm that the gate matches the assembly and that the budget shows 1 used, 9 left and 0 retries.
4. Approve the plan once. Check `v1.execution_report` and events every 15–30 seconds. Record each executor, handshake, call count, workspace proof and compaction.
5. Stop at `awaiting_human`. Do not accept, export, integrate, publish or push.
6. Verify the original project digest, one approval, no duplicate dispatch and the final budget counters. Stop the test-owned service, confirm the socket and workers exited and dispose of the private fixture after recording redacted evidence.

## 7 · Evidence and exit

- The report fills the [I5 table](I5-live.md#report-and-exit) with pass, fail, blocked or untested for each route.
- Recorded:
  - the source commit, hashes and OS;
  - the CLI versions and models;
  - limits and observed use, with the run budget counters kept separate from observed quota;
  - cleanup.
- Never recorded: prompts, file bodies, diffs, credentials, account identifiers beyond the aliases, and home paths.
- Out of scope:
  - Codex as an editor, other model routes, W7 private storage, quota or sign-in failure tests and fallbacks;
  - remote Git, delivery, signing and distribution;
  - the desktop app.
- A passing trial qualifies only the observed combination of build, CLI version, model, account alias and role.

## Approval

Reply in chat with:
1. ~~Option A or B.~~ Option A selected on 2026-12-19.
2. ~~The model ID and account alias for each role.~~ Models set as in section 2. Still needed: approval of the account-default deviation and of the proposed aliases.
3. A cost confirmation (section 4).
4. Approval of the steps, limits and stop conditions above, or the changes you want.

Then step 1 runs and pauses for "chạy".

## Step 1 result · 2026-12-19

No model call was made.

| Check | Result |
| --- | --- |
| Manifest | `966f19d6…3d04`. All 14 files verified before and after. |
| Preflight tests and preflight | Passed. Protocol 1, four passive profiles, run budget 10/0 kept at the plan gate with 1 call reserved, zero CLI launches, cleanup complete. Synthetic project digest `8993f6e10500ad4dbbf8851411789f4d3e044c68864c5b07e70de63e9019bcc9`. |
| Codex | First hit under the user's local bin, a symlink into the Codex standalone release 0.171.0. One candidate. Probe output `codex-cli 0.171.0`. |
| Claude | Resolved via PATH, the npm package under the pinned Node 24.16.0. One candidate. Probe output `2.1.347 (Claude Code)`. |
| agy | First hit under the user's local bin, a regular file. One candidate. Probe output `1.6.1`. |

These outputs become the W5 pins: `claude` → `2.1.347 (Claude Code)`, `agy` → `1.6.1`. The 45-minute clock starts when the preflight is rerun after the owner's "chạy".

## Trial 1 result · 2026-12-19

The run stopped at an approved stop condition. No retry and no repeat were made. [Redacted evidence](../../evidence/i5b/trial.json).

| Build and role | CLI version and model | Approved limit / observed use | Gate and execution evidence | Outcome |
| --- | --- | --- | --- | --- |
| Lead | `codex-cli 0.171.0`, account default (none reported) | Discovery 2 of 8, run 1 | Design `1ac3bcac…`, assembly `3619650a…`, gate matched, budget 1/9/0 at the gate | pass |
| Editor A | `2.1.347 (Claude Code)`, `claude-sonnet-5-5` | 1 of 4 W5 calls | `provider_error` on the first call after 4.8 s, no output | fail |
| Editor B | `1.6.1`, account default (none reported) | 3 of 4 W5 calls | Isolated workspace, scope `b.js`, checkpoint retained | pass for this task |
| Reviewer | `codex-cli 0.171.0` | 0 | Not reached | untested |

- **Run.** Status `failed` with `auto_retry_limit`, blocked reason `worker_recovery`. 5 of 10 run calls were reserved, with zero automatic retries.
- **Integrity.** One approval, two task starts, no replan, no duplicate dispatch.
- **Totals.** 7 model calls of the approved 18, about 3 minutes of the 45. The original project digest is unchanged.
- **Cleanup.** The service exited cleanly, the socket was removed and no CLI child remained.
- **Qualification.** No route is qualified as a whole trial. Neither Codex nor agy reported a model name, so those routes are "account default on 2026-12-19".
- **Claude's failure.** The cause is not visible: Core output and the service log contain no detail. Plausible causes:
  - the explicit `--model claude-sonnet-5-5` being rejected by this CLI;
  - one of Core's Claude flags not being accepted by 2.1.347;
  - a provider-side error.

  Earlier live runs used Claude with no explicit model. Finding the cause needs at least one more Claude call, which this approval does not cover.
- **Fixture.** The private fixture (`state`, `project`, `tmp`) stays in the session scratch directory with mode 0700. The repository rule against recursive deletion applies, so the owner decides how to dispose of it.

## Trial 2 approval · 2026-12-19

The owner approved a second trial in chat ("Duyệt chạy lần 2"). It uses the same scope, limits and stop conditions, with one change: Editor A (Claude) sends no model and uses its account default. It runs on fresh Core state, a fresh project and a new Discovery thread. A new 45-minute clock and a new Discovery cap of 8 apply.

## Trial 2 result · 2026-12-19

Trial 2 reproduced trial 1 exactly. [Redacted evidence](../../evidence/i5b/trial-2.json).
- **Discovery.** 2 of 8 Lead calls, no questions. Design `8bbf19b4…`, assembly `5d2fbcea…`, gate matched with budget 1/9/0. One approval.
- **Claude.** Sent no model and returned `provider_error` on its first W5 call after 4.2 s, with no output.
- **agy.** Completed `b.js` in 3 calls.
- **Run.** Stopped with `auto_retry_limit`: 5 of 10 calls, 7 model calls in all, about 2 minutes. The project was unchanged, cleanup was complete and the service log was empty.

**Finding.** The explicit model ID is ruled out as the cause. The failure is also not classified as a rejected sign-in, because I6 would report `auth_required`.

Claude Code 2.1.347 passed as a worker in the [P15C live run](../../P15C.md#live-cli-evidence) with the same long-standing CLI flags, launched from the desktop app's environment. Remaining candidates:
- the reduced launch environment this operator used: only `HOME`, `USER`, `LANG`, `PATH` and a private `TMPDIR`;
- a sign-in or account state that the CLI reports as a generic error;
- a W5-specific difference in the request.

No route is qualified. Further diagnosis needs new written approval.

## Claude diagnosis · 2026-12-19

Approved in chat ("Duyệt chẩn đoán"): at most two direct Claude calls outside Core. The second runs only if the first fails.
- **Call 1.** Exactly the [provider sandbox](../../src/provider.rs) and environment that Core uses for Claude: the same `sandbox-exec` profile, the cleared environment, the canonical `claude.exe` from the npm package and the same flags. It used a neutral one-line prompt and succeeded: exit 0, no stderr, `is_error` false, reply "OK".
- **Call 2.** Not run, because call 1 passed.

**Ruled out.** Sign-in, Keychain access, the sandbox profile, the CLI flags, Core's environment and the model ID.

**Code reading.** The W5 outcome `provider_error` comes only from `Provider exited with …` or `Claude failed the turn` (`is_error` true), per `routes::failure`. A malformed or wrong handshake reply would instead give `worker_tools_unavailable`. The remaining differences from call 1 are the W5 handshake prompt, the W5 call path and its timeout handling. [WORKER-PROVIDERS.md](../../WORKER-PROVIDERS.md) states that no signed-in CLI release has been qualified for W5, and the earlier P15C Claude pass predates W5 (`062bcef1`).

**Gap.** Core records no exit status or redacted stderr summary for a failed CLI call, so a live failure cannot be explained from its own evidence.
- **Call 3** (approved in chat, "Duyệt gọi thêm"). Same sandbox, environment and flags as call 1, with the exact W5 handshake prompt. It succeeded: exit 0, no stderr, a 1,968-byte envelope that passes strict JSON with unique keys, `is_error` false and a `result` of exactly `{"op":"list"}`. W5 uses `turn` mode (`--output-format json`, no preview), the same as these calls.

**Updated finding.** The same Claude binary, sandbox, environment, flags and handshake prompt succeed when launched directly. Inside Core the first W5 call fails with `provider_error` after about 4 s. The cause therefore lies in Core's own launch path, which still differs in four ways:
- the `__provider_owner` re-entry with its control pipe;
- `process_group(0)` with `supervise`, which sends SIGKILL to the group when the lease ends;
- `private_scratch` under the service `TMPDIR`;
- a concurrent agy launch.

A signal-terminated child is reported as exit code 1, and Core discards stderr except for known phrases. No further CLI call was made. The next step is a Core change that records a redacted exit status or signal and the classified stderr category for each failed call. After that, one approved reproduction.

## Trial 3 (reproduction) approval · 2026-12-19

The owner approved a reproduction in chat ("Duyệt tái hiện"). It uses the trial 2 scope on the package rebuilt from `c9968f21` (manifest `6ce93fef…`), which records redacted CLI exit evidence. It runs on fresh state, a fresh project and a new thread, with a new 45-minute clock and a new Discovery cap of 8.

## Trial 3 stopped before any model call · 2026-12-19

The manifest (`6ce93fef…`, 14 files) and the pinned preflight passed at 15:12:57. The single version probe then returned:
- `codex-cli 0.171.0`, unchanged;
- `1.6.1` for agy, unchanged;
- `2.1.353 (Claude Code)` for Claude, which changed from the approved pin `2.1.347 (Claude Code)`.

The executable path is unchanged, but the npm package's `claude.exe` was replaced at 14:27, after trial 2 ended at 14:24. Following the stop condition on a changed version, no service was started and no model call was made.

**Effect on the diagnosis.** The two direct Claude calls ran after 14:27, so they used 2.1.353, not the 2.1.347 that failed inside Core. The claim that the cause lies in Core's launch path is therefore not established. The CLI update may itself have changed the behavior.

## Trial 3 re-approval · 2026-12-19

The owner approved the reproduction with the new Claude pin `2.1.353 (Claude Code)` ("Duyệt tái hiện"). Everything else is unchanged.

## Trial 3 result · 2026-12-19 · passed

The trial reached `awaiting_human` and stopped there. No accept, export, integration or publication. [Redacted evidence](../../evidence/i5b/trial-3.json).

| Build and role | CLI version and model | Approved limit / observed use | Gate and execution evidence | Outcome |
| --- | --- | --- | --- | --- |
| Lead | `codex-cli 0.171.0`, account default | Discovery 2 of 8, run 1 | Design `990d5c33…`, assembly `89513754…`, gate matched, budget 1/9/0 | pass |
| Editor A | `2.1.353 (Claude Code)`, account default | 3 of 4 W5 calls | Isolated workspace, `a.js` only | pass |
| Editor B | `1.6.1`, account default | 3 of 4 W5 calls | Isolated workspace, `b.js` only | pass |
| Reviewer | `codex-cli 0.171.0`, account default | 1 | Merged 2 files, isolated tests passed, review approved with 0 findings | pass |

- **Run budget.** 8 of 10 calls with zero automatic retries and zero errors.
- **Totals.** 10 model calls of the approved 18, about 3 minutes of the 45.
- **Integrity.** One approval, two task starts, no replan, no duplicate dispatch.
- **Project and cleanup.** The original project digest is unchanged. The service exited cleanly, the socket was removed and no child remained.

**Qualified on this build** (Core `62985616…`, manifest `6ce93fef…`), accounts `codex-main`, `claude-main` and `agy-main`, models as account defaults on 2026-12-19:
- Codex 0.171.0 as Lead and as Reviewer;
- Claude Code 2.1.353 as editor;
- agy 1.6.1 as editor.

No named model (Sol 6.1, Gemini Hydrogen) is qualified, because the CLIs did not report one.

**Conclusion on trials 1–2.** The same scope failed twice with Claude Code 2.1.347 and passed with 2.1.353, so the failure is attributed to that CLI release. Core's launch path is not implicated. The new exit evidence stayed unused because no call failed. Keep it for future live failures.
