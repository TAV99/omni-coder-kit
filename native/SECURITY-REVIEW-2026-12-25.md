# Security review of hidden lines · 2026-12-25

**Verdict on `df941aaf`: do not ship the hidden-line rule of K3b.** It can show part of a credential that Core refused before.

**Status, later on 2026-12-25:** the three findings are fixed by [SEC2](plans/core/SEC2-hidden-blocks.md), which hides whole blocks. Codex wrote it and Claude checked it. The text below describes the rule before the fix, and "After the fix" at the end gives the new results.

> The repository is public. Keep this file and SEC2 off GitHub until the fix lands.

## Scope

The masking rule in `df941aaf`: `screen_reply`, `mask_line` and `stands_alone` in `src/stream/discovery.rs`, the live preview that uses them, and `Turn::parse` in `src/store/discovery.rs`. The rule was written by Codex and reviewed by Claude. `context::check_text` itself was not changed and was not reviewed again.

**Method:** reading the code, then 28 replies with made-up secrets run through `screen_reply` in a scratch copy. No real CLI, account or credential was used.

**What is at stake:** a reply that passes is shown, saved in the private database and sent back to the conversation's CLI, which can now be another provider's. Core already screens the person's messages and project reads, so a secret has to get past those screens, or come from the model, to reach a reply.

## Findings

### 1. Medium · Part of a credential stays visible

Before K3b, Core refused all 28 replies whole. Now 27 show the secret.

| Group | Shown | Example of what stays visible |
| --- | --- | --- |
| The same value again | 4 of 4 | `DB_PASSWORD=X`, then `Run mysql -u root -pX now` |
| The value continues | 13 of 14 | `password += "X"`, `password.push_str("X")`, `return "X"` inside `password = function () {` |
| Another secret beside it | 10 of 10 | `JWT_SECRET=X`, `SMTP_PASS=X` or `ENCRYPTION_KEY=X` under `DB_PASSWORD=…` |

- **Cause of the first group:** only the line is hidden. The hidden value is not looked for elsewhere.
- **Cause of the second:** `stands_alone` guesses from the next line whether the value has ended. It lists joining words such as `concat` and `append`, so any other form passes. A line ending in `) {` counts as a condition even when it is an assignment. Open brackets are not counted.
- **Cause of the third:** `check_text` does not know those names. Refusing the whole reply used to cover them. One test, `k3b_standalone_keeps_the_existing_credential_threshold`, records this on purpose.

The list has already grown after earlier reviews. More entries will not close it.

### 2. Medium · A long reply can freeze Core

`stands_alone` skips comment lines, so many hidden comment lines are scanned again and again. Time grows with the square of the length.

| Reply of `#password=x` lines | Time, release build |
| --- | --- |
| 93 KiB | 0.59 s |
| 187 KiB | 2.2 s |
| 375 KiB | 8.7 s |
| 2 MiB, the accepted limit | about 4 minutes, calculated from the rows above |

It runs once under the preview lock and again while Core holds its main lock, so every other request waits. An ordinary reply will not do this, but a misled model can.

### 3. Low · The policy text promises too much

[SECURITY-PRIVACY.md](SECURITY-PRIVACY.md#k3b-replies-notes-and-reading-consent) says a refused reply is never shown. Text before the credential can already be on screen while the reply is live. It is then removed, and it is never saved.

## Checked, no problem found

- Tokens, bearer headers, private keys, AWS keys and URL passwords on a hidden line still refuse the reply.
- Live and saved replies use the same `screen_reply`. Live text stops at the first refused line until the final frame.
- Questions, designs, team choices and notes keep the full screen. A cut JSON reply is screened on its other fields too.
- Failure reasons are fixed words. No refused text reaches a log or an error.

## Not covered

- Secrets that `check_text` misses when nothing else in the reply is refused. That is finding 4 of the [earlier review](SECURITY-REVIEW-2026-12-23.md), as it was before K3b.
- Real CLI replies, and how often correct code is hidden or refused.

## After the fix

- All 28 replies hide the secret, plain, inside a fence and with CRLF. The live text and the database were checked too.
- The first version of SEC2 left two gaps, found in review and now closed: a quoted value followed by `;` or `,` was not found again elsewhere, and an indented line after a blank line stayed visible.
- 235,704 random replies that `check_text` refuses were run through the old and the new rule. The new one hides or refuses 95,213 that the old one showed. In 6,140 the old rule refused the reply and the new one shows the made-up secret, because it stands in a different block. That is the accepted second limit.
- The slowest of nine 2 MiB replies took 0.48 s in a release build. Earlier, 375 KiB took 8.7 s.

The four known limits are in [SECURITY-PRIVACY.md](SECURITY-PRIVACY.md#k3b-replies-notes-and-reading-consent). In a trial with real CLIs, two replies with a made-up password were hidden as intended, and two with ordinary login code were left alone.
