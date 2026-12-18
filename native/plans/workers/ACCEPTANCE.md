# W8 · Large project acceptance · 2026-12-18

**Offline result** — Both release runs selected four tests and passed all four. They produced identical patches and final file hashes across five completed journeys. The legacy contract runner passed 78 checks with all ten historical scenarios. This qualifies the tested CLI workflow for integration review. Desktop behavior, provider accounts and release approval remain separate.

## Inputs

| Input | Identity |
| --- | --- |
| Core and project archive | W7 commit `df9101297c72e098fc632f49435dea985d7280f6`, tree `b74b727a1928696de843781a8020bb94f9399373` |
| Release Core SHA-256 | `12761d3a7d82ad4c75cc61a4f680ce6785e78b01e215be9b5582826d1a05a1c1` |
| W8 test module SHA-256 | `fba97a61636615be9ef7288c0b914c08d4426dcaa21d39c84e44ba00145446b2` |
| W8 archive double header SHA-256 | `8f9c78724e599c8d8dea42ee22e8a09226a55a5fed1c94b6ff5de9b3b82ebab8` |
| Legacy contract client | OmniKit exported from `269b96df12bedd863fa7265488483b9a790ead57`, package tree `bffd4435a4bfa3cdee2e5156ae271fb37ac1d44d` |
| Environment | macOS 26.6.2 (25G83), arm64, Rust 1.100.1, Node 24.16.0, Swift 6.4.2 |

The W8 changes add offline tests, CLI fixture behavior and documentation. Core production sources and the release binary stayed identical to W7. Both normal and four-way Node runs on W7 had 3,425 passes and 12 skips with no failures or cancellations.

## What ran

1. Each synthetic editor received a separate file of exactly the indicated size. Both files included repeated code, Unicode and a long line. Omitting `worker_artifacts` reproduced the context refusal before an editor launch at every size. Enabling the [reviewed policy](../../examples/coordinate/worker-artifacts.json) allowed both tasks to start in the first wave. Each used four CLI calls including its handshake, search, read and anchored submission.
2. A fresh Git archive of the 1,356-file repository included the 184-file OmniKit subtree. The test added a local Node assertion file before taking the baseline. Discovery led to design approval, team proposal, confirmation of the same policy at the plan gate and two simultaneous task grants. Each editor found a diagnostic past byte 32,768, read a 64-byte window and changed the intended text in a different JavaScript module. Both task diffs were readable. Core's editor currently supports JavaScript, Python, Rust and TypeScript. No Swift file was granted or changed.
3. In the recovery run, agy exhausted quota on task B. The Lead reassigned B to Claude. A used four calls and B used six including the failed dispatch. The service was killed after merged tests and before review approval. Repeated recovery returned the same child. It reused both checkpoints without an editing call and repeated plan approval, tests, independent review and the human decision.
4. The Node test independently compared both entire files with precomputed SHA-256 values. The harness checked completion receipts, verified that premature export failed, accepted the current digest and applied the exported patch with Git to separate copies. Both outputs matched the expected file hashes. The original tree retained its names, file bytes and modes. Each run checked SQLite integrity and foreign keys, waited for the fixture processes and verified removal of its private home.

## Measurements

Each pair is the first and second sequential release measurement on one machine. The input column counts bytes per file for synthetic runs. The archive edited files of 287,367 and 202,520 bytes.

| Input | Calls / launches in each run | Serialized input bytes | To human gate, ms | Core RSS, KiB | DB + WAL growth, bytes | Reused tasks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 32 KiB + 1 | 10 / 18 | 17,760 / 17,758 | 1,960 / 1,482 | 8,752 / 8,704 | 675,680 | 0 |
| 200 KiB | 10 / 18 | 17,767 / 17,766 | 1,548 / 1,484 | 13,360 / 13,088 | 1,367,840 | 0 |
| 2 MiB | 10 / 18 | 17,775 / 17,776 | 2,116 / 2,024 | 66,528 / 68,784 | 13,162,800 | 0 |
| Project archive | 10 / 21 | 20,031 / 20,031 | 1,742 / 1,670 | 15,024 / 15,184 | 2,463,760 | 0 |
| 200 KiB with quota and restart | 13 / 23 | 20,795 / 20,798 | 5,608 / 5,426 | 14,624 / 14,640 | 2,649,160 | 2 |

