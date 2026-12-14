# macOS desktop connection

The app and the Rust service may live in different worktrees. Run these commands in the Rust repository root. The example path matches the design checkout used for P0. Substitute the OmniKit package directory if it moves.

## Offline P0 check

```sh
export PATH="$HOME/.cargo/bin:$PATH"
kit="$PWD/.claude/worktrees/omni-native-macos-design-9f0893/apps/macos/OmniKit"
bash native/test-swift-contract.sh "$kit"
```

This builds the Rust binary, starts temporary services with private storage and runs the Swift contract and window model tests. Local CLI doubles simulate quota failure and reviewer feedback. Node runs the real example suite. The tests do not require logins, model requests or a running GUI.

## Launch a window

Use a separate directory for the example to keep existing presets and sessions untouched. The command starts a local daemon. Creating a real run later sends the goal, granted inputs and handoffs to the configured CLIs. The rehearsal selection uses no provider or project files.

```sh
cargo build --manifest-path native/Cargo.toml --release --locked
core="$PWD/native/target/release/omni-core"
demo=$(mktemp -d /private/tmp/omni-ui.XXXXXXXX)
export OMNI_NATIVE_HOME="$demo/state"
cp -R native/examples/coordinate/project "$demo/project"
"$core" up
"$core" save Checkout native/examples/coordinate/recovery-team.json
OMNI_NATIVE_PROJECT="$demo/project" OMNI_NATIVE_PRESET=Checkout \
  OMNI_NATIVE_MODE=coordinate OMNI_NATIVE_TEST=tests/checkout.test.ts \
  swift run --package-path "$kit" OmniNativeDev
```

Open New Run with Shift-Command-N. Select local rehearsal for an offline pass. Select real only to use the configured subscription CLIs. The Lead prepares the plan before approval. The independent reviewer and workers use the frozen team. The example goal is in [goal.txt](examples/coordinate/goal.txt).

| Setting | Meaning |
| --- | --- |
| OMNI_NATIVE_HOME | Same private directory for app and Core. Defaults to ~/.omni-native. |
| OMNI_NATIVE_PROJECT, OMNI_NATIVE_PRESET | Absolute existing directory and name of a saved CLI preset. |
| OMNI_NATIVE_MODE | live by default for text proposals, develop for independent edits, coordinate for a dependency graph. |
| OMNI_NATIVE_TEST | Required project-relative test for develop or coordinate. Omit for live. |
| OMNI_NATIVE_MANUAL_RECOVERY | Set to 1 to choose eligible workers manually for new coordinated runs. |
| OMNI_NATIVE_RUN_ID | Attach to the indicated run using its stored project and team. Takes precedence over project settings. |

The Xcode app uses the same environment variables. Without a project or run ID the existing preview remains active. A failed Rust connection never falls back to sample data. The P0 window shows one run at a time. Reopen a run from the same shell with the correct numeric ID.

```sh
"$core" history
OMNI_NATIVE_RUN_ID=1 swift run --package-path "$kit" OmniNativeDev
```

Closing a window leaves service work intact. Use `"$core" cancel ID` to cancel an unwanted active run. Stop an idle example daemon with `"$core" stop`. A daemon restart marks unfinished work interrupted. Never replace an existing user's service while it is active.

Candidate acceptance unlocks export. File changes require a separate human decision using `omni-core integrate ID` on a terminal. The app cannot initiate it. See the [IPC contract](IPC.md) and [remaining UI work](SWIFTUI-REQUIREMENTS.md).
