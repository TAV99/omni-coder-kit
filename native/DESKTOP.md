# macOS desktop connection

## One-command launch

From the integrated checkout on macOS, run `./native/start.sh`. The launcher builds both Release targets locally, starts or reuses the development Core and opens a new OmniNative window. It requires Xcode, Rust with the locked dependencies cached and Python 3.9+. Opening the window does not submit a goal.

The launcher keeps the service in `~/.omni-native-dev/state` and a small JavaScript project in `~/.omni-native-dev/Demo`. It ignores inherited Core home and run selections. Missing demo files and a missing Demo preset are created on startup. Existing files, team edits and history persist across launches.

Press Shift-Command-N and choose **Diễn tập** for an offline rehearsal. For a live trial with Node and signed-in Codex and Claude CLIs on PATH, select **Điều phối**, choose **Demo** and enter `test.js`. The test initially fails by design. Try the goal “Make a.js export 1 and b.js export 2 so their sum equals 3.” Submitting a live goal sends data to the configured providers and can consume quota. Review the plan before approving it.

| Command | Effect |
| --- | --- |
| `./native/start.sh --check` | Build and prepare the development Core and demo without opening a window. Leave the service running. |
| `./native/start.sh --status` | Check the development daemon and show its PID and active run count. |
| `./native/start.sh --stop` | Ask the idle development daemon to shut down. Existing windows will disconnect. |

Closing the window leaves Core running. Before switching Core builds, finish active work and stop the development daemon from the original checkout. To test the launcher against an isolated home after building, run `/usr/bin/python3 -I -B native/tests/support/launcher_checks.py`.

## Separate checkouts

The app and the Rust service may live in different worktrees. Run these commands in the Rust repository root. Choose the desktop branch under review and check its working tree before running the tests.

## Offline contract check

```sh
export PATH="$HOME/.cargo/bin:$PATH"
branch=agy/lead-execution-ui
desktop=$(git worktree list --porcelain | awk -v b="$branch" '/^worktree / {p=substr($0,10)} $0=="branch refs/heads/" b {print p}')
test -n "$desktop" || exit 1
kit="$desktop/apps/macos/OmniKit"
git -C "$kit" status --short --branch
CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh "$kit"
```

Install the pinned TypeScript tools using `bash setup.sh` from `native/` before the offline run. The script runs the Rust release delivery case and then Swift Testing over isolated services. It requires the ten [P15 scenario files](tests/scenarios/), Xcode tools including Python 3.9+ and a recent Node. No login, model prompt or GUI is needed.

The runner schedules `RustQuotaTests` separately to protect its four-second reset window. It runs the remaining contracts against the same build and validates SwiftPM xUnit results from both invocations across modules. An empty XCTest report alongside valid Swift Testing reports is acceptable. Zero matching tests, missing required groups, skipped tests or missing scenario names fail the run. Test the checker separately with `/usr/bin/python3 -B native/tests/support/test_swift_contract.py` from the repository root.

### Lead contract coverage

By default the runner checks each Lead suite supplied by the desktop package. Keep the filename identical to the top-level suite name under `Tests/<module>/`. Older kits can run the historical cases with missing Lead files. A zero count never proves coverage.

| Module | Through Lead P2 | Added in Lead P3 | Added in Lead P4 |
| --- | --- | --- | --- |
| OmniCoreTests | `RustRetryPolicyTests`, `RustExecutionTests`, `RustDiscoveryTests` | `RustDesignReviewTests` | `RustThreadTests`, `RustWorkerDialogueTests` |
| OmniUITests | `RustDiscoveryWindowTests` | `RustTeamWindowTests` | `RustContinuityWindowTests` |

Use `--require-p2` for the four [P2 suites](plans/lead/P2-discovery.md), `--require-p3` for all six [P3 suites](plans/lead/P3-design-team.md) or `--require-p4` for all nine [P4 suites](plans/lead/P4-continuity.md). All three modes enforce their requirements even when a source file is absent. Each fully qualified suite must report at least one passing case. A nested suite or the same name under another module cannot satisfy that check. Review individual cases against the plan as well.

```sh
CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh --require-p4 "$kit"
```

### Delivery fixture

The runner creates a private directory, restores the original source after P15A and reopens the service. It verifies the daemon identity and the selected receipt before Swift starts and checks them again after Swift returns. All paths below expire when the script exits.

| Variable | Use in the OmniKit test target |
| --- | --- |
| `OMNI_CONTRACT_NATIVE` | Temporary view of `tests/`, `examples/` and the release binary at the path expected by existing Swift tests, `target/debug/omni-core`. The original build directories are unchanged. |
| `OMNI_CONTRACT_DELIVERY` | Private fixture root. Connect to `state/` with RustCoreClient. Run 1 has a reviewed three-file candidate and one synthetic draft receipt. The file for the stale-base test is `project/src/index.ts`. |
| `OMNI_CONTRACT_DELIVERY_PID` | Compare with the connected service PID. The runner owns the service lifetime. |

Use the runner from the current Rust checkout. A standalone `swift test` with only the old environment variable cannot provide the delivery service. Never open the SQLite file, create a second daemon for that fixture or run a remote Git command. See [how to repeat the comparison](plans/P15B-contract-integration.md#repeat-the-comparison).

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
