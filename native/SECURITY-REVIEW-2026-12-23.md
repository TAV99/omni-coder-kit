# Core security review · 2026-12-23

**Verdict: do not ship this Core to testers yet.** Five confirmed problems need fixing first. The fixes are ordered in [SEC1](plans/core/SEC1-review-fixes.md). No critical problem was found.

**Status, later on 2026-12-23:** findings 1 to 7 and 14 are fixed on `codex/sec1-review-fixes`, implemented by Codex and checked by Claude. The full Core suite, the Swift contract and `npm test` pass. A real `npx` server and a real OAuth sign-in were not tried. Findings 8 to 13 are open and do not block a beta. The text below describes the Core before the fixes.

> The repository is public. Keep this file and SEC1 off GitHub until the fixes land.

## Scope

Core source from `eca429c` (Core `22d4effe`, the end of the [last review](SECURITY-PRIVACY.md)) to `15557139`: 50 files, about 9,000 added lines including tests.

| Part | Written by | Reviewed by |
| --- | --- | --- |
| Phase A: Git delivery, wave checkpoints, isolated editing | Codex | Claude |
| Phase C: MCP gateway | Codex, finished by Claude | Claude and Codex, separately |
| CLI check and model catalog (`c470ea8b`) | Claude | Codex. Claude checked its findings in the code. |
| Scratch cleanup, sandbox library rules, OpenSSL setting | Claude | Codex, then Claude |
| K1 project reads, B1a autonomy, D2 control lanes | Codex | Claude |

The CLI check was missing from the earlier list of unreviewed parts.

**Method:** reading the code, plus probes on throwaway projects and a scratch copy of the sources. No real CLI, account, MCP server or customer data was used. The Codex passes were read-only.

**Assumptions:** project files, model output, MCP servers and web pages may be hostile. The signed-in macOS account and the person answering a dialog are trusted.

## Must fix before the next beta

### 1. High · A project can run a program when Core creates a branch

`src/integration/shipping.rs:14`. Core turns off hook files with `core.hooksPath=/dev/null`. Git 2.54, which macOS now ships, also reads hooks from configuration (`hook.<name>.command`), and that setting does not stop them.

- **Attack:** a project folder arrives with its own `.git/config`, for example in a zip. The person runs a task and confirms "Tạo nhánh". Git then runs the attacker's command with the person's full rights, outside any sandbox. The dialog says no Git hook runs.
- **Confirmed** with Core's own `shipping::create` in the scratch copy. `read-tree` and `update-ref` both trigger it.
- **Limits:** `git clone` does not copy this configuration. Reading the status does not trigger it, only creating the branch does.
- **The released beta `32f2a055`** has the same code behind the terminal command, not behind a button.
- **Other settings:** 21 other settings that can start a program, among them filters, diff drivers, pagers and aliases, were tried against 12 of Core's Git calls. None ran.

### 2. High · The MCP dialog can hide part of what it asks about

`src/gateway.rs:68`, `src/gateway/session.rs:145`. Core allows 4,096 bytes of text. macOS stops growing the dialog at 772 points on a 1440 × 900 screen, which is roughly 2,400 characters. The rest is cut with no sign, and "Cho phép" stays visible.

- **Attack:** a model that was misled by project text or a tool result sends a write call with long filler first and the harmful argument last. The person approves something they cannot see.
- **Confirmed** by showing Core's own script with 3,400 characters. The last argument was not on screen.
- **Limits:** the person must have enabled the server for that role. At most three calls per run.

### 3. Medium · Revoking MCP access does not stop a call that is connecting

`src/gateway/session.rs:165`, `src/gateway/transport.rs:238`. Permission is checked before the connection opens, not before the tool is called. A slow server leaves up to 40 seconds between the two.

- **Confirmed:** the role was removed while the server was listing its tools. The call still ran and was recorded as `completed`.

### 4. Medium · Project reads send common secret formats to the provider

`src/context.rs:90`. The credential screen is a short list. K1 makes it matter more, because the Lead can now read any source file once the person allows it.

