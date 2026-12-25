# macOS Core release rehearsal

These CLI checks run offline in a dedicated checkout. They never take an application database as input. Review the two generated `report.json` files before sharing. See [offline soak and diagnostics](SUPPORT.md) for the separate workload and incident report. The [current results](P16.md) apply to a Rust candidate. Distribution remains blocked.

## Supported pair

| Role | Reviewed source and evidence | Platform | Protocol | SQLite |
| --- | --- | --- | --- | --- |
| Prior | `6fb16a0e` and its two [candidate runs](../scripts/core-reliability/CANDIDATE.md#previous-candidate--cd5684de--2026-12-23), executable `cd5684de…` built from `08f1052e` | macOS arm64 | v1 | v3 |
| Candidate | `f513d2bb` and the two [candidate runs](../scripts/core-reliability/CANDIDATE.md), executable `5493c6b2…` built from `ef346ee9` | macOS arm64 | v1 | v3 |
| Migration fixture | [Synthetic pre-memory store](tests/fixtures/v2.sql) | macOS arm64 | n/a | v2 → v3 |

Both executables identify as 0.1.0. Distinguish them by full SHA-256. The verifier reads matching hashes from two reports at each pinned Git revision: `candidate-1/2.json` at both pins, as named in `EVIDENCE`. Both must report no findings, and each must match the audit runner at its own pin. The pair rotated twice on 2026-12-19: first to candidate `25071f4` (`62985616…`), then to `eca429c` for the extended credential screening, with prior `c9cf945` (`0a751c29…`, [fixed runs](../scripts/core-reliability/FIX.md)). On 2026-12-23 it rotated to `6fb16a0e` for Phase A delivery, the Phase C MCP gateway, D2, B1a, K1 and the security review fixes, and `eca429c` became the prior. On 2026-12-25 it rotated to `f513d2bb` for live chat replies, chat or team, and hidden credential blocks, and `6fb16a0e` became the prior. A rotation to `9d689439` (`e67b7558…`) was prepared on 2026-12-20 but never committed or shipped. The earlier pair was `1237abe` → `c9cf945`. It checks the candidate source, lockfiles, build profiles, embedded workflow and offline fixture inputs against that revision. The build input identifier hashes Git tree entries. Compiler and dependency versions in the report describe the verification host. For a new pair, review the new source and offline evidence first, then update the pins and manifest expectations together. A different compiler or build path can yield a different executable. Do not substitute an unreviewed hash.

## Qualified provider CLIs

Live qualification is recorded separately from the Core pair above. The trial ran on `62985616…`, before the current prior. The pinned `5493c6b2…` adds extended credential screening, Phase A delivery with isolated editing by default, the Phase C MCP gateway, control lanes, autonomy profiles, project reads for the Lead, the security review fixes, live chat replies, and chat or team. It has not been requalified live. These CLI versions do not change the release pins.

| Role | CLI version | Model | Core build | Result |
| --- | --- | --- | --- | --- |
| Lead | `codex-cli 0.171.0` | Account default | I5B `62985616…` (manifest `6ce93fef…`) | Pass, [I5B trial 3](plans/workers/I5B-scope.md#trial-3-result--2026-12-19--passed), 2026-12-19 |
| Reviewer | `codex-cli 0.171.0` | Account default | Same | Pass, review approved with no findings |
| Editor (W5, isolated workspace) | `2.1.353 (Claude Code)` | Account default | Same | Pass, 3 of 4 W5 calls |
| Editor (W5, isolated workspace) | `1.6.1` (agy) | Account default | Same | Pass, 3 of 4 W5 calls |

**Scope of the qualification:**
- The trial used one Mac (macOS 26.6.2 arm64), the accounts `codex-main`, `claude-main` and `agy-main`, a run budget of 10 calls with zero automatic retries, and a synthetic two-file project.
- No named model is qualified, because the CLIs reported none.

**Not qualified:**
- `2.1.347 (Claude Code)` failed its first W5 call with `provider_error` in [I5B trials 1 and 2](plans/workers/I5B-scope.md#trial-1-result--2026-12-19).
- Earlier [P15C](P15C.md#live-cli-evidence) passes with Claude Code 2.1.347 and Codex 0.171.0 predate W5 and the current Core. They do not carry over.
- API routes, fallback routes, Codex as an editor, W7 private storage and quota or sign-in recovery were out of scope.

**Pin discipline:**
- An approved CLI can update itself between runs. On 2026-12-19, Claude Code moved from 2.1.347 to 2.1.353 between trials.
- Re-probe `--version` immediately before each live run and pin the exact output in `worker_tools.versions`.
- Treat a change as a stop until it has been requalified.

## Verify and stage

Use a trusted, isolated checkout with the pinned commits available locally. Use Apple Command Line Tools, the system Python 3, Rust, Node and already installed locked TypeScript dependencies. Prepare the offline Cargo cache separately. Run from `native/`. Set `OLD_CORE` to the absolute path of a verified private **copy** of the prior executable. Keep the original installation and any service used by desktop tests untouched.

```sh
set -eu
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="$PWD/target"
umask 077
cargo build --locked --offline --release
candidate="$PWD/target/release/omni-core"
shasum -a 256 "${OLD_CORE:?set OLD_CORE to the verified prior copy}" "$candidate"
scratch=$(mktemp -d /private/tmp/omni-release.XXXXXXXX)
bash scripts/release-check.sh "$candidate" "$scratch/candidate"
bash scripts/restore-drill.sh "$OLD_CORE" "$candidate" "$scratch/drill"
```

Use absolute paths and fresh destinations under a private parent. Both commands reject existing destinations and symlinks. Do not use a service directory. A nonzero exit or absent report means the check is incomplete. For a retry, use fresh scratch. Inspect and remove only your own scratch directory after preserving any required private diagnostics. Never start a live run from these scripts.

- The verifier stages an owner-executable copy at `$scratch/candidate/omni-core`. Its service checks use identical bytes in a shorter, private temporary path for Unix socket compatibility. It checks PID, executable identity, socket ownership, service directory permissions and CLI routing. There is no automatic installation or replacement.
- The release gate runs all twelve P15 cases. The smoke test samples daemon RSS at health, under four projects and before stop. Its reported peak is the highest sample. Timeouts fail the gate. Logged double PIDs and leftover service sockets must be absent. Child processes from unrelated applications are never signalled.
- The drill stores a synthetic backup and failed migration database under `$scratch/drill/private`. The project directories are temporary. These databases are for local diagnosis only. No signing, notarization or publication operation is included.

## Installation and rollback procedure

1. Keep reviewed executables side by side in private versioned directories, for example `~/Library/Application Support/OmniNative/Core/<sha256>/omni-core`. Record each full path and hash and verify the desktop points to the intended executable. This packaging layout is proposed. Client discovery, signatures and notarization require independent operator verification.
2. Before a real upgrade, identify the intended service and state directory through configured paths, PID and health. The default is `~/.omni-native`, overridable by `OMNI_NATIVE_HOME`. Let active work settle, stop the correct writer cleanly, and verify socket removal. Preserve the prior binary and use a SQLite backup API. Never take just the main file from a running WAL store. Check integrity and foreign keys. Protect local settings, pinned tools and project files separately. Do not put provider credentials in a support bundle.
3. Start the candidate against a fresh restored copy in a private directory. Verify history, presets, project identities, note isolation, conversations, candidate decisions and local receipts. Keep the prior state frozen until acceptance. If the health handshake reports `restart_required`, resolve the storage issue before any new run.
4. On a failed upgrade, stop only the candidate. Preserve the failed state and a separate consistent backup of any newer work. Restore the untouched prior backup into a fresh private directory and start its matching binary. Do not let an older writer open migrated state. Reconcile post-upgrade work separately with a compatible version. Never overwrite the original journal.
5. Repeat the matching Swift contract and application checks before switching the desktop. Signing, notarization, migration on customer data and distribution each require an explicit operator decision.

The [internal beta package](BETA.md) applies this procedure on testers' Macs: a versioned Core folder, a verified store backup before each update, and one rollback to the previous app and Core.

## Local verification

```sh
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline --test release p16_release -- --include-ignored --test-threads=1
OLD_CORE="$OLD_CORE" cargo test --locked --offline --test release p16_restore -- --include-ignored --test-threads=1
cargo test --locked --offline --release --test privacy
OLD_CORE="$OLD_CORE" cargo test --locked --offline --release --all-features --no-fail-fast \
  -- --include-ignored --skip local_version_report --skip developer_sandbox --test-threads=2
```

The two-binary drill requires `OLD_CORE`. Run it with the scoped filter above. Keep the separate installed-provider version probe opt-in. `developer_sandbox` runs only through `dev-sandbox.sh`. For known limits and support data handling, see the [privacy review](SECURITY-PRIVACY.md).
