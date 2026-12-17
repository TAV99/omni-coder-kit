# Lead P5 offline evidence · 2026-12-17

**P5A passed on candidate `438d2352`. P5B remains open.** Nine of eleven rows passed at the CLI level. L01 needs keyboard focus verification. L11 reproduced a resize discrepancy in an offscreen window and needs a visible app check. No visible window, installed app, live account or release approval was involved. [P5 plan](plans/lead/P5-e2e.md) · [handoff](HANDOFF.md)

## Candidate identity

The candidate was assembled in a disposable local clone. No branch merge, new candidate commit or change to either checkout's Swift code occurred. The tests began on the exact staged Core tree. After the preparation commit the clone was detached at that commit. The combined Git tree remained identical. The release journey ran again at that revision.

| Input | Identity |
| --- | --- |
| Core | `codex/lead-readiness` at `b47807d6c980f6d8f7de35af0b71180be91f1411`, tree `ef1189c395957b90dc2040e0e97e8a6fc3083582` |
| Desktop | `agy/lead-execution-ui` at `0e92d057901a706966974efd8de91de59516f23c` plus the owner's uncommitted P3/P4 files. The 202-file input manifest SHA-256 was `bc2230e882d1548ebd122ff21645804b463416fb9d11db7641c4c0cf2422baac`. |
| Combined tree | `438d235287991a3d3332651046e8bd9c09792fc3`. Applied only the 39 OmniKit changes relative to `a9789ff6` to the clone. Preserved Core's `LeadDesign.swift`, its tests and stricter `RunDraft.swift` validation. |
| Combined OmniKit | 204 files. Manifest SHA-256 `8c910217607a80b7fbd28cfc25e3144cffca1fae0a9294c8bb44c11b2b943a92`. Each manifest lists `shasum -a 256` for `Package.swift` and files below `Sources` and `Tests`, sorted by relative path in C order. |
| Toolchain | macOS 26.6.2 (25G83), arm64, Xcode 27.2 (27B52), Swift 6.4.2, Rust 1.100.1, Cargo 1.100.1, Node 24.16.0. Dependencies came from local caches. |

| Release artifact | SHA-256 |
| --- | --- |
| `omni-core` | `191299e24e948bd17c1963a2201f9048953ffba9fb2450ba8ab5a09b7305d8f2` |
| `OmniNative` executable | `e53ad9949bbdf23c87cebaaedd3f69b518636be5ce2b4bb917ab7d8db8dd5a21` |
| `OmniCore.o` | `292fba2bbf5c970f25b7fd09f87b083213d89a2697644374b6158aa32c196ece` |
| `OmniUI.o` | `48e30d0f9c221d8e47740d5da3992d14f3938db05298241af48963791b9d18f8` |
| CLI double for `codex`, `claude` and `agy` | `e7e6c7c79989ed74c3ba63c83c91a194126db05c260f60f238e74b92097c834d` |

The CLI doubles came from [recovery.c](tests/fixtures/recovery.c) with `-DP15`. The [Rust fixture](tests/support/mod.rs) verifies binary identity, imports, permissions and service ownership. The desktop probes used private homes, state, preferences and a local bin directory containing the verified doubles and Node. Node ran the synthetic sum test. Daemon PIDs were 2672 and 94219 for the Rust journey, 96901 for the final faults probe and 96959 for the final layout probe. All are historical. The probes checked the socket owner before dispatch.

## P5A results

