# Omni internal beta

Thank you for trying Omni before release. This beta is for internal use only. Please do not share the package outside the team.

## Before you start

- **Mac.** Apple silicon (M1 or later) with a recent macOS. Intel Macs are not supported.
- **AI CLIs.** At least one of Codex CLI, Claude Code or Antigravity (`agy`), installed and signed in. Omni runs them with your own accounts and quota. Omni does not cap the number of CLI calls in a run, so a run that keeps failing can use a lot of quota. Watch the first runs, and cancel a run that loops.
- **Your data stays local.** Omni keeps runs and conversations in `~/.omni-native` on your Mac, in plain SQLite. Prompts and selected source go to the AI CLIs you choose, under those providers' terms.
- **Use a project you can restore**, such as a Git repository with no uncommitted work. Omni asks before it writes accepted changes, but this is a beta.

## Install

1. Unzip the package. Open Terminal in the unzipped folder.
2. Run:

   ```sh
   ./install.sh
   ```

   The script checks every file in the package, installs the app to `~/Applications/Omni Beta.app`, and installs Core and the `omni-beta` tool under `~/Library/Application Support/OmniNative`.
3. If you already used another Omni build on this Mac, the script stops and explains. Rerun it with `--adopt-existing-store` to let this beta use that data. It takes a verified backup first.

If macOS says the app or `omni-core` cannot be opened because the developer cannot be verified, stop and tell the beta owner. A properly signed package does not show that message.

## Start Omni

Core is a small background service the app talks to. Start it from Terminal, so it can find your AI CLIs on PATH:

```sh
"$HOME/Library/Application Support/OmniNative/Beta/omni-beta" start
```

This starts Core and opens Omni Beta. Tip: add an alias to your shell profile:

```sh
alias omni-beta='"$HOME/Library/Application Support/OmniNative/Beta/omni-beta"'
```

**Open your project.** The first window Omni shows is a sample preview, labelled "dữ liệu mẫu". Its runs are not real. Choose **File › Mở dự án…** (⌘O; the menu reads **Tệp** on a Vietnamese macOS) and pick your project folder. That opens a window connected to Core, where you create real runs.

Closing the window leaves Core running. After a restart of your Mac, run `omni-beta start` again. If the app says it cannot connect to Core, run `omni-beta start`.

| Command | What it does |
| --- | --- |
| `omni-beta start` | Start Core and open the app. `--no-open` starts Core only. |
| `omni-beta status` | Show the installed version and whether Core is running. |
| `omni-beta stop` | Stop Core. Refuses while a run is active. |
| `omni-beta backup` | Copy your Omni data into the backups folder. |
| `omni-beta report` | Write a small diagnostics file to attach to feedback. |
| `omni-beta rollback` | Return to the previous beta and the data from before the last update. |
| `omni-beta uninstall` | Remove the app and Core. Keeps your data and backups. |

## Update

When a new package arrives, quit Omni Beta, finish or cancel active runs, unzip the new package and run its `./install.sh`. The script stops Core, backs up your data to `~/Library/Application Support/OmniNative/Backups`, then installs the new version. Start it again with `omni-beta start`.

If the new version misbehaves, run `omni-beta rollback`. It reinstalls the previous version and restores the data from just before the update. Work done in the newer version is kept aside in the backups folder, not merged back.

## Send feedback

Send feedback through the channel the beta owner gave you. A good report has:

1. **What you did**, step by step, and what you expected.
2. **What happened instead.** A screenshot of the window helps.
3. **The diagnostics file** from `omni-beta report`. It holds only versions, counts and settings such as the macOS version. It has no paths, project names, prompts, messages or code.
4. **Which CLIs you used and their versions**, for example from `codex --version`, `claude --version` and `agy --version`.

Never send API keys, passwords, tokens or private source code. Crop screenshots that show them.

## Remove the beta

```sh
omni-beta uninstall
```

This removes the app and Core. Your data in `~/.omni-native` and the backups stay until you delete them yourself.

## Known limits

- Keyboard-only navigation and VoiceOver are not finished yet.
- The app opens with a sample preview. Real work starts from **File › Mở dự án…** (⌘O).
- Updates are manual: there is no automatic updater.
