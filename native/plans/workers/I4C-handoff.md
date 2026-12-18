# I4C · Integrated desktop handoff

> Historical walkthrough for `364700c6`. Use the [I4D evidence](I4D-evidence.md) for the current pair and desktop scope.

## Candidate identity

On 2026-12-18 branch `codex/worker-i4-integration` merged I4B `504ad113` and I4C `e0a69222` into `364700c6f165bb8d81526b1caea23e266560a7bb`. The tree `dd70f25052960130b6a1c26acc1816417296ff46` matches the rehearsal. The production Swift sources match I4C. The native build inputs match I4B. Both sets of tests in WorkerPolicyTests.swift survived the merge.

| Item | SHA-256 |
| --- | --- |
| Release omni-core | `49ad7e02c34913491a79c72d76a6c07dee0c3b6239638b2fe6ee8f613db2d7ae` |
| Release OmniNative executable | `e921347e5be1714f91165a93ae5402a608cea20740d5ce3c3546622209561763` |
| Offline CLI double compiled with `-DP15` | `42362165074237573838290980edaf8f0a2c259af0f3281920f16391aa6a9a25` |
| [OmniKit fingerprint](INTEGRATION-READINESS.md#draft-check-separate-from-acceptance) | `43efc64bfac193cd0b8570ae2db0532a4b4343e2dfd153767a9253c2f8feca64` |
| Local SHA256SUMS | `898ebbe59000205c8f518a8c647590302b7988fd02388c4b55a906ed694c58a4` |

The host was macOS 26.6.2 (25G83) arm64 with Xcode 27.2, Swift 6.4.2, Rust 1.100.1 and Node 24.16.0. Xcode Release used `CODE_SIGNING_ALLOWED=NO`. Xcode skipped App Intents metadata extraction. The offline app copy has a separate bundle identifier, `dev.omni.native.i4c364700c6`. Its executable matches the Release output byte for byte. The [first screen report](../../../apps/macos/HANDOFF.md) used a different Core image. The temporary pre-merge app executable also had a different hash. Only the pair above is selected for the next walkthrough.

## CLI verification

Repeat the [contract commands](I4-integration.md#i4b--desktop-client-through-human-review) and [offline readiness runbook](INTEGRATION-READINESS.md) against this source. Keep results separate from the [prior I4A run](I4-integration.md). The machine reports retain the readiness runner's conservative release blockers. A CLI pass cannot attest to VoiceOver, appearance or signed-in behavior.

| Check | Observation |
| --- | --- |
| Build | Rust formatting and release Clippy passed. Swift built with warnings as errors. The Release app built without signing. The 12 frozen P5B checksums matched. |
| Rust | The full release suite with `--test-threads=1` passed 340 tests including 124 E2E cases. Eight tests were ignored. Two preceding two-thread runs each failed one restart test. |
| Contract | The standard `--require-i4b` runner passed 89 tests including ten P15B scenarios, nine Lead suites, eight I3 responses and six I4B scenarios. The unfiltered repeat kept quota separate and passed 334 distinct tests, including both I4C regressions and the dictionary key check. |
| Support | 28 Python tests passed. Both normal and loaded Node suites passed 3,425 tests with 12 skipped and zero failures in each run. |
| [Stress](../../evidence/i4c/stress.json) | The repeat passed all 21 checks across three rounds. See the initial failures below. |
| [Storage](../../evidence/i4c/storage.json) | Eight bodies totaling 1,761,360 bytes survived restore across two runs, including pending and rejected work. Replay launched no workers. |
| [Profiles](../../evidence/i4c/profiles.json) | Unicode search hit p95 measured 15.511 ms at 5,000 steps and 57.471 ms at 20,000, with seven samples per size. |
| [Soak](../../evidence/i4c/soak.json) | One daemon ran for 600.04 seconds, reaching human review 10 times and cancelling 200 runs. The journal held 1,380 events. Health p95 was 4.195 ms. No timeouts or findings. |
| [Candidate](../../evidence/i4c/candidate.json) | All 12 P15 checks passed with zero timeouts, orphaned children or remaining sockets. The historical P16 release hash differs. |

### Restart findings

Two Rust runs with two test threads each passed 143 unit tests and 123 E2E cases, with one E2E failure and four ignored E2E cases each. After interrupting the daemon, the next launch reported `Another Core owns this data directory` in [worker_merge_crashes_on_both_sides_of_publication_never_inherit_decisions](../../tests/e2e/worker_merge.rs#L183) on the first run and [discovery_interruption_and_untrusted_output](../../tests/e2e/discovery.rs#L214) on the second. The first stress invocation reported the worker merge test and `worker_large_quota_restart`. The stress runner reported names only, so a shared root cause is unconfirmed.

Each of the three affected tests passed three individual runs with unchanged code and timeouts. The cause remains open. Investigate before distribution. On recurrence, capture timing and ownership of the [private fixture's lock](../../src/service.rs#L872) between process exit and launch. Check for a surviving child or a concurrent owner before changing restart logic. Never remove a lock to make a test pass.

### Frozen package smoke check

The separate Core-only Lead journey reached `awaiting_human`. The local package check also passed twice at the chosen settings. Three runs reached human review and one returned the expected `worker_tool_denied`. Both tasks reported compaction in W6. W7 produced four receipts above 200,000 bytes. Each project matched its starting contents and the test service stopped. The W6 snippet below was also run separately. The plan retained 9,622 bytes, six calls and three pins. Both workers started only after approval and reported compaction. These checks do not launch the app.

### Target rehearsal

`git merge-tree --write-tree --name-only 364700c6 7d4ded53` reported the [same five conflicting files](INTEGRATION-MERGE.md). All six sign-in regressions listed there passed in both parallel suites. The target ref and P16 pins are unchanged. A resolved target still needs its own checks.

## Prompt for the desktop owner · Offline only

Use `/Users/ben/.codex/worktrees/worker-i4-integration/omni-coder-kit` on `codex/worker-i4-integration`. Read this file and the [desktop handoff](../../../apps/macos/HANDOFF.md). Use the exact pair below. Do not build over it, edit code, use an installed service, contact a live provider, sign, commit or publish. Keep the previous P5B pair untouched.

```sh
cd native/target/i4c-364700c6
shasum -a 256 SHA256SUMS
shasum -a 256 -c SHA256SUMS
/usr/bin/python3 -I -B check.py
/usr/bin/python3 -I -B prepare.py small
```

Compare the manifest digest with the table before running the Python commands. Stop on any mismatch. The ignored handoff is local to this machine and can disappear during target cleanup. The check runs four CLI-only scenarios with disposable state. Replace `small` with `pages` or `large` for the other fixtures. The last command creates a fresh private directory under `/private/tmp` and prints its path. Its `env.json` contains the entire environment for the test processes. The prepared home has no running daemon. Use a new directory for each independent case.

1. Use absolute paths. Start the frozen `omni-core serve` in that directory with the exact environment from `env.json` and no inherited credentials. Keep its process handle. Verify protocol 1 and that `omni-core health` returns the PID you started. Save the frozen `team.json` via `omni-core save Offline /absolute/path/to/team.json` in that environment. Confirm preset Offline, private state and the synthetic project.
2. Verify the three regular executables in the prepared home's `.local/bin` match the double hash. Core looks there first and can search system locations if any is missing. An offline version string alone is insufficient. Stop if any double is missing, changed or a symlink. Only Node is a symlink. Run the frozen `OmniNative-I4C.app/Contents/MacOS/OmniNative` with that same environment. Never use the default launcher or mock preview. Confirm the intended project and service before dispatch.
3. Check New Run with the coordinated team and `test.js`. Verify separate limit and version rows. No provider should launch before the explicit version check. With worker tools on, verify that both editor pins are required. Select all three fixture pins for the JSON cases. Use the reviewed policies below. Approve only matching plans in these disposable cases. Stop at human review or the expected refusal. Never accept a candidate, export a patch, apply changes or use remote Git.
4. Recheck two windows, an open cancellation dialog after the other window cancels, reconnect, interrupted-run wording, explicit retry into one child, switching to `project2` and back, and the empty-selection message. Verify no stale action reaches a different run. Exercise keyboard focus, Tab and Shift-Tab with keyboard navigation enabled, Escape, shortcuts, resizing and VoiceOver on the actual switches, CLI rows, team menu and errors. Preserve user settings. Report unavailable permissions or tools as blocked.
5. Quit only the test app. Stop only the identified idle service in its private environment. Verify the socket is gone, recorded provider children exited and project files are unchanged. Remove only the temporary homes you created. Return one row per case with hashes, actions, expected and observed results, pass/fail/blocked/untested status and cleanup. Omit raw prompts, source, private bodies, tokens and home paths.

| Home size | Goal | Approved settings and checks |
| --- | --- | --- |
| small | `w5-claude` | Use worker-tools.json. Verify both tasks, isolation proofs, diffs on demand, tests, reviewer and human gate. |
| small | `w5-read-denied` | Same settings. Expect worker_tool_denied, Vietnamese refusal, no retry or project write. |
| pages | `w5-w6` | Seed the plan through CLI as described below. Review the six-call limit and 9,622 bytes in the app. Verify both tasks report compaction without double-counting omitted bytes. |
| large | `w5-w7-large` | Use worker-artifacts.json. Verify receipts on task and merged proposals, sizes above 200,000 bytes and stable receipt hashes on reopen. Keep private bodies out of logs. |

For `pages`, create the run through CLI because the [New Run picker](../../../apps/macos/OmniKit/Sources/OmniUI/Welcome/ExecutionPolicySection.swift) starts at 16,384 bytes. After preparing that home, starting its service, saving Offline and checking the doubles, run this from the frozen directory. Replace the path argument with the new home. The command submits the request without approving it. Wait for the plan gate. Select the reported run in the app. Confirm both worker pins, the extra Codex pin, the exact input limit and the call count before approving in the app.

```sh
/usr/bin/python3 -I -B - /private/tmp/REPLACE_WITH_PAGES_HOME <<'PY'
import json, pathlib, subprocess, sys
home = pathlib.Path(sys.argv[1]).resolve(strict=True)
bundle = pathlib.Path.cwd()
env = json.loads((home / "env.json").read_text())
assert env["HOME"] == str(home) and env["OMNI_NATIVE_HOME"] == str(home / "state")
policy = json.loads((bundle / "worker-tools.json").read_text())
policy["max_worker_bytes"] = 9622
policy["worker_tools"]["max_calls"] = 6
path = home / "bounded.json"
with path.open("x") as output:
    json.dump(policy, output)
reply = subprocess.check_output(
    [bundle / "omni-core", "interactive", "--execution-policy", path, "coordinate",
     home / "project", "verify", "w5-w6", "Offline", "test.js"],
    cwd=home, env=env, timeout=12)
print(json.loads(reply)["id"])
PY
```

The pages rehearsal initially used 7,500 bytes. AGY needed 8,322 bytes for its first full page and Core correctly blocked that call. A new disposable job used the Rust budget test's measured size plus 1,300 bytes. No stored policy, Core limit or user setting was changed.

Return the visible report before [I5](I5-live.md). The separate [five-file target review](INTEGRATION-MERGE.md) still applies to `3.2.0` at `7d4ded53`. Keep P16 pins unchanged until the resolved candidate is reviewed.