The [shared checks](plans/lead/README.md#shared-checks) used the combined package. The [release commands](plans/lead/P5-e2e.md#p5a-freeze-the-candidate-and-run-offline-contracts) used two Rust test threads, locked dependencies and offline mode. Both binary hashes matched the handoff copies. The Core hash also matched both Rust journeys and every Swift contract run.

| Check | Result |
| --- | --- |
| Rust | 266 passed including 72 E2E, zero failed. Six opt-in checks excluded the library benchmark, sandbox, installed CLI probe and three pinned release drills. The focused selection passed 50 tests with two opt-in exclusions. |
| Static checks | Formatting and Clippy in dev and release passed across all targets and features with warnings denied. All 14 Python contract checker tests passed. |
| Swift | Strict test build passed. Standalone xUnit listed 298 tests with 71 fixture-dependent skips. A separate full run with the private fixtures passed all 298 with no skips or failures. It kept the quota suite isolated and removed only the positive name filter from a temporary runner copy. |
| `--require-p4` | Two runs passed 79 tests each, 10/10 historical scenarios, all nine [Lead suites](DESKTOP.md#lead-contract-coverage). Retry 7, execution 6, discovery 6, discovery windows 4, design 4, team windows 2, threads 4, dialogue 4 and continuity windows 2. The combined package includes an extra `RustLeadDesignTests` case beyond the split package's 78. A local comparison expecting 78 was corrected after checking the suite inventory. |
| Node | `npm test` passed on both the preparation tree and combined candidate. Each run had 3,425 passes, 12 skips, zero failures. |
| Release app | Unsigned Xcode Release build succeeded. Xcode skipped App Intents metadata extraction because the target has no AppIntents dependency. |

## P5B offline matrix

The CLI probes linked the exact Release objects above. They called the real Swift discovery, session and app model APIs over the private socket. The layout probe also hosted `RunWindow` offscreen. Swift Testing supplied the complementary multi-window and fault cases. **Pass** below covers those observed behaviors only. It does not certify visible controls, visual quality or assistive technology. The app executable itself was built and hashed but never launched.

| ID | CLI outcome | Observation |
| --- | --- | --- |
| L01 | Blocked | Text, single and multiple choices, cancellation, lost reply and one response per key passed with no early worker. Keyboard focus after settlement is unverified. |
| L02 | Pass | Two sessions shared a design. Rejection and edit changed the digest. A stale approval was refused and the new one succeeded. The design history test retained the prior revision. |
| L03 | Pass | Passive inventory launched zero providers. Recommendation then explicit routing retained the test read scope. Preset drift and removed grants invalidated stale choices. |
| L04 | Pass | A socket relay dropped the accepted start reply. Reconciliation and a competing window produced one run. The reviewed policy reached the gate. No worker ran before approval. |
| L05 | Pass | Backend asked a question while Frontend completed. One human answer resumed the matching turn. Two tasks finished, with one attempt on the sibling. |
| L06 | Pass | Synthetic quota transferred task b from Frontend to Backend. One card held both attempts. Task a ran once. Separately, `leadSuggestionAfterQuotaRecovery` required explicit review before applying graph version 2. |
| L07 | Pass | The 1,024-byte limit blocked a worker. Retry kept that limit and the parent link. An explicitly edited draft used 65,536 bytes with no parent. No worker started at either new gate. |
| L08 | Pass | Cancellation, detach and interruption ran separately. `p15WindowsShareOneRunThroughDetachAndRecovery` converged on one child. `recoveryChildReusesTask` verified a fresh plan gate and reused task output. |
| L09 | Pass | The release client read totals and one requested diff. A deliberate temporary base change refused a second diff and retained statistics. The base was restored. The reviewer verified both merged changes and the scoped test. |
| L10 | Pass | Two linked runs, pinned paging across restart, search, fork, archive, restore and project switching passed across the thread and window cases. No duplicate cursor or reopened old request was observed. |
| L11 | Fail | Legacy capability fallback, localized rejected sign-in and long input tests passed. Offscreen width grew by 240 pt on expansion across the compact threshold. Keyboard navigation, focus and VoiceOver need a desktop check. |

### Resize reproduction for the UI owner

Use the Release layout probe with the reviewed run at `awaiting_human`, an unshown resizable `NSWindow` and `NSHostingView<RunWindow>`. The probe uses an AppModel without a WorkspaceModel. At height 760 pt, request widths 1400, 1024, 1199, 1200, 1200, 1366, 1199, 1201. After one second, observed widths were 1400, 1024, 1199, **1440**, 1200, 1366, 1199, **1441**. The first expansion changed the requested size in both sequences. The documented minimum is 1024. A preliminary 850 pt probe was outside that range and was excluded.

Verify this in the visible test app with a workspace, including the sidebar and inspector. Inspect `RunWindow.setCompact` and `Metrics.compactWindowWidth`. The measurements do not establish the cause or whether a visible drag behaves identically. The CLI process had no Accessibility trust. No permissions or system accessibility settings were changed.

## Local handoff and cleanup

The ignored `native/target/lead-p5-438d2352/` directory holds the frozen pair, manifests and CLI probes until build cleanup. The app copy is `OmniNative-P5Offline.app` with a separate bundle ID `dev.omni.native.leadp5offline`. The executable is byte-identical to the Release build. The local probe sources and binaries are separate from app sources. From the Core checkout on this Mac, run the following checks before any desktop walkthrough.

```sh
cd native/target/lead-p5-438d2352
shasum -a 256 -c SHA256SUMS
/usr/bin/python3 -I -B probes/run.py Faults
/usr/bin/python3 -I -B probes/run.py Layout
```

The Layout probe reports settled widths. Its exit code only verifies the workflow and cleanup. Compare the measurements with the requested widths to assess L11.

The final two probes stopped the services, checked recorded provider processes, verified unchanged project content and removed their temporary homes. The synthetic source manifest digest was `6ecfd5caf39b3514bc82be65c8504827ea9c920b59919c3c86eb1f617a4215c5`. The continuous run stopped at the human decision. No candidate was accepted, exported or integrated by the Lead journey. The separate legacy delivery test used its own disposable historical receipt.

For the visible retest follow the [isolated desktop procedure](plans/P15C-full-application.md). Use fresh private preferences, HOME, state and a disposable project. Verify PID and CLI resolution before dispatch. Do not use the default development launcher. Recheck affected cases on any new build. P5C is live pending. The earlier P15C evidence and P16 release decision remain separate.
