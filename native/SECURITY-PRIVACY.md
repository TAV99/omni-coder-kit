# Core security and privacy review · 2026-12-15

Scope covers the existing Rust controls at `c9cf945` and the offline verification tools in this worktree. The release pins moved to `25071f4` and then to `eca429c` (Core `22d4effe`) on 2026-12-19, to `6fb16a0e` (Core `cd5684de`) on 2026-12-23, and to `f513d2bb` (Core `5493c6b2`) on 2026-12-25. The controls added between `c9cf945` and `22d4effe` are reviewed in the [addendum](#addendum--controls-added-since-c9cf945--2026-12-19). Everything added after that, up to `cd5684de`, is covered by the [review of 2026-12-23](SECURITY-REVIEW-2026-12-23.md). The [review of 2026-12-25](SECURITY-REVIEW-2026-12-25.md) covers the new rule for replies that contain a credential. The exercise uses synthetic projects, local SQLite and compiled provider doubles. It covers the listed behaviors only. No customer data, real provider prompts, GitHub requests, third-party server sessions or GUI interactions were part of the review.

## Evidence by boundary

| Boundary | Reviewed controls and observed evidence | Operational limitation |
| --- | --- | --- |
| Worker inputs and changes | [Context](src/context.rs) excludes sensitive filenames and symlinks. [Workspace](src/workspace.rs) checks destinations and immutable tests. The scope, quota reassignment and graph tests retained the original grants. | Treat the full team as a trust boundary. Assignments, reviewer evidence and permitted dependencies can relay context across roles. |
| Provider CLI | [CLI setup](src/provider.rs) passes prompts through stdin with a restricted environment. Tests covered sibling-file isolation, output classification and payment flags. [Owner](src/provider/guard.rs) manages private scratch and the child group. | Real CLIs need their own local account state and can access the network. The offline doubles provide no assurance about a provider's retention or billing. |
| Projects and memory | [Project notes](src/store/memory.rs) bind notes to project identity. P14 checks isolation, revocation, replay and screening of note content in tool arguments. The [privacy test](tests/privacy.rs) confirmed a second project had no notes. | A private service home is a single local trust domain. Project scoping does not create separate operating-system accounts. |
| IPC and control | [Service](src/service.rs) requires a private home and a single writer. The [decoder](src/strict_json.rs) rejects duplicate fields. The release verifier checks executable identity, PID and socket ownership. Tests cover malformed frames and conflicting writers. | An application running as the same user can access private local data. Keep the service local and restrict access to the account. |
| MCP and plugins | [Tool runner](src/tools/runner.rs) validates the approved image and launches under the [tool policy](src/tools/tool.sb). Tests cover one-call grants, stale pins, read-only operation matching, untrusted results, cancellation and environment isolation. | Treat tool outputs and project instructions as untrusted. A tool grant does not authorize execution outside that request. |
| Git and terminal | [Git tests](src/integration/git_tests.rs) check the reviewed base, selected digest, active runs and preservation of checkout state. The privacy test checks that discovery excludes shell, integration, commit, GitHub refresh and draft actions. P4/P5 tests verify local receipts. | An operator must independently review a command, destination and proposed changes. No remote publication or signing was tested. |
| Storage, logs and reports | [Privacy regression](tests/privacy.rs) checks rejected credential-like input, a private chat and note, filtered views, shutdown logs and the stopped journal. [Report checks](tests/support/release_checks.py) reject extra fields, private strings and invalid success metrics. | Raw diagnostics may contain local information. Collect only reviewed, allowlisted report fields. |

## Observations and follow-up

1. **High priority for support handling.** The benign private marker remained readable in the stopped journal. This is expected for durable history. The test found it absent from the filtered handoff, timeline, agent cards, context budget and captured daemon stderr. The two synthetic rejected inputs were absent from the stopped main database and stderr. Treat the original, backups, WAL, raw events, private question bodies, patches and checkpoints as confidential. Use protected storage and an explicit retention policy before wider distribution.
2. **Medium priority for data minimization.** [Credential screening](src/context.rs) matches known patterns. Do not rely on it to identify every kind of secret. Keep credentials in the authorized provider's own stores. Keep a separate review step before sharing any diagnostic artifact. The test checks specific inputs and outputs, without making a general guarantee about all logs.
3. **Medium priority for deployment.** The verifier requires reviewed binary hashes, source revisions and a trusted local toolchain. Hash matching does not establish publisher identity. The signing, notarization and desktop verification gates remain open.
4. **Remaining coverage.** The CLI owner test covers daemon loss with a surviving owner. The [bounded soak](SUPPORT.md) samples one daemon at idle. Simultaneous owner failure, multi-hour behavior, live vendor integrations and desktop UI rendering remain unverified.

## Addendum · Controls added since `c9cf945` · 2026-12-19

**Scope.** This addendum covers the Core source changes from `c9cf945` to `2283af0c` (Core `62985616`, pinned at the time): 47 files under `native/src`. The review read the code and ran these checks:
- 29 hostile requests against `omni-core worker-preview` on a disposable project: 27 were refused, and the 2 accepted ones are explained below;
- the existing unit, worker and privacy tests;
- one new regression test.

It used no real CLI, account or customer data.

| Boundary | Reviewed controls and observed evidence | Operational limitation |
| --- | --- | --- |
| W5 worker tools | **Grants.** [Worker](src/worker.rs) accepts only exact grants: 1–32 paths, at most 12 editable. It refuses dot paths, sensitive names, `..`, absolute paths, case duplicates and links at any path component. Files must be regular, with one link and no NUL. Limits are 4 MiB per file and 16 MiB per snapshot. **Requests.** Strict JSON refuses duplicate keys and unknown fields, and the request limit is 64 KiB. Each request is bound to a snapshot digest of the root identity and file hashes. [Patches](src/worker/patch.rs) need ordered, exact anchors on editable files, and results are screened for credentials and conflict markers. **Probes.** Each probe was refused without blocking: symlink, linked folder, hard link, FIFO, traversal, dot file, sensitive name, read outside the grant, stale snapshot, read-only patch, overlapping edits, oversized page or request, and credential text on read or in a patch. The project file hashes were unchanged. [Tests](tests/worker_preview.rs) now include the linked folder, FIFO and credential patch cases. | Reads are bounded per dispatch. Up to 8 calls at most 128 KiB each, roughly 1 MiB, can still reach the provider. |
| Worker provider loop | [Providers](src/worker/providers.rs): the first call is a fixed handshake. Each later call must be one JSON operation; anything else is refused as `worker_tool_denied`. No native tools, paths or staging directory are passed. Before each dispatch the pinned CLI version is probed under the [sandbox](src/provider.rs). The sandbox profile and CLI flags have not changed since `c9cf945`. | The pin checks the reported version string, not the executable hash. A CLI update between the probe and the call is not detected. Version 2.1.347 changed to 2.1.353 mid-session during I5B. |
| Worker workspaces | **Isolation.** [Staging](src/worker/isolation.rs) is Core-owned: the folder is 0700, files are 0600, and the root inode is pinned. A manifest walk refuses extra entries. **Git.** [Verification checkouts](src/graph/worktree.rs) run Git with a cleared environment and no system or global config. Hooks and fsmonitor are off, the template is empty, protocols are off and pathspecs are literal. Dot paths cannot be written, so `.git` and `.gitattributes` are out of reach. The provider sandbox denies reads under `/private/tmp` and `/private/var/folders`. [Task diffs](src/store/workspaces.rs) accept only recorded paths and re-verify the base hash. | A 5-second Git limit fails closed on very large inputs. |
| Discovery and Lead dialogue | **Discovery Lead.** [Discovery](src/store/discovery.rs) uses a CLI-only Lead with prompt permission and a validated model ID. Text is limited to 8 KiB and screened. Threads stay bound to the project identity and share the 4-run capacity. A run needs the human's approval of the design. The model may only pick a subset of preset workers and cannot change grants. A fork carries discussion, never unanswered questions. **Worker clarifications.** [Clarifications](src/interaction/dialogue.rs) are answered automatically only with an exact quote from the shared goal, and a peer can veto it. Limits are 2 per task and 12 per run; otherwise the question goes to the human. | Discovery text and designs are durable private history. |
| Run budget, usage and exit evidence | [Run budgets](src/run_budget.rs) cap calls and automatic retries at 1–1024, shared by all dispatches. [Usage](src/usage.rs) and the execution report record byte counts only. [CLI exits](src/provider.rs) record the exit code, signal, stderr class, byte counts and numeric API status. Their messages are fixed strings; a test confirms that token-like stderr is not copied. No new code writes logs. | The budget is optional. A run started without one has no run-wide call cap. |

**Observations**

1. **Accepted risk: cost control.** The run budget is opt-in. The app omits it when the switch is off, and Discovery passes on whatever policy the human chose. On 2026-12-19 the owner decided against a default budget: a run may keep retrying failures until it succeeds. The owner accepts the cost and the risk of a failure loop. The budget remains available per run.
2. **Fixed in the pinned Core `22d4effe`: data minimization.** W5 lets a worker read far more source than the earlier 32 KiB inputs. The probe of Core `62985616` showed two gaps: the screening accepted a synthetic AWS access key ID (`AKIA…`), and it had no rule for `password: value`. A granted `.txt` file was accepted as intended.

   On 2026-12-19, [credential screening](src/context.rs) gained rules for:
   - standalone `AKIA` and `ASIA` key IDs;
   - `aws_secret_access_key` with spaced or colon separators;
   - a quoted `password: "…"` anywhere;
   - an unquoted `password: value` line, such as YAML.

   Type annotations, `${VAR}` placeholders, empty strings and prose with spaces are still accepted. The rebuilt worker preview refused the earlier probes.

   The release pair was rotated to this build the same day. Remaining gaps: an unquoted password in the middle of a sentence, and secret formats outside the list. Keep sensitive files out of grants.
3. **Low priority for data handling.** New durable private records:
   - Discovery messages, designs and step inputs and outputs;
   - worker questions and answers;
   - worker checkpoints with full file outputs and patch anchors;
   - worker artifact payloads.

   Observation 1 above applies to all of them. The privacy regression does not cover them yet.
4. **Low priority for qualification.** Worker version pins compare the reported version, not the executable. Requalify after any CLI update, as the [release guide](RELEASE.md#qualified-provider-clis) says.
5. **Coverage gaps.** No test feeds adversarial prompt injection through a real CLI. Offline doubles cannot show how a provider reacts to hostile file content.

## Support collection

Use the [filtered support report](SUPPORT.md) for incident triage. The [candidate report](evidence/p16/candidate.json) and [restore report](evidence/p16/restore.json) provide build evidence. Review each report before sending. They contain version identifiers, digests, aggregate counts, gate outcomes and synthetic check results. Keep all raw files local, especially `private/*.sqlite3`, provider config, compiled executables, sockets, histories, stderr, environment dumps and absolute paths.

For an incident, record the build hash, failing check name, affected lifecycle stage and whether a restart was requested. Preserve the original state before troubleshooting. Do not paste conversation text, customer source or token values into the issue. Reproduce with a minimal disposable project and share only the filtered result.

## K1 · Discovery project-read boundary

Reading is off until a person/client explicitly enables it for the canonical
project path and filesystem identity. **File contents go to the chosen CLI's
provider. The credential check is a pattern list, not a guarantee that all
secrets are detected.** Consent text must state both facts. A replaced directory
cannot inherit consent; replay of an old allow receipt cannot undo revocation.
Neither chat, project text nor model output can change consent or approve a run.

Core alone reads project files. The provider sandbox and CLI arguments gain no
filesystem access. Chat/design can request only bounded reads or their existing
reply/question/design output; team turns cannot read. All outcomes are serialized
JSON marked as untrusted data, not instructions, grants or approval. Path rules,
no-follow opens, regular-file/hard-link checks and full-file credential screening
precede range disclosure. Directory enumeration uses a no-follow opened descriptor
to resist a path-to-link replacement. A credential-bearing file supplies no search
lines. Exact safe manifest basenames are admitted through the same screening.

Consent and root identity are rechecked for each read. Revocation strips all
retained source outcomes before later provider calls and stays effective for the
rest of that turn. Already transmitted contents cannot be recalled. Durable
metadata is committed before the CLI call carrying text; failed audit writes
prevent transmission. Pending/cancelled/failed/interrupted steps retain metadata
without changing the meaning of step output. List audit fields are `path` (the
requested folder), `operation:"list"`, `bytes:0` and `outcome_bytes` (the serialized
outcome byte count); entry counts and returned names are not stored. Search terms
are screened before storage. Read source and search excerpts are transient;
generated replies may quote them and remain durable private conversation.

[IPC](IPC.md#k1--project-reads-in-discovery) documents output/work bounds, including
1 MiB whole-file screening, 48 KiB serialized outcomes, bounded scans and Git
subprocess limits. Git inventory fails closed for repositories, linked worktrees
and project subfolders. Global ignore files are not read, so a globally ignored
file may be disclosed if project rules allow it. Keep sensitive files excluded
in the project and leave consent off when disclosure is inappropriate.

No read paths, search terms or source text are added to service logs, unrelated
method errors, diagnostics or usage/cost records. The diagnostics script was read
without modification: it projects an allowlisted health summary and does not
query discovery/audit content. The SQLite journal, WAL and backups remain private
plaintext; audit metadata is also private. No real provider retention, billing or
prompt-injection behavior is qualified by offline doubles. Filesystem stalls are
outside cooperative scan deadlines; cancellation is checked between bounded work
units. The 180-second timeout is per CLI call, at most four calls per message.

## K3a transient discovery content

Discovery previews remain in memory behind locks independent of State/SQLite.
They have no Debug implementation and are never journaled, logged, included in
prompts, diagnostics or error evidence. Polling is an ordinary-lane memory read.
The existing successful discovery output is still validated and saved as before.
Failure details contain fixed reason codes and redacted numeric/process facts.
For Claude streaming, only the last result frame supplies failure diagnostics;
conversation text cannot cause a quota classification. Discovery additionally
rejects retained assistant/tool_use frames without executing tools.

Both raw JSON text and decoded reply/thinking fields use the unchanged
`context::check_text`. Each has a 128 KiB internal bound and each published field
has a 16 KiB UTF-8 bound. Screening uses overlapping bounded batches, with one
whole-field screen at completion; JSON characters are decoded once. The
64-character suffix protects split fixed markers. It is not by itself sufficient
for unbounded lookahead in quoted assignments, whitespace, URLs or JWTs:
open candidates hold publication while the actual credential shape can still
complete. Assignment/password candidates track key quotes, permitted whitespace,
separator and quoted/line value. A disqualifying character or a safe completed
value closes and releases the candidate. Normal words such as password, token,
secret, Claude, Code and Vietnamese prose therefore keep streaming. Only full
credential prefixes create token candidates; short fixed markers and AWS IDs
fit in the 64-character suffix. URL candidates hold from the scheme through the
open authority, never on an ordinary colon. A plausible JWT holds only its open
[-_.A-Za-z0-9] token; header/claims are validated once at their separators.
Candidate closure invokes the unchanged screen before releasing held text.
Line-password checks retain true line context rather than treating every
substring as a properties line. Candidate state and the rolling marker window
are bounded; candidate spans are screened on closure, not on every character.
The credential matrix covers every screen family with preceding/following prose,
long permitted blanks, text/thinking and 1-, 5- and 200-character pieces. At every
piece it checks that no six-character secret-value fragment has appeared.

A thinking credential clears and disables only thinking for that call. A reply
credential disables the preview; malformed preview JSON does likewise. These
preview decisions cannot authorize project reads, execute tools or change the
turn's final validation. Text is cleared on cancel, turn settlement, failed
spawn, unwind, store failure and shutdown. A restart cannot recover previews.
The provider owner still owns cancellation/process-group cleanup and Core still
waits for CLI exit rather than interrupting sign-in-state saving at result time.
Discovery observes at most 32 MiB and retains at most 2 MiB of stdout; it drops
only recognized partial content records, retaining tools/unknown records for
validation. Existing provider sandbox rules and context screening are unchanged.

## K3b replies, notes and reading consent

**Replies.** Chat replies keep up to 128 KiB, screened before they are cut. Messages, questions, designs, notes and team choices keep `check_text` and their limits.

**Hidden blocks (SEC2).** A line refused only for a password, API key, client secret or access token assignment hides its whole block. The narrow test removes assignment key names and requires the line to pass `check_text`. Every other refused line still refuses the reply, including tokens, bearer headers, private keys, AWS keys and URL passwords inside a hidden block.

- A block is a whole backtick or tilde code fence (through the end if unclosed), or a run of lines up to a blank line. Outside fences, open brackets keep a block open across blank lines; unmatched closing brackets do nothing. An opening backtick run with more backticks later on the line is not a fence.
- Values after the triggering keys' `=` or `:` are collected whole without a trailing `;` or `,`, as the inside of the quoted text they start with (a backslash escapes the next character), and split at whitespace, quotes and `, ; ( ) [ ] { } < > = :`. Values of at least six characters hide every other block containing an exact match. Outside fences, a block after blank lines that starts with indentation is also hidden if the preceding block is hidden, including by a repeated value; this continues down the chain. Fences neither start nor continue a chain. More than 64 distinct values refuses the reply, bounding the search to linear time.
- Each hidden block becomes `[Omni: block hidden, possible credential]`; `masked` counts blocks. The result must pass `check_text` as a whole. Live and saved replies use this same function. Live preview stops at the first refused line and the final frame settles the result. Refused replies are never saved or logged.

Known limits of SEC2:

- Hidden values shorter than six characters are not searched for in other blocks.
- A different secret in another block stays visible when `check_text` does not recognize its name.
- Outside a fence, a value continuing after a blank line stays visible when no bracket is open and the next line is not indented.
- Lines preceding the credential may appear during live preview. They are removed at the end and never saved.

**Notes.** Notes are plain text in the private database (`discovery_notes`, the `discovery_context` cache and human `thread_note` journal inputs). Core ignores a CLI's note unless that turn requested one; an unasked note cannot replace a person's edit. A requested note is accepted only from a complete strict envelope and must pass its own size and credential checks. It is data, never an instruction, a grant or an approval. It goes only to the conversation's CLI in chat and drafting turns. The timeline, search, runs, workers, logs and diagnostic exports never contain it, and the live preview does not show it.

**Reading an old reply** returns saved text of the same thread only, so it needs no project consent. Each use is recorded without its text.

**Reading consent.** One answer can cover any CLI in a project, or every project without an answer. An answer from before K3b covers only the CLIs that had completed a turn there. Core checks the provider of the turn, at its start and before each read. A project's "no" always wins.