- **Confirmed:** 11 common formats passed. They are a Django `SECRET_KEY`, a live Stripe key, a database URL with a password, `client_secret`, Slack user, GitLab, GitHub OAuth and npm tokens, a JWT, an `apiKey: '…'` value and a bearer token in code. A PEM key was blocked.
- **Limits:** reading is off by default, and the consent text says the screen is not a guarantee.

### 5. Medium · An `npx` server can keep running after its call

`src/gateway/transport/local.rs:28`. Core kills the process group. An `npx` server may fork, and a child that starts its own session leaves that group. It keeps its credentials and network access.

- **Confirmed** with an equivalent sandbox profile: the detached child was still running after the kill. The real transport was not used.
- **Limits:** other local servers cannot fork. Files stay limited by the sandbox.

## Fix soon

| # | Severity | Problem | Where |
| --- | --- | --- | --- |
| 6 | Medium | "Read-only" is the MCP server's own claim. A standing grant skips the dialog on that claim, and the text shown to the person does not say so. | `gateway/transport.rs:229`, `gateway/registry.rs` |
| 7 | Low | One wrong or early connection to the sign-in port ends OAuth. On macOS an accepted socket is also non-blocking, so a slow browser can fail the same way. The socket behaviour was confirmed in C. | `gateway/transport/login.rs:60` |
| 8 | Low | A remote server or its OAuth issuer may be a private or loopback address. A certificate the Mac trusts is still required, and no credential is sent when the issuer is looked up. | `gateway/transport/remote.rs:6`, `login.rs:102` |
| 9 | Low | A local MCP program is hashed, then opened again to run. Its libraries are not hashed, although PHASE-C.md says the whole runtime is. | `gateway/registry.rs:97` |
| 10 | Low | A CLI that stops reading its input can hold a model scan past its 20-second limit. | `provider/check.rs:238` |
| 11 | Low | A CLI found through `PATH` may sit inside the open project. | `provider.rs:26` |
| 12 | Low | Status and model checks use the same sandbox as a real turn, which is wider than they need. | `provider.rs:300` |
| 13 | Low | The preflight does not check backup CLIs. Codex and Claude can count as signed in although the check exited with an error. This affects reliability, not access. | `worker/providers.rs:88`, `provider/catalog.rs:56` |
| 14 | Low | In a run with an autonomy profile, a `must_fix` finding may name any path, and that text is not screened. | `engine.rs:1172` |

Codex rated 3, 11 and 12 high. They are lower here: 3 needs access that the person had granted, 11 needs a folder the person put on `PATH`, and 12 gives the check nothing that a normal turn does not already have. Codex also rated 6 high and proposed turning standing grants off. The owner approved those grants on 2026-12-20, so this review asks for honest wording instead.

## Checked and found sound

- **K1:** consent is tied to the folder's identity and read again before each request. Links, hard links, `..`, dot files and ignored files are refused. Reads are recorded before their text is sent.
- **B1a:** a profile cannot accept a result, approve a tool or widen a file grant. A replayed or forged decision is refused. A recovered run drops its profile.
- **D2:** requests, replies and connections are bounded per lane. An incomplete request has one deadline.
- **Phase A:** delivery checks the project, HEAD, branch and both digests again after the dialog. Only reviewed files enter the commit. Wave checkpoints cannot be rewritten or moved to another run.
- **Phase C:** dialog text is data, never script. Arguments come from one value for both dialog and call. HTTPS only, no redirects, credentials stay off the command line. OAuth uses state and S256 PKCE. The three-call limit holds across parallel workers and restarts.
- **Scratch cleanup** refuses a linked folder and runs only under the state lock.
- **CLI check:** arguments are fixed, model and effort values cannot add flags, and the environment is cleared.

## Not covered

- Real CLIs, real MCP servers, real OAuth and real Keychain prompts.
- How a real model reacts to hostile project text.
- Whether a hostile CLI can leave its process group. Codex raised this and it was not tested.
- The SwiftUI app and the update path.
