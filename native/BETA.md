# Internal beta package

How the internal beta is built, published and updated, and how feedback is handled. The tester guide that ships in each package is [beta/README.md](beta/README.md).

**Status 2026-12-20.** The internal workflow still uses ad-hoc signing. Developer ID, notarization and Homebrew publication require the release steps below. A new Core needs a reviewed P16 pin rotation before packaging. A scratch-home test on the build Mac does not qualify a second Mac.

## Flow

1. A change lands on `main` under `apps/macos/`, `native/`, `scripts/core-reliability/` or the SDLC template.
2. [`.github/workflows/omni-beta.yml`](../.github/workflows/omni-beta.yml) runs on a GitHub `xcode-27` runner (macOS 27, Xcode 27.2 selected, Rust 1.100.1; free for public repositories). OmniKit needs Swift tools 6.4, which `macos-26` images (Xcode 26) lack. It:
   1. runs `tests/support/beta_checks.py`;
   2. builds with `scripts/beta.sh build DEST --sign - --core-from-source`;
   3. publishes prerelease `beta-<build>` with `omni-beta-<build>.zip`, `update.json` and the commit subjects since the previous beta.
3. Each installed beta checks the repository's releases when it opens, and from **Omni › Kiểm tra cập nhật…**. When it finds a newer build, it offers it. Nothing installs until the tester chooses **Cập nhật và mở lại**.

The repository is public, so the prereleases are public. Anyone with the link can download the beta.

## Build numbers and versions

- **Build.** The commit's committer time in seconds. Later commits on `main` sort later. The builder passes it to Xcode as `CFBundleVersion`, which the app compares with the newest `beta-<build>` tag.
- **Version.** `0.1.0-beta.<commit date>.<commit>`, for people.
- **Clean checkout.** The builder refuses unless:
  - the Core build inputs match the release pin;
  - `apps/macos`, `native/beta` and the builder are committed.

## Core in a package

| Mode | Used by | Core |
| --- | --- | --- |
| default | local builds | The pinned binary. The builder refuses any other hash. It contains build-machine paths, so do not publish it. |
| `--core-from-source` | GitHub builds | Built from the pinned sources with the pinned compiler (`rustc 1.100.1`). Home and Cargo paths are remapped. The builder refuses a binary that still contains the home folder. |

A source-built Core differs from the audited binary only through paths and the linker. The manifest records:
- `core.source` (`pinned-binary` or `pinned-source`);
- `core.unsigned_sha256` (this build);
- `core.release_pin_sha256` (the audited binary).

Changing Core on `main` without rotating the P16 pins stops the workflow at the builder, by design. The source builder rejects a binary containing the original repo, home or Cargo home path.

### TypeScript portability

Run `bash setup.sh` before building. The package carries the compiler and types from the locked npm install. Only Node 24 on the service PATH is required for these suites. Use the standalone Node distribution tested with the sandbox. The tester does not need npm, the source checkout or a global tsc.

Core loads `tools/node_modules` beside its executable. Cargo builds under `native/target/` can use `native/tools/node_modules`. No search starts in the selected project. Both the packager and Core check [the tool digest](src/typescript.sha256). The input is each regular file under `typescript`, `@types` and `undici-types` in bytewise relative-path order, hashed as path bytes, NUL and the raw SHA-256 of the content. Review the locked packages and update the digest together when upgrading. Core stages a fresh verified copy before invoking tsc under the existing sandbox. The test process has no access to this copy.

## What a package holds

| File | Content |
| --- | --- |
| `Omni Beta.app` | Release build of the committed desktop app, bundle `dev.omni.native.beta`. It opens with the project picker instead of the sample preview. |
| `omni-core` | Core, as described above |
| `tools/node_modules` | Locked TypeScript, Node types and undici-types, installed beside each Core for rollback |
| `install.sh` | Installs or updates; checks every file, stops an idle Core and backs up the store first |
| `omni-beta` | Tester commands: start, status, stop, backup, report, rollback, uninstall |
| `README.md` | Tester guide |
| `manifest.json` | Version, build, commit, signature kind, Core hashes and source, release pins, app bundle and executable hash |
| `SHA256SUMS` | Every other file, checked by `install.sh` |

Beside the folder, the builder writes `DEST.zip` and `DEST.update.json`. The workflow uploads the latter as `update.json`. It holds the schema, build, version, commit, archive name and SHA-256, and the Core and app hashes.

### On a tester's Mac

