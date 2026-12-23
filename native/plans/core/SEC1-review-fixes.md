# SEC1 · Fixes from the 2026-12-23 security review

**Goal:** close findings 1 to 7 and 14 of the [review](../../SECURITY-REVIEW-2026-12-23.md) before the next beta.

**Scope:** `native/src`, its tests and docs. No Swift. No new dependency. The wire format stays the same.

**Files:** `integration/shipping.rs`, `integration/git_tests.rs`, `gateway.rs`, `gateway/session.rs`, `gateway/transport.rs`, `gateway/transport/{local,login}.rs`, `gateway/registry.rs` and its tests, `context.rs`, `engine.rs`.

## Steps

Write each test first and confirm that it fails for the stated reason.

- [x] **1. Configured Git hooks.**
  - Before every project Git command (including shipping, worktree and K1 readers), use one helper to list hook names with `git config --null --name-only --get-regexp '^hook\.'`. Exit code 1 means none.
  - Turn each name off with `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n=hook.<name>.enabled` and `GIT_CONFIG_VALUE_n=false`. Do not use `-c`, because a name may contain `=`.
  - If the list cannot be read, fail. Do not continue without it.
  - Test: extend `git_tests.rs` with hooks for `reference-transaction` and `post-index-change`, in project and in global configuration, one with a name containing `=` and a space. Creating the branch succeeds and no hook runs.
  - Test: set the program-starting keys (`core.fsmonitor`, `core.pager`, `diff.external`, `diff.x.textconv`, `filter.x.clean`, `filter.x.process`, `gpg.program`, `credential.helper`, `alias.ls-files`) to a marker program. Neither delivery nor a K1 read runs it.
  - Add `GIT_NO_LAZY_FETCH=1` to `graph/worktree.rs`.
- [x] **2. Dialog text always fits.**
  - Refuse text that needs more than 24 display lines, counting a wrapped line for every 40 characters. A refused call returns the existing `declined` state and spends its slot.
  - Apply the limit in `confirm`, so that settings dialogs follow it too. Arguments over 500 characters are declined with a spent slot; tell the model to keep arguments short.
  - Test the boundary, one long line, many short lines and wide characters. Do not shorten the text and ask anyway.
- [x] **3. Revocation before the call.**
  - Check permissions, the limit and that the run is still running immediately before `tools/call`, after `tools/list`. Pass the check into `transport::call`. Do not hold the settings lock during network or process I/O.
  - Test with a compiled C server that waits before it answers `tools/list`. Remove the role, the grant, the server, or cancel the run during the wait. The server never receives `tools/call`, and the row ends as `failed`.
- [x] **4. Credential formats.**
  - Add rules for the 11 formats in the review: `SECRET_KEY = '…'`, `sk_live_` and `rk_live_`, `scheme://user:password@host`, `client_secret`, `xoxp-`, `glpat-`, `gho_`, `ghu_`, `ghs_` and `ghr_`, `npm_`, a three-part JWT, `apiKey: '…'` and `Bearer <value>`.
  - Require a value of realistic length. These must still pass: type annotations, `${VAR}`, empty strings, `process.env.X`, `postgres://localhost/db`, `user:password@host` in prose, and the word `client_secret` alone.
  - Test by building each sample from parts, so that no secret-like text is committed.
- [x] **5. `npx` servers end with their call.**
  - No descendant may survive success, failure, cancellation or timeout, even after `setsid`. Keep the group kill first, then identify inherited sandbox markers on every local server. Require two consecutive empty scans within two seconds, check identity before signalling, and report incomplete explicit close as failure. Core death cannot run this cleanup. Never signal by name.
  - If this cannot be made reliable, refuse `npx` servers with a clear message and say so in the report.
  - Test with a detached child under the real profile.
- [x] **6. Say who claims "read-only".**
  - The grant dialog says, in Vietnamese, that the server reports the tool as read-only and that Omni cannot verify it. Correct the same claim, and the "whole runtime is hashed" claim, in `PHASE-C.md`.
- [x] **7. OAuth sign-in.**
  - Set the accepted socket to blocking with one two-second total connection deadline. Validate state before treating error= as denial, in either parameter order. Close a connection that is empty, late or wrong, and keep waiting until the one 90-second deadline. A correct callback that arrives later still works. `error=` with the right state still ends the sign-in.
- [x] **8. Reviewer paths.** Screen a finding's `path` with `check_text`, limit it to 512 bytes and refuse control characters.

## Must not change

- Consent stays in Core-owned dialogs. Add no environment variable, request field or test switch that answers one.
- The three-call limit, the audit rows, K1 consent, and the rule that a result needs the person's approval.
- The existing meaning of `git_status` states and error texts.

## Checks

```sh
(cd native && cargo fmt --check && cargo clippy --locked --offline --all-targets -- -D warnings)
(cd native && cargo test --locked --offline --no-fail-fast -- --test-threads=4)
bash native/test-swift-contract.sh --require-i4b "$PWD/apps/macos/OmniKit"
```

Report the failing output of each new test before its fix, the final counts, and anything left undone. Do not commit or push.

## Later

Findings 8 to 13 go into a second order. None of them blocks a beta.

Implementation note: all steps are implemented. The full Core suite, the Swift contract and `npm test` passed outside the agent sandbox on 2026-12-23. The wire format and consent paths are unchanged.
