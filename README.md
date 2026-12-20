# Omni Native · Omni-Coder Kit

Omni is a local-first macOS app for developers who work with several coding assistants. Discuss a goal with a Lead, review the plan, assign work to Codex, Claude Code or Antigravity CLI and inspect the independent review before delivery.

The [SwiftUI desktop](apps/macos/HANDOFF.md) connects to [Rust Core](native/HANDOFF.md) over a private Unix socket. Core owns the run history, file permissions, budgets and approval decisions. Live runs can send project context to providers and consume quota.

## Try the macOS app

- **Beta testers** can follow the [install and rollback guide](native/beta/README.md). The internal beta uses ad hoc signing.
- **Developers** need Xcode with Swift 6.4, Rust, Python 3.9+ and npm for the pinned TypeScript tools. From the repository root, prepare dependencies and launch the development app.

```sh
bash native/setup.sh
./native/start.sh
```

Press **Shift–Command–N** and choose **Diễn tập** for an offline rehearsal. See the [desktop runbook](native/DESKTOP.md) for the demo project, service state and live submissions. [Phase A](native/PHASE-A.md) lets you create a reviewed local branch in the app with macOS confirmation. Applying changes to the active checkout still requires human confirmation in Terminal.

## Develop Omni

Start with [product direction](native/PRODUCT.md), [architecture](native/ARCHITECTURE.md) and the [IPC contract](native/IPC.md). Check the [Core handoff](native/HANDOFF.md) and [macOS handoff](apps/macos/HANDOFF.md) for current evidence and open issues.

## Legacy Node CLI 3.2.0

Existing CLI users can find npm installation, squad workflows and commands in the [legacy CLI guide](README-CLI.md). The [transition plan](native/PRODUCT.md#legacy-transition) preserves the engineering workflows used by the native product.
