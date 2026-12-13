# Live CLI workflow · macOS · 2026-12-13

This exercise sends a deliberately faulty [Python function](price.py) and a [review goal](goal.txt) to three signed-in CLI clients. The [team preset](team.json) uses CLI connections throughout. The [activity trace](activity.json) contains the 15 events from the successful attempt, with elapsed seconds in place of timestamps and local sequence IDs omitted. It contains generated proposals. Do not execute agent output.

| Seconds | Phase | Evidence |
| --- | --- | --- |
| 0–13 | Think, skill, plan | Codex CLI 0.171.0 prepared two distinct assignments using the ChatGPT session and its default model |
| 13–18 | Cook | Claude Code 2.1.322 with the sonnet alias identified addition instead of multiplication and missing checks for negative values |
| 13–20 | Cook | AGY 1.5.30 with gemini-4-hydrogen-low proposed five concrete test cases |
| 20–30 | Check | A separate Codex turn reviewed both proposals and returned APPROVE |
| 30 | Accept | The service verified the stored evidence and exposed the proposal as awaiting_human |

The two worker subprocesses ran concurrently. The first attempt failed during cook. Claude could not use the shared temporary directory. AGY could not reach its existing sign-in through the macOS sandbox. The engine originally surfaced only the first failure. After fixing the sandbox and failure reporting, a fresh retry completed without sharing the failed run's handoff. Claude sign-in was verified before retrying. Core made no direct API calls and had no paid fallback enabled.

After a service restart the same retry key returned the same run ID, the full snapshot was unchanged, and SQLite integrity_check returned ok. All 33 Rust tests passed, including the installed version probe. The negative paths for review, correction and cancellation are covered by automated tests. The live reviewer approved on the first pass.

Independent local verification used the five examples from Gemini. The original sample passed 0/5 and an in-memory implementation of Claude's correction passed 5/5. The service did not apply code, execute tests, approve a human gate or ship. The source remains deliberately broken for repeatable evaluation.

## Reproduce with signed-in CLI accounts

Check your account and quota first. These commands use real model turns. From the native directory, use a fresh data directory to isolate the run. Scope is limited to price.py. No API keys are needed.

```sh
cargo build --locked --release
core=./target/release/omni-core
export OMNI_NATIVE_HOME="$(mktemp -d /private/tmp/omni-cli.XXXXXX)/state"
sample="$PWD/examples/cli-sdlc"
"$core" up
"$core" save Trio "$sample/team.json"
"$core" live "$sample" review-1 "$(cat "$sample/goal.txt")" Trio
"$core" watch 1
"$core" run 1
"$core" stop
```

Use a new key for an intentional new submission. If a run failed, resolve the reported issue before explicitly retrying it. Outputs, latency and reviewer verdicts will vary.
