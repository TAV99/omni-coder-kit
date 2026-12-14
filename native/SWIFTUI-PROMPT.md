# Implementation prompt for the SwiftUI worktree

Continue the existing Omni Native macOS app in the SwiftUI design worktree. Speak Vietnamese to the user. Keep documentation and code comments in English, and keep the interface in Vietnamese. Preserve all current worktree edits. Do not commit, push or integrate changes.

Find the Rust checkout with `git worktree list`. Read its `native/HANDOFF.md`, `native/IPC.md`, `native/DESKTOP.md` and `native/SWIFTUI-REQUIREMENTS.md`. Read the Swift checkout's `docs/SPEC-NATIVE-CORE-EVENTS.md`. Inspect both app entry points and the implementations of RustWindow, AppModel, RustSession, RustCoreClient, DesktopState, RunStore and the cross-language tests before editing. Reuse the P0 bridge. Work in the Swift checkout. Report any genuinely missing Rust capability with a concrete proposed method, payload and test. Do not fake a successful result.

Update the current UI in place. Preserve the macOS design, split view, inspector, keyboard commands, compact layout, accessibility, typography and sample scenarios. Use the existing components. Avoid a new dashboard or wholesale redesign. Work in this order.

1. Replace launch-variable-only project and mode selection with project opening, saved teams, four explicit run modes, suite and grant configuration and project-scoped history. Keep the launch variables for development. Keep real sessions and previews clearly separate.
2. Bind plan approval and change requests to the displayed version. Show changes, named reviewer and dependency waves. Show Lead message delivery and replies without treating chat as consent.
3. Add the graph and recovery timeline. Distinguish owner, executor, attempts, revisions, quota, eligible CLI workers and valid checkpoint reuse. Expose run controls and turn controls separately. Show a safe retry for failed or interrupted runs, including failures before planning.
4. Display reviewer notes, optional finding locations and corrective feedback. Use the correction gate and validate selected finding IDs against the displayed task. Show revalidation progress and current build and test evidence.
5. Replace the temporary proposal slot with a single reviewed candidate. Show the canonical merged diff, shared paths once, merge decisions, both digest meanings and stale-source errors. Accept or reject the whole candidate. Export and copy only the fresh Core patch. Never imply that export modified the repository.
6. Wire real preset editing, supplied-file telemetry and CLI availability. Keep permissions immutable during a run. Explain unavailable controls. Do not add paid APIs, inferred login or quota, SQLite access, remote integration, Git actions or unsupported service calls.

Use the acceptance checks in the requirements as the test plan. Add focused Swift tests for every flow. Run the following from the Swift worktree after setting RUST_ROOT to the absolute Rust checkout path.

```sh
kit="$PWD/apps/macos/OmniKit"
bash "$RUST_ROOT/native/test-swift-contract.sh" "$kit"
OMNI_CONTRACT_NATIVE="$RUST_ROOT/native" swift test --package-path "$kit"
xcodebuild -project apps/macos/OmniNative.xcodeproj -scheme OmniNative \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO build
```

Use only disposable offline service state and local CLI doubles for integration tests. Report changed files, verified user journeys, test counts, remaining Core dependencies and any unverified visual states. Stop before any external communication or repository integration.
