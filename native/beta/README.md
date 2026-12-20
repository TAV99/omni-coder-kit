# Omni internal beta

Thank you for trying Omni before release. This beta is for internal testers. Packages are published as prereleases on the project's GitHub page, and the app updates itself from there.

## Before you start

- **Mac.** Apple silicon (M1 or later) with a recent macOS. Intel Macs are not supported.
- **JavaScript and TypeScript tests.** Use standalone Node 24 on your Terminal PATH. This package includes the TypeScript compiler and Node types.
- **AI CLIs.** At least one of Codex CLI, Claude Code or Antigravity (`agy`), installed and signed in. Omni runs them with your own accounts and quota. For coordinated runs, set model call and automatic retry limits in the execution policy before planning. Planning counts toward the call limit. A version check does not verify sign-in or remaining quota. Watch the first runs, and cancel a run that loops.
- **Your data stays local.** Omni keeps runs and conversations in `~/.omni-native` on your Mac, in plain SQLite. Prompts and selected source go to the AI CLIs you choose, under those providers' terms.
- **Use a project you can restore**, such as a Git repository with no uncommitted work. Omni asks before it writes accepted changes, but this is a beta.

## Check isolated editors

When using worker tools, choose **Kiểm tra phiên bản** before selecting CLI versions. The desktop blocks Claude Code 2.1.347 for isolated editing after two failed trials. Update Claude Code, check again and select the new version. Version 2.1.353 passed the same trial. Existing saved versions stay visible until you change them.

## Install

You install once by hand. Later versions arrive through the app (see [Update](#update)).

1. Download `omni-beta-<build>.zip` from the newest **Omni Beta** prerelease on the link the beta owner gave you. Unzip it and open Terminal in the unzipped folder.
2. Run:

   ```sh
   bash install.sh
   ```

   The script checks every file in the package against its checksums. It installs the app to `~/Applications/Omni Beta.app`, and Core and the `omni-beta` tool under `~/Library/Application Support/OmniNative`. Then it starts Core with this Terminal's PATH and opens Omni Beta.
3. **macOS quarantine.** Developer ID packages preserve quarantine and require Gatekeeper approval. For an ad-hoc package, macOS may block the download. The script explains this and asks you to type `yes` before it removes the quarantine from the package folder. Answer `yes` only for a package you downloaded from the link the beta owner gave you.
4. If you already used another Omni build on this Mac, the script stops and explains. Rerun it with `--adopt-existing-store` to let this beta use that data. It takes a verified backup first.

## Start Omni

Core is a small background service the app talks to. The installer starts it the first time. After a restart of your Mac, start it from Terminal, so it can find your AI CLIs on PATH:

```sh
"$HOME/Library/Application Support/OmniNative/Beta/omni-beta" start
```

This starts Core and opens Omni Beta. Tip: add an alias to your shell profile:

```sh
alias omni-beta='"$HOME/Library/Application Support/OmniNative/Beta/omni-beta"'
```

**Open your project.** Omni opens with a folder picker. Choose your project folder to open a window connected to Core, where you create runs. If you cancel, click **Mở dự án…** in the window, or use **File › Mở dự án…** (⌘O; the menu reads **Tệp** on a Vietnamese macOS).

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

Omni Beta checks for a newer beta each time it opens. Check any time with **Omni › Kiểm tra cập nhật…**. Omni installs nothing until you choose **Cập nhật và mở lại**. Then it:
1. downloads the package and checks its checksum;
2. asks the new package whether it can install now (it refuses while a run is active; finish or cancel it first);
3. quits, stops Core, backs up your data to `~/Library/Application Support/OmniNative/Backups` and installs the new version;
4. starts Core again with the PATH from your last `omni-beta start`, and reopens Omni Beta.

If an update cannot finish, Omni reopens the version you had and tells you why. Details are in `~/Library/Application Support/OmniNative/Beta/update.log`. You can also update by hand: run `bash install.sh` from a newer package.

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
- Core starts from Terminal (`omni-beta start`), including after a restart of your Mac. Updates restart it for you.
- Runs that check TypeScript tests cannot find the bundled TypeScript compiler on testers' Macs. Use Rust projects, or runs without TypeScript tests, for now.
- After `omni-beta rollback`, the app offers the newer version again at its next launch. Choose **Để sau** to stay on the older one.
