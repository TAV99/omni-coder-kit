# SwiftUI handoff · integrated Rust Core

Copy the prompt below to the UI owner. Read [P15C](P15C.md), [IPC v1](IPC.md#terminal-error-codes) and the [desktop runner](DESKTOP.md#offline-contract-check) first.

## Prompt for the UI agent

Work on Omni Native macOS in the designated UI checkout. The UI baseline is `ba48c66`. Verify the checkout includes that revision and the LF2 label. Preserve any newer changes. Use the integrated Rust source at `/Users/ben/.codex/worktrees/native-integration/omni-coder-kit/native`. The integration branch may still have uncommitted changes. Use the actual directory and record the release binary SHA-256, never assume the branch name identifies its built contents. Keep all edits in `apps/macos/` and its tests. Leave Rust, fixtures, shared documents, release pins and other worktrees unchanged. No commit, push, integration, signing, live prompts or publication.

### 1. Decode and present failures

- In `CoreIPC.swift` decode optional `Health.restartRequired` (missing means false) and `Run.errorCode`. The decoder already converts snake case. In `RPC.swift` preserve numeric JSON-RPC code and message and decode optional `error.data.reason`. Existing remote errors, missing fields and unknown reason strings must continue to decode. A malformed optional extension must not hide a valid refusal.
- Use one presentation mapping for run details, Lead thread, inspector and actionable errors. Keep the existing `task_failed.reason == "auth_required"` label. Use the affected executor's actual provider when known. Do not parse English messages, assume the original worker ran, expose raw JSON as a primary label or present sign-in as quota exhaustion. Keep technical details private and opt-in.
- Include unit tests covering every code, unknown and missing values, legacy Core replies and a successful run with an earlier quota attempt. Suggested Vietnamese copy follows.

| Source | Code | Suggested message |
| --- | --- | --- |
| run | `service_interrupted` | Phiên bị gián đoạn khi Core dừng. Xem lại hoạt động trước khi khôi phục. |
| run | `settlement_failed` | Core chưa lưu được kết quả cuối. Kiểm tra lịch sử trước khi khôi phục. |
| run | `auth_required` | CLI cần đăng nhập lại. Đăng nhập trong Terminal trước khi thử lại. |
| run | `quota_exhausted` | Đã hết hạn mức. Xem thời điểm đặt lại nếu có. |
| run | `no_authorized_worker` | Không còn worker phù hợp. Kiểm tra đội và quyền đã cấp. |
| run | `recovery_exhausted` | Đã hết lượt điều chỉnh kế hoạch. Xem lại các task chưa hoàn thành. |
| RPC | `service_busy` | Core đang bận. Chờ một run kết thúc rồi thử lại. |
| RPC or health | `restart_required` | Core cần khởi động lại. Kiểm tra dung lượng và quyền ghi trước khi khởi động lại trong Terminal. |

### 2. Handle service state across windows

- `RustCoreClient.health` currently captures the handshake. Obtain fresh `v1.health` after reconnect or a refusal and during bounded workspace refresh. Avoid a new unbounded timer per view or overlapping calls. Discard stale results after a project, session or daemon change.
- While restart is required, display a persistent accessible reason. Prevent new starts, retries and recovery children. Preserve drafts, history, existing run inspection, controls for draining active work and unresolved receipt keys. Do not stop the daemon, resend a prompt automatically, change a request key or treat `running == 0` as successful settlement. A busy service is temporary and does not require a restart.
- After a successful fresh handshake, refresh history, snapshot, gate and recovery eligibility. Require explicit user action before dispatch. Preserve the multi-window rule of one recovery child. Test normal → restart required → new healthy daemon as well as legacy health and transient transport errors. Inject response frames in test code only.

### 3. Address the open UI findings

- Fix G2/L1 first. After Send, keep focus in the composer when it remains writable. Preserve the next keystroke. Avoid stealing focus from a new question, modal or another window. Restore focus after closing the plan-change popover (L2).
- Review L3–L6. Respect valid launch defaults without enabling paid or unintended live work. Distinguish New Window from New Run, show a useful empty state and avoid duplicate menu actions. Invalidate stale delivery actions as soon as a decision is known. Retain M1–M3 fixes for history, inline refusal and short-thread geometry. Check the inspector before first plan approval.
- Review actor isolation in `CoreFlowPresentationTests.swift` where `CoreExtensionsPinTests` calls the main-actor `pins(for:saved:)`. Keep strict assertions. Remove surplus EOF blank lines from `ConfigModel.swift` and `PlanView.swift` when touching these files.

### 4. Verify with CLI only

Use SwiftPM and the real Core contract script. Use local fixture services and disposable directories only. Run the following from the UI checkout with the integrated native directory available.

```sh
set -eu
export CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2
native=/Users/ben/.codex/worktrees/native-integration/omni-coder-kit/native
kit="$PWD/apps/macos/OmniKit"
(cd "$kit" && swift build -Xswiftc -warnings-as-errors && swift test)
bash "$native/test-swift-contract.sh" "$kit"
bash "$native/test-swift-contract.sh" "$kit"
shasum -a 256 "$native/target/release/omni-core"
```

For a client regression test, reuse the guarded fixture setup and compiled P15 doubles in `RustContractScenarios.swift`. Use a fresh temporary HOME, state, project and CLI-only team. No real provider resolution, real credentials, SQLite writes or production test hooks.

- A5 uses goal `p08-multiple` with `interactive_questions: true` in interactive coordinate mode. Reject empty, duplicate or unknown choices. Submit Apple then Email and verify canonical order, one durable receipt, no dispatch before approval and no second answer after replay.
- LF2 uses goal `p15-auth` with Claude workers for both A and B. Only B returns a synthetic 401. Verify A remains completed, B carries `auth_required`, two revisions remain and there is no replan. For a separate quota case, use goal `sum` with the AGY worker for B and no fallback workers. Check `quota_exhausted`. Restore the authorized fallback in another run and verify recovery preserves A.
- Keep private provider output, paths, project content and tokens out of the report. Stop only services created by these tests. Report actual test counts, skips, failures, build identities and changed paths.

Stop after CLI verification. For the next separately assigned desktop pass, list A5, A6, B3–B4, E7–E9, F2, F4–F5, G2, G4–G5, multi-window restart and LF2 as pending until observed in the built app. Report clipboard export separately from saving a file. Keep live provider runs out of the retest.
