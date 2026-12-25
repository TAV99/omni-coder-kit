# SEC2 · Hide the block, not the line

- **Status:** approved by the owner and built on 2026-12-25. It replaces the K3b decision to hide single `password=…` lines.
- **Fixes:** findings 1 to 3 of the [review of 2026-12-25](../../SECURITY-REVIEW-2026-12-25.md).
- **Owner of the code:** Codex. Claude reviews, updates the app text and runs the suites.

## Rule

1. Split the reply into blocks. A block is a whole code fence, to the end of the reply if it never closes, or a run of lines up to a blank line. Outside a fence, a block does not end while a bracket is open; a closing bracket without an open one counts as nothing. A line of backticks with more backticks after them on the same line is not a fence.
2. If a line needs hiding under today's narrow test (`mask_line` with `complete` false), hide its whole block. Anything else that `check_text` refuses still refuses the reply.
3. Collect the values on the lines that caused the hiding: everything after the key's `=` or `:`, as a whole without a trailing `;` or `,`, as the inside of the quoted text it starts with, and split at spaces, quotes and `, ; ( ) [ ] { } < > = :`. Keep those of at least 6 characters. Hide every other block that contains one of them, compared exactly. Outside a fence, also hide a block that follows a hidden one after blank lines and starts with an indented line. More than 64 different values refuse the reply, which keeps the search linear.
4. Each hidden block becomes one line: `[Omni: block hidden, possible credential]`. `masked` counts blocks.
5. The result must pass `check_text` as a whole.

Remove `stands_alone`, `complete_literal` and the checks only they need. Work must grow linearly with the reply. `check_text` does not change. Live text keeps using the same function and still stops at the first refused line.

**Cost for the person:** a settings block with a password disappears as a whole. Before K3b the whole reply was lost.

**Tried in a scratch copy:** a prototype hid all 28 replies of the review, both plain and inside a fence. It took 85 ms for the 375 KiB reply that takes 8.7 s now.

## Known limits, to be written into SECURITY-PRIVACY

- A hidden value shorter than 6 characters is not looked for elsewhere.
- Another secret in a different block stays visible when `check_text` does not know its name.
- Outside a fence, a value that goes on after a blank line stays visible when no bracket is open and the next line is not indented.
- Lines before the credential can be on screen while the reply is live. They are removed at the end and never saved.

## Tests

- [x] The 28 replies of the review, plain and fenced: the secret is absent live at every byte cut, in the result, in the database and in the WAL.
- [x] The value repeated before, after, in prose, in a command and inside another fence.
- [x] Tokens, bearer headers, private keys, AWS keys and URL passwords still refuse, inside and outside a hidden block.
- [x] An unclosed fence, `~~~`, nested fence lengths, CRLF, an open bracket that never closes, a partial reply.
- [x] Ordinary prose around a hidden block stays, and `masked` is right.
- [x] A 2 MiB reply of `#password=x` lines finishes in under one second in a release build.
- [x] Replace the cases of `masking_review_tests.rs` that expect a single hidden line. List each changed expectation in the handoff.

## Done when

The Rust suites, the Swift contract and `npm test` pass, the app says "đoạn" instead of "dòng", SECURITY-PRIVACY and IPC describe the block rule, and the 28 replies are run again by the reviewer.
