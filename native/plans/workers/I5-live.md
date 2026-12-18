# I5 · Live CLI qualification plan

**Prepared, no live execution.** Start from the [integrated I4C build](I4C-handoff.md) after the desktop owner records the visible retest. The [earlier live results](../../P15C.md#live-cli-evidence) belong to older binaries. This phase qualifies a specific CLI version, account route, model and role on the chosen application build.

## I5.0 · Written scope and offline entrance

- [ ] Confirm the frozen hashes, the I4B results, the desktop report and any remaining accessibility defects. Close safety blockers such as a wrong-run action, stale approval, unexpected writes or a missing policy field before starting.
- [ ] Record explicit authorization for the CLI names, roles, model IDs, accounts by non-secret alias, maximum runs, retries, duration, quota or spend ceiling, and operator. Include every CLI reached by the version probe. Obtain a separate decision for any extra run, route, fallback or increased budget. If a requested limit cannot be enforced or monitored, do not start.
- [ ] Choose a clean disposable project and a separate Core state directory. Use only synthetic inputs reviewed for sharing. Record a hash of the starting tree. Keep the offline fixture home, default project, previous journals and credential files out of the project. No paid API routes, remote adapters, Git remotes or delivery actions.
- [ ] Verify the actual daemon PID, binary identity, protocol and [worker capabilities](../../WORKER-IPC.md). Review the available signed-in CLI paths before a single explicit probe. Stop for an unexpected executable, a changed version or a missing eligible pin. Pin each editor and any approved replacement byte-for-byte. A version check says nothing about sign-in or available quota.

## I5.1 · Proposed minimum trial

The first proposed scope is one interactive coordinated run, no retries or fallback, with Codex as Lead and reviewer, Claude and agy as the two editors. All four role and model choices still need approval. The fixture CLI versions are invalid for live use. Set a whole-run budget separately from the per-dispatch tool-call limit.

1. Start a fresh Lead thread. Ask for two independent JavaScript modules whose exported numbers sum to three. Resolve questions, review the design and record its digest. Grant one existing module per editor and a fixed local test. Keep templates, tests and other files outside worker write grants.
2. Inspect the team, model routes, scopes and assembly digest. Require isolated workspaces, task context, parallelism up to two, a 65,536-byte input limit and approved exact CLI pins. Propose four worker calls per dispatch and 60 seconds per call. Leave private artifact storage off for the first trial. No automatic expansion of a grant or limit.
3. Confirm the gate matches the review, then approve once. Record each executor, handshake outcome, call count, workspace proof, task preview and any compaction. Keep prompts, bodies and diffs private. Require successful local tests and independent review on the merged candidate. Stop at `awaiting_human`. Do not accept, export, integrate or publish.
4. Verify the original project hash, history, one approval and no duplicate dispatch. Record observed quota separately from estimated tokens. Stop the test-owned service, check that its socket and workers exited and dispose of the private fixture after recording redacted evidence.

## I5.2 · Optional expansion and stop conditions

A passing trial covers only the combinations observed. Test Codex as an editor, alternate model routes or [W7 private storage](../../WORKER-ARTIFACTS.md) only within separately approved scope. For W7, use synthetic inputs above the inline limit and compare receipt digests and sizes before and after a normal restart. Keep forced quota depletion, authentication failures, denial, crash injection and cancellation tests offline.

Stop on an unexpected provider, unapproved cost, unresolved receipt, pin drift, invalid tool frame, grant violation, sign-in request or project write. Do not retry automatically. Preserve completed work. Reconcile an uncertain response by reading the existing run and timeline before taking further action. Record the first failure and any explicitly approved repeat separately.

## I5.3 · Report and exit

| Build and role | CLI version and model | Approved limit / observed use | Gate and execution evidence | Outcome |
| --- | --- | --- | --- | --- |
| Lead | Pending | Pending | Thread, design and plan | Not run |
| Editor A | Pending | Pending | Handshake, scope, calls and proof | Not run |
| Editor B | Pending | Pending | Handshake, scope, calls and proof | Not run |
| Reviewer | Pending | Pending | Test result, verdict and human gate | Not run |

Attach the source commit, executable hashes, OS, test identifiers, cleanup outcome and redacted blockers. Use pass, fail, blocked or untested for each approved route. A failed or missing route remains unqualified. I6 still requires [target reconciliation](INTEGRATION-MERGE.md), fresh verification on the resulting tree and the [P16 release process](../P16-production-readiness.md).