| Item | Location |
| --- | --- |
| App | `~/Applications/Omni Beta.app` (one earlier app kept for rollback) |
| Core | `~/Library/Application Support/OmniNative/Core/<sha256>/omni-core`, mode 0500 |
| Tools and state | `~/Library/Application Support/OmniNative/Beta`: `state`, `cores`, `core-path` (the PATH of the last Terminal start), `update.log`, `update-error`, `downloads/` |
| Backups | `~/Library/Application Support/OmniNative/Backups/<time>-<label>` |
| Data | `~/.omni-native`, the store the app uses when opened from Finder |

The tools need only what ships with macOS: bash 3.2, `plutil`, `sqlite3`, `shasum`, `xattr` and `ditto`. They never delete the store or a backup.

## First install and quarantine

A browser download is quarantined, and macOS refuses to open an unsigned app or Core from it. `install.sh` first verifies every checksum. It then explains that the beta is unsigned and asks the tester to type `yes` before it runs `xattr -dr com.apple.quarantine` on the package folder. Without a terminal to ask, it stops and installs nothing.

Updates downloaded by the app are not quarantined, so they install without that question.

## In-app updates

The app's update code is `OmniUI/Update/` (`BetaUpdater`, `UpdatePrompt`). It runs only in the beta bundle.
1. **Check.** It reads `https://api.github.com/repos/TAV99/omni-coder-kit/releases`. It takes the newest non-draft `beta-<build>` release that has `update.json` and a zip, and accepts asset URLs only under this repository's release downloads. `update.json` must match the tag's build and the zip's name. GitHub allows 60 unauthenticated requests per hour per address; a check uses two.
2. **Prepare.** It downloads into `Beta/downloads/<build>`, compares the zip's SHA-256 with `update.json`, unpacks it and requires one package folder whose manifest has the same build. Then it runs the package's `install.sh --check`. That checks the package and the store owner, and refuses while Core has an active run. Its message is shown to the tester.
3. **Hand over.** It starts `install.sh --after-app-exit <pid> --open`, logging to `Beta/update.log`, and quits. `install.sh`:
   - waits for the app to exit;
   - stops Core and backs up the store;
   - installs, keeping the previous app and Core for `omni-beta rollback`;
   - starts Core with the saved PATH (a first install from Terminal uses that Terminal's PATH);
   - opens the app.
4. **Failure.** If a step fails after the app quit, `install.sh` reopens whichever app is installed and writes `Beta/update-error`. The app shows that message at its next launch and removes the file.

`OMNI_BETA_UPDATE_SOURCE=http://127.0.0.1:PORT` points a beta at a local feed: `releases.json` and the assets. It is used only for local trials.

## Local build

From `native/`, after committing:

```sh
bash scripts/beta.sh build "$PWD/target/beta-$(date +%Y%m%d)" --sign -
```

It prints the update record, file count and checksums. `target/` is ignored by Git. To publish by hand instead of through the workflow, build with `--core-from-source` and upload the zip and the `.update.json` (renamed `update.json`) to a prerelease tagged `beta-<build>`.

### Developer ID and Homebrew release

This is a preparation path. The automatic workflow publishes ad-hoc prereleases. Before switching to Developer ID, stop ad-hoc publication to the same feed. The current updater checks GitHub assets and checksums and does not pin the signing team. Use a trusted release Mac with a Developer ID Application identity and an existing notarytool keychain profile. Never put credentials in the repository.

```sh
dest="$PWD/target/omni-beta-$(git show -s --format=%ct HEAD)"
bash scripts/beta.sh build "$dest" --core-from-source --sign "$DEVELOPER_ID_APPLICATION"
bash scripts/beta.sh notarize "$dest" --keychain-profile "$NOTARY_PROFILE"
```

The second command submits the whole zip to Apple and waits for acceptance. It staples the app and checks the ticket, signatures and Gatekeeper assessment of both executables before sealing. The standalone Core may need network access for its ticket. Signed installs leave quarantine intact and fail on assessment errors. A manually stapled package can use `bash scripts/beta.sh seal "$dest"` with the same checks.

After approval, publish the sealed zip and update record under the matching release tag. Copy `$dest.rb` to `Casks/omni-beta.rb` in the proposed `TAV99/homebrew-tap`. The [template](beta/omni-beta.rb.in) pins the final zip hash and uses the same unprivileged installer, backup and uninstall commands. Test the tap on a clean Apple silicon Mac before announcing `brew install --cask TAV99/tap/omni-beta`. Check the installed TypeScript fixture and live provider preflight there. Quit the app before `brew uninstall --cask omni-beta`. The store and backups remain.

## Feedback

Testers attach the file from `omni-beta report`. It lists:
- the beta version, Core and app hashes;
- the macOS version and architecture;
- whether Core runs, its protocol and active runs, and whether a restart is required;
- the store schema and the backup count.

It contains no paths, project names, prompts or messages. The tester guide asks for steps, a screenshot and CLI versions, and warns against sending secrets or source.

## Checks

```sh
export OMNI_TS_TEST_IMAGE="$(cargo test --release --locked --offline --lib --no-run --message-format=json |
  /usr/bin/python3 -c 'import json,sys; print(next(row["executable"] for row in map(json.loads,sys.stdin) if row.get("executable")))')"
/usr/bin/python3 -I -B tests/support/beta_checks.py
cd ../apps/macos/OmniKit && swift test --filter "BetaUpdaterTests|LaunchStartTests"
```

**Beta checks** use a stand-in Core and app. With `OMNI_TS_TEST_IMAGE` set, they also move the compiled Rust test image into the installed Core folder and run the sandboxed TypeScript fixture with a fresh home. They reject compiler tampering, exercise the Cask template and cover the following cases.
- install, update with a backup and a Core restart on the saved PATH;
- report, rollback and uninstall;
- the app-driven path: `--check` refusing a busy Core, waiting for the app, reopening it, and writing `update-error` after a failure;
- quarantine without a terminal, which installs nothing;
- refusals, builder inputs, path remapping, the update record and `seal`.

**Swift tests:**
- feed selection, rejecting assets outside the repository, and `update.json` validation;
- update checks against a stub server;
- download, checksum, unpack, and `install.sh --check` refusals;
- the update-error hand-off and the launch window choice.

## Trials

**2026-12-23, update from the published version.** Packages built with `--core-from-source` at `32f2a055` (the published 2026-12-19 beta) and `270120fb`. The older one was installed into a scratch home with CLI doubles, and a local feed served the newer one. Its store held a team, a note, two runs (58 events) and a Lead conversation.

| Step | Result |
| --- | --- |
| Update from the app | Pass. The app offered the new build, downloaded it, backed up the store, installed and reopened in about 4 seconds. |
| Data | Pass. The backup matched the old store. After the update every stored value was unchanged, with five new empty tables and one new column. |
| Old work on the new Core | Pass. The old conversation and runs opened, the conversation took another message, and a new run with the old team reached its decision. |
| Core stopped, then the app opened | Pass. The app started Core itself. |
| Rollback | Pass. The previous app and Core came back with data identical to before the update. The newer store was kept in the backups. |

- `open` was a stand-in that kept the app in the scratch home.
- macOS keeps app preferences in the real account whatever `HOME` says. The beta copy was therefore never used to open a project. That part ran in a copy with its own bundle ID.
- Not covered: the published download itself (both packages were local builds), a browser download on a second Mac, and real CLIs.

**2026-12-19, update path.** Ad-hoc builds 100 and 200 of the app, with the pinned Core. Build 100 was installed into a scratch home with Core running, and a local feed served build 200.

| Step | Result |
| --- | --- |
| Check at launch | Pass. Build 100 showed "Có bản Omni Beta mới" with the version and release notes. |
| Cập nhật và mở lại | Pass. The app downloaded the zip and quit. `install.sh` backed up the store, installed build 200 and restarted Core with the saved PATH, then asked to reopen the app (`open` was a stand-in in this trial). |
| Quarantine on the update | None. Only `com.apple.provenance` on the installed app. |
| Manual check on build 200 | Pass. "Bạn đang dùng bản mới nhất". |
| Rollback to build 100 | Pass with the real Core. The newer store was moved to the backups, and Core started on the restored store. |
| First window | Pass. The beta opens on a Mở dự án view and the folder picker, with no sample data. |

**2026-12-19, first package.** An ad-hoc package at `0b21453f` installed into a scratch home.
- Passed: an offline rehearsal on the installed Core, the app showing it, reinstall with backup, report, uninstall, and seal and unzip.

**Not covered**
- The GitHub workflow on a runner.
- A source-built Core from the runner (a local source build passed the path check).
- A browser download on a second Mac.
- A run with real CLIs.

## Known limits

- **Core does not start at login.** The app starts it when it opens, updates restart it, and `omni-beta start` still works from Terminal.
- **TypeScript** needs Node 24 on PATH and a package built after the portability change.
- **arm64 only**, as for the release pair.
- **Rollback is reoffered.** After `omni-beta rollback`, the app offers the newer build again at launch.
- **No progress window.** The update shows no download progress.
- **Saved split state.** A Mac that saved the overflowing Discovery split state with an earlier test build keeps it (see [the desktop handoff](../apps/macos/HANDOFF.md#discovery-page-squeezed-the-sidebar--2026-12-19)). The beta bundle ID is new, so a fresh install starts clean.
