# I5 · Live CLI qualification plan

**I5A complete. I5B trial 3 passed on 2026-12-19** ([results](I5B-scope.md#trial-3-result--2026-12-19--passed)). The [I5B candidate](I5B-candidate.md), rebuilt from `c9968f21`, is now the selected offline baseline, because it carries the run budget. The [I4D pair](I4D-evidence.md) and its original receipt are retained unchanged. The [earlier live results](../../P15C.md#live-cli-evidence) belong to older binaries. Only a completed I5B trial can qualify a CLI version, account route, model and role on this build.

## I5A · Offline preparation

The [I5A receipt](../../evidence/i5a/preflight.json) records the original run against the I4D package. The preflight now pins the I5B package, and its [current receipt](../../evidence/i5b-candidate/preflight.json) also records the run budget check. From the repository root with the reviewed local package and Node available, repeat the [tests](../../../scripts/core-reliability/test_i5_preflight.py) and [preflight](../../../scripts/core-reliability/i5_preflight.py).

```sh
/usr/bin/python3 -I -B scripts/core-reliability/test_i5_preflight.py
/usr/bin/python3 -I -B scripts/core-reliability/i5_preflight.py
```

The preflight takes no launch arguments. A missing package, changed manifest, capability mismatch, incomplete inventory or failed cleanup requires investigation. Keep the supplied SHA-256 values fixed. Requalification of another build needs a new review.

| Check | Result on 2026-12-18 |
| --- | --- |
| Build | All 13 files matched the I4D manifest before and after. The desktop report and six I4B cases are recorded separately. |
| Host inventory | Codex and agy resolve first under the user's local bin directory. Claude resolves via PATH. Codex had two candidate paths. This follows [Core discovery order](../../src/provider.rs) using file metadata only. Repeat in the actual launch environment. |
| Private service | Staged the verified Core in a fresh private home. Checked the socket, service PID, executable identity, protocol 1, required methods, idle state and [worker capabilities](../../examples/coordinate/worker-capabilities.json). |
| Passive registry | A fresh Discovery thread and a CLI-only preset returned four matching profiles without launching a provider. The Lead and reviewer use Codex. Claude edits only `a.js`, agy only `b.js`. No fallbacks. |
| Plan rehearsal | A separate interactive coordinated job used only the reviewed doubles. Core retained the proposed policy and both fixture pins at the plan gate. Cancelled before approval. No editor ran. |
| Cleanup | The starting project hash matched after shutdown. The test socket, temporary state and fixture processes were removed. No live credentials, prompts or home paths are in the receipt. |

Use the three files in [audit.SOURCES](../../../scripts/core-reliability/audit.py) to recreate the synthetic project. The receipt hashes the compact sorted JSON map from filename to lowercase file SHA-256. Use only those files for the trial. Keep the two editor grants disjoint and the test immutable. The offline preset shipped with the package has a fallback and a ten-second timeout. Neither it nor its version pins are live inputs.

## I5B · Authorization required

No live version check, login, request, model selection, additional route or budget is approved by this document. Collect written scope before executing any signed-in CLI. Do not infer sign-in, provider capacity or available quota from local files.

| Decision | Proposed scope | Approval |
| --- | --- | --- |
| Operator and environment | One operator, identified Mac, separate disposable project and state, reviewed executable paths | Pending |
| Lead and reviewer | Codex CLI, separate roles, explicit model IDs and non-secret account aliases | Pending |
| Editors | Claude CLI for `a.js`, agy for `b.js`, explicit model IDs and non-secret account aliases | Pending |
| Version checks | One explicit probe of all three CLIs, plus automatic W5 checks before every editor call | Pending |
| Scope | One Discovery thread and coordinated run. No operator retries, fallback routes, quota waits, private artifacts, API routes, remote Git or delivery | Pending |
| Whole trial | Duration, quota or spend ceiling, monitoring method, internal retries and corrections, stop authority | Pending |

### Retry and budget decision

The original proposal requested zero retries. Empty fallback lists prevent delegation to another worker or CLI. They still allow the [same editor](../../src/graph/recovery.rs) to be selected again. [Discovery plan start](../../src/store/discovery.rs) sets `manual_recovery` to false. The [engine](../../src/engine.rs) can also schedule correction rounds after failed checks. The [W5](../../WORKER-PROVIDERS.md) four-call limit resets for each dispatch. It excludes Lead turns, review and local version probes. The per-call timeout cannot cap the entire trial.

Keep I5B blocked if the required internal retry limit is zero or the chosen whole-run ceiling cannot be enforced or monitored. Either verify an enforceable control on a newly reviewed build or obtain explicit approval for bounded internal recovery and correction with a suitable budget. No implicit retries or spending are authorized. Never expand scope after a failed call.

### Budget support after I5A

The [integration branch](../../HANDOFF.md#run-budget-and-i6-integration) combines the opt-in [run budget](../../LEAD-EXECUTION.md#run-budget) with the desktop client after the I4D build. The selected `c6c65dff` package and its I5A receipt do **not** include this control. Keep that evidence unchanged. A trial depending on this feature needs a newly reviewed binary, refreshed offline evidence, client support and explicit approval. The [I5B candidate](I5B-candidate.md) packages `7dcccc2d` with refreshed offline evidence for that review. It is not yet accepted.

For zero automatic retries require `max_auto_retries` equal to zero and an explicitly approved `max_calls`. Verify both in the assembly and plan. Two four-call editors, one planning call and one review can consume ten slots before any additional turn. This example grants no allowance. Discovery before launch, version probes, actual spend and duration still require separate monitoring. Do not start another run to reset a limit.

### After written approval only

- [ ] Reconfirm the manifest and safety findings. Stop for a stale approval, wrong-run action, missing policy field or unexpected write. Record the operator, limits and controls for the selected scope.
- [ ] Prepare the clean project and independent Core state. Verify the starting digest. Keep fixture homes, user journals, credentials and unrelated files out of the project. Review what will be shared.
- [ ] Verify the actual service PID, binary, socket, protocol and [capabilities](../../WORKER-IPC.md). Check the resolved executable paths against approval. Probe only the approved CLIs. Stop on any unexpected path, unavailable CLI, ineligible editor pin or changed version. Preserve the exact eligible version strings. Keep API use and quota waiting disabled.

### Proposed minimum trial

1. Start a fresh Lead thread. Ask for two independent JavaScript modules whose exported numbers sum to three. Resolve questions, review the design and record its digest. Grant one existing module per editor and a fixed local test. Keep templates, tests and other files outside worker write grants.
2. Inspect the team, model routes, scopes and assembly digest. Require empty fallback lists, isolated workspaces, task context, parallelism up to two, a 65,536-byte input limit and approved exact CLI pins. Propose four worker calls per dispatch and 60 seconds per call. Leave private artifact storage off for the first trial. No automatic expansion of a grant or limit.
3. Confirm the gate matches the review, then approve once. Record each executor, handshake outcome, call count, workspace proof, task preview and any compaction. Keep prompts, bodies and diffs private. Require successful local tests and independent review on the merged candidate. Stop at `awaiting_human`. Do not accept, export, integrate or publish.
4. Verify the original project hash, history, one approval and no duplicate dispatch. Record observed quota separately from estimated tokens. Stop the test-owned service, check that its socket and workers exited and dispose of the private fixture after recording redacted evidence.

### Optional expansion and stop conditions

A passing trial covers only the combinations observed. Test Codex as an editor, alternate model routes or [W7 private storage](../../WORKER-ARTIFACTS.md) only within separately approved scope. For W7, use synthetic inputs above the inline limit and compare receipt digests and sizes before and after a normal restart. Keep forced quota depletion, authentication failures, denial, crash injection and cancellation tests offline.

Stop on an unexpected provider, unapproved cost, unresolved receipt, pin drift, invalid tool frame, grant violation, sign-in request or project write. Do not retry automatically. Preserve completed work. Reconcile an uncertain response by reading the existing run and timeline before taking further action. Record the first failure and any explicitly approved repeat separately.

### Report and exit

| Build and role | CLI version and model | Approved limit / observed use | Gate and execution evidence | Outcome |
| --- | --- | --- | --- | --- |
| Lead | Pending | Pending | Thread, design and plan | Not run |
| Editor A | Pending | Pending | Handshake, scope, calls and proof | Not run |
| Editor B | Pending | Pending | Handshake, scope, calls and proof | Not run |
| Reviewer | Pending | Pending | Test result, verdict and human gate | Not run |

Attach the source commit, executable hashes, OS, test identifiers, cleanup outcome and redacted blockers. Use pass, fail, blocked or untested for each approved route. A failed or missing route remains unqualified. The [I6 branch](INTEGRATION-MERGE.md#resolution--2026-12-19) resolved the target conflicts at `7d4ded53`. Verify the final candidate and follow the [P16 release process](../P16-production-readiness.md) before distribution.
