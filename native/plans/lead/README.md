# Lead P0–P5 · Implementation handoff

**2026-12-17 · [P5A passed](../../LEAD-E2E.md) on combined tree `438d2352`. P5B has 9/11 CLI passes and awaits visible desktop checks. P5C live pending.** This track connects the existing Rust workflow to one desktop conversation. The earlier [native milestones](../../ROADMAP.md) retain their original numbers. Refer to this track as **Lead P0** through **Lead P5**. A checked box requires evidence on the relevant build.

The [P2–P4 offline Core readiness guide](READINESS.md) on `codex/lead-readiness` links the JSON-RPC examples, verification commands, library benchmark and disposable sandbox. These are separate from the P0 checkout and the ten P15 scenarios. Keep the desktop entry conditions below.

The [A–F offline reliability audit](HARDENING.md) uses its own worktree and synthetic providers. It covers long transcripts, quota recovery, interruptions, worker usage and linked workspaces. The [G–J follow-up](HARDENING-FIX.md) covers partial checkpoints, Vietnamese search, compact task prompts and competing retries. Both reports are separate from desktop sign-off.

[K–P offline verification](HARDENING-KP.md) adds four-worker interruption and cancellation, restart and integrity checks, provider routing, 5,000 and 20,000 step libraries, a Lead decision audit and the P5B retest matrix. Run `bash native/test-lead-reliability.sh` from the hardening worktree for A–O.

## Work order

| Phase | Owner | Entry | Exit |
| --- | --- | --- | --- |
| [Lead P0 · Retry](P0-retry.md) | Desktop | Reproduced on the combined branch | Child and gate preserve the reviewed policy. Changing limits requires explicit input. |
| [Lead P1 · Contracts](P1-contract.md) | Core | Start alongside P0 | Offline tests cover discovery through execution, replay and checkpoint eligibility. |
| [Lead P2 · Discovery](P2-discovery.md) | Desktop | P0 verified, P1 fixture available | A project and one CLI Lead suffice to discuss and clarify a goal. |
| [Lead P3 · Design and team](P3-design-team.md) | Desktop with Core review | P1 and P2 pass | Exact design and roster reviewed. Only plan approval releases workers. |
| [Lead P4 · Continuity](P4-continuity.md) | Desktop with Core review | P3 linked run | A/B/C connect the library, provider routing and worker questions to the same thread. |
| [Lead P5 · E2E](P5-e2e.md) | Core and desktop | P0–P4 on one identified build | CLI contracts, desktop offline verification and separately authorized live evidence are reported individually. |

## Source of truth

- Core checkout `codex/lead-readiness` at `b47807d6` includes the Rust registry, Swift implementation and contracts. Begin with [Core handoff](../../HANDOFF.md), [product design](../lead-design-and-delegation.md), [discovery](../../LEAD-DISCOVERY.md), [continuity](../../LEAD-CONTINUITY.md), [execution](../../LEAD-EXECUTION.md) and [worktrees](../../LEAD-WORKTREES.md).
- The desktop checkout `agy/lead-execution-ui` at `0e92d057` with P2 at `c549c375` has its own `apps/macos/HANDOFF.md`. Read the plans here, including working copies before commit. It lacks Rust and the combined branch's local `LeadDesign.swift` preview. Preserve the additional `RunDraft` validation when integrating. Both trees have the seven original D/E/F app changes. The P3 and P4 desktop changes tested on top of that revision are uncommitted. See the [handoff](../../HANDOFF.md) for the package manifest and contract counts.
- Keep `codex/native-integration`, `3.2.0`, the installed app and the user's service state untouched. Follow [Graphify](../../../GRAPHIFY.md) in each worktree. A UI reference is insufficient evidence of service support. Match `health.methods` per operation.
- One chat belongs to a project thread. Thread version, feed cursor, plan version, run sequence and worker request identity are independent. Rust owns transitions, grants, persisted receipts and shared content. Do not synthesize approval from a message, a replay or a local preview.
- Use isolated CLI doubles for offline checks. Any live follow-up requires explicit authorization. Keep provider APIs, uploads, automatic retries, candidate acceptance, export, push, merge and release out of scope. Record changes for review before any requested commit. Keep text, raw prompts, answers, notes, credentials and diffs out of logs.

## Shared checks

Run from the Core root. Set `kit` to the absolute package path of the desktop worktree under review. Use the bundled package only after integration. Run `bash native/setup.sh` only when preparing missing prerequisites in the development checkout. Check [contract setup](../../DESKTOP.md) first.

```sh
# Change the desktop branch when testing another agent's revision.
desktop=$(git worktree list --porcelain | awk '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/agy/lead-execution-ui" {print p}')
test -n "$desktop" || exit 1
kit="$desktop/apps/macos/OmniKit"
git rev-parse HEAD
git -C "$kit" rev-parse HEAD
git status --short
git -C "$kit" status --short
(cd native && cargo fmt --all -- --check && cargo clippy --locked --offline --all-targets --all-features -- -D warnings)
(cd native && cargo test --locked --offline --release --test e2e -- discovery:: execution:: worker_dialogue readiness:: --test-threads=2)
/usr/bin/python3 -B native/tests/support/test_swift_contract.py
(cd "$kit" && swift build --build-tests -Xswiftc -warnings-as-errors && swift test)
CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p4 "$kit"
```

Use the contract runner for `P15Fixture` suites. It builds a temporary release service view, prepares the delivery case, checks xUnit output and cleans up. Expect all ten historical scenarios and each new suite to run. A filtered zero, skip or mock-only success cannot count. The [P4 check](../../DESKTOP.md#lead-contract-coverage) requires all nine Lead suites. Select `--require-p3` for the six suites through design and team review or `--require-p2` for the four suites through discovery. Omit the phase flag for older clients or work in progress and record any missing suites. The [Core rehearsal](P5-e2e.md#core-rehearsal-before-integration) can run independently while the client is in progress. Record P5 desktop evidence separately. Run `npm test` in each changed checkout before commit. Run `scripts/graphify build` then `scripts/graphify check` after edits.

## Handoff after each phase

Record date, phase, owner, both revisions and working changes, commands, executed case names, counts, failed assertions or skips, remaining risks and next owner. Attach sanitized evidence. Update [roadmap](../../ROADMAP.md) and the relevant handoff. Keep offline, desktop and signed-in results distinct. P5 does not confer [P16](../../P16.md) approval.
