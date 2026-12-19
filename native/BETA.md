# Internal beta package

How to build, sign, hand out and update the internal beta, and how to handle feedback. The tester guide that ships in each package is [beta/README.md](beta/README.md).

**Status 2026-12-19.** The package and tester tools were exercised end to end with an ad-hoc signature (see [Trial](#trial-on-2026-12-19)). No Developer ID signature, notarization or tester Mac has been tried yet. Hand out only Developer ID signed and notarized packages. On another Mac, Gatekeeper blocks an unsigned or ad-hoc package, and testers should not be asked to bypass it.

## What a package holds

`scripts/beta.sh build DEST` writes the folder `DEST` and, for unsigned or ad-hoc builds, `DEST.zip`.

| File | Content |
| --- | --- |
| `Omni Beta.app` | Release build of the committed desktop app, bundle `dev.omni.native.beta` |
| `omni-core` | The pinned release Core. The builder refuses any build whose unsigned hash differs from the [release pin](RELEASE.md) evidence. |
| `install.sh` | Installs or updates; checks every file, stops an idle Core and backs up the store first |
| `omni-beta` | Tester commands: start, status, stop, backup, report, rollback, uninstall |
| `README.md` | Tester guide |
| `manifest.json` | Version, commit, signature kind, Core hashes (signed and unsigned), release pins, app bundle and executable hash |
| `SHA256SUMS` | Every other file, checked by `install.sh` |

The version is `0.1.0-beta.YYYYMMDD.<commit>`. The builder requires a clean checkout: the release inputs must match the Core pin, and `apps/macos`, `native/beta` and the builder itself must be committed.

### On a tester's Mac

| Item | Location |
| --- | --- |
| App | `~/Applications/Omni Beta.app` (one earlier app kept for rollback) |
| Core | `~/Library/Application Support/OmniNative/Core/<sha256>/omni-core`, mode 0500 |
| Tools and state | `~/Library/Application Support/OmniNative/Beta` |
| Backups | `~/Library/Application Support/OmniNative/Backups/<time>-<label>` |
| Data | `~/.omni-native`, the store the app uses when opened from Finder |

The tools need only what ships with macOS: bash 3.2, `plutil`, `sqlite3`, `shasum` and `ditto`. They never delete the store or a backup. If `~/.omni-native` already holds a store the beta did not create, `install.sh` stops until the tester passes `--adopt-existing-store`, and then backs it up first.

## Build

From `native/`, on the build Mac, after committing:

```sh
bash scripts/beta.sh build "$PWD/target/beta-$(date +%Y%m%d)"
```

The builder:
1. checks the release inputs against the pin;
2. reuses or rebuilds `target/release/omni-core`, then verifies it against the pin evidence;
3. builds the app with Xcode into `target/beta-desktop`;
4. assembles the folder and writes the manifest and checksums.

It prints the version, hashes and file count. `target/` is ignored by Git, so record those values with the handout.

## Sign and notarize

Signing changes the binaries, so the manifest records both the signed Core hash and the unsigned hash that matches the pin. Notarization needs the owner's Apple Developer account. Store its credentials once with `xcrun notarytool store-credentials PROFILE --apple-id APPLE_ID --team-id TEAM_ID`.

```sh
pkg="$PWD/target/beta-$(date +%Y%m%d)"
bash scripts/beta.sh build "$pkg" --sign "Developer ID Application"
ditto -c -k --keepParent "$pkg" "$pkg-notary.zip"
xcrun notarytool submit "$pkg-notary.zip" --keychain-profile PROFILE --wait
xcrun stapler staple "$pkg/Omni Beta.app"
bash scripts/beta.sh seal "$pkg"
```

- **Signing.** `--sign` signs Core and the app with the hardened runtime and a secure timestamp. Core gets the identifier `dev.omni.native.beta.core`.
- **Stapling.** `stapler` can attach a ticket to the app only. Gatekeeper looks up Core's ticket online.
- **Sealing.** `seal` checks that neither executable changed, refreshes `SHA256SUMS` after stapling and writes `DEST.zip`.
- **Local checks.** `--sign -` signs ad hoc with the hardened runtime. It is useful to check the runtime locally, but it is not for handout.

## Hand out

- Share `DEST.zip` and its SHA-256 through the internal channel, with the version and the feedback channel.
- Tell testers to read the bundled `README.md` first.
- Keep the package folder and zip until the next version ships, so you can reproduce reports.

## Feedback

Testers attach the file from `omni-beta report`. It lists the beta version, Core and app hashes, macOS version, architecture, whether Core runs, its protocol, active runs, whether a restart is required, the store schema and the backup count. It contains no paths, project names, prompts or messages. The tester guide asks for steps, a screenshot and CLI versions, and warns against sending secrets or source.

## Update

1. Build a new package from a newer commit.
2. If Core changed, rotate the P16 release pair first (audit, release check, rollback drill, soak, desktop flows). The builder refuses a Core that does not match the pin.
3. Testers quit the app, finish active runs and run the new `install.sh`. It stops Core, backs up the store and keeps the previous app and Core for one rollback.
4. `omni-beta rollback` stops Core and moves the newer store into the backups folder. It restores the pre-update backup and reinstalls the previous app and Core. Work done in the newer version is not merged back.

## Checks

```sh
/usr/bin/python3 -I -B tests/support/beta_checks.py
```

The checks build packages with a stand-in Core and app. They cover:
- install, start, status and update with a backup;
- report, rollback and uninstall in a temporary home;
- refusal of a changed package, a foreign store without `--adopt-existing-store`, and an update or stop with an active run;
- builder input checks;
- `seal` refusing changed binaries.

## Trial on 2026-12-19

**Setup.** Uncommitted tools at `0b21453f`, so the build ran its steps directly instead of through the clean-checkout gate. Signed ad hoc with the hardened runtime. Core `f6736cff…`, unsigned `22d4effe…` (the pin). App executable `1e9012c9…`. Ten files. Installed into a scratch home, not a real one.

| Step | Result |
| --- | --- |
| Install | Pass. Package checked, Core installed mode 0500, app and tools installed. |
| Start and rehearsal | Pass. The signed Core started, and an offline rehearsal reached `awaiting_human`. |
| App on run #1 | Pass. The beta app connected to the installed Core and showed the rehearsal in Vietnamese. |
| App opened like Finder | **Finding.** With no launch variables the first window is the sample preview ("Atlas Store · dữ liệu mẫu"). **Tệp › Mở dự án…** opens the folder picker. The tester guide explains this. |
| Reinstall while Core ran | Pass. Core stopped. The store backup passed the integrity check, with schema 3 and one run, and the run was still there after restart. |
| Report | Pass. No path appeared. |
| Rollback without an earlier version | Refused, as designed. |
| Uninstall | Pass. App, Core and tools removed; store and backup kept. |
| Seal and unzip | Pass. Checksums and both signatures verified after `ditto` extraction. |

**Not covered**
- Developer ID signing, notarization and stapling.
- A second Mac and Gatekeeper on a downloaded zip.
- Rollback between two real versions (covered only with the stand-in Core).
- A run with real CLIs.

## Known limits

- **Sample window first.** The app opens with sample data; real work starts from **Mở dự án…**. A beta-specific launch that opens the project picker directly would remove this confusion.
- **Core starts from Terminal.** Testers start Core from Terminal (`omni-beta start`), so Core inherits the PATH to their CLIs. Core does not start at login, and there is no LaunchAgent.
- **Manual updates.** There is no automatic updater.
- **arm64 only**, as for the release pair.
- **Saved split state.** A Mac that saved the overflowing Discovery split state with an earlier test build keeps it (see [the desktop handoff](../apps/macos/HANDOFF.md#discovery-page-squeezed-the-sidebar--2026-12-19)). The beta bundle ID is new, so a fresh install starts clean.