Calls and serialized bytes come from run execution reports. Recovery sums parent and child. Launches include CLI version probes and discovery activity outside those reports. An interrupted call may have no final usage sample. Time starts after fixture setup, before discovery or direct start, and includes simulated approvals and any restart. RSS is a single daemon sample at the final gate. Database growth counts logical file lengths at that point. Neither figure measures peak usage. Exports and cleanup follow the sample.

The two 2 MiB inputs increased serialized context by only 15–18 bytes relative to the smallest pair in these fixtures. They also grew the journal by about 12.6 MiB. Large unchanged spans still cost memory and storage during reconstruction and replay. This sample does not establish live provider latency, billing, peak memory or sustained capacity.

## Reproducibility

The result digest covers the ordered JSON array of target names and expected file SHA-256 values. The same short edits and surrounding lines give the three synthetic sizes the same patch digest even though their final files differ. The recovered 200 KiB case matches the uninterrupted case in both columns.

| Input | Result SHA-256 | Patch SHA-256 |
| --- | --- | --- |
| 32 KiB + 1 | `90f579cfa7b491a27318a14a72766458aa081d7711fb45d8d25c31f5abe3a05b` | `72273bcafaea323186b9157bdee5f3e1a304e5d27ee2cf0b2f210e3b7da34aba` |
| 200 KiB and recovery | `85965b1b9f263b061402e2474b6370c2babfda50ed18e5a0bae6c05fdea866e9` | Same synthetic patch |
| 2 MiB | `d4f168ce00b02d33664f3bb0d2f5669147cd4cab238fc227d382f0bcdded2902` | Same synthetic patch |
| Project archive | `4693520af381f2ee38dbc6e414dfeaa41a3d4f234e78b3841bafecee710e043f` | `e40278006f225674cffee0464580919f02dd11b1ffb5661ed285be01c7c7b8a3` |

From `native/` on macOS with the W8 tests, the cited Git objects, local dependencies and offline toolchain available, run the commands below. Without the revision variable, the archive test resolves the current commit once. It never archives unstaged files.

```sh
export CARGO_NET_OFFLINE=true
export OMNI_W8_REVISION=df9101297c72e098fc632f49435dea985d7280f6
cargo test --locked --offline --test e2e worker_large
cargo test --locked --offline --release --test e2e worker_large -- --test-threads=1 --nocapture
```

Require four selected tests and five `OMNI_W8` rows for each recorded release run. For the legacy pair, export only the cited client package tree into a fresh temporary directory. Run `bash test-swift-contract.sh --require-p4 "$kit"` with `kit` pointing at that exported package. Remove the disposable package and build after the command. All nine Lead suites passed alongside the ten historical P15B scenarios. This checks the older contract and leaves W7 selection disabled in that client.

## Regression coverage

The full offline release suite passed 334 tests including 119 E2E cases with zero failures. Eight opt-in checks stayed excluded. These cover the library, transcript and long-session profiles, developer sandbox, installed CLI versions and three P16 release drills. Release Clippy with warnings denied across all features and targets, formatting, 20 Python support tests and the Graphify regression passed. The twelve P5B handoff checksums matched.

## Remaining risks and rollback

- This trial covered two small edits in large files. Arbitrarily large patches or creations can still exceed the CLI response, 192 KiB review or 4 MiB IPC limits. The 4 MiB per-file ceiling was not benchmarked here.
- The archive assertion checks the exact intended edits. The trial does not run a project-wide test command inside the archived tree. The separate Node regression runs cover the unmodified W7 tree.
- No installed app, accessibility session, live provider, network delivery or real project integration was used. Keep the frozen P5B pair separate.
- To stop using W7, omit `worker_artifacts` for new jobs. Keep a compatible Core for existing receipts. To downgrade, stop the test service and restore the pre-W7 private home including SQLite sidecars. Follow the [retention and rollback guide](../../WORKER-ARTIFACTS.md#retention-and-rollback).
