# P16 · Production Readiness Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. The [offline Rust checks](../P16.md) are implemented on the reliability branch. Desktop and distribution acceptance remain open.

**Goal** — Produce a verifiable macOS release candidate with tested installation, migration, diagnostics and rollback procedures.

**Architecture** — Build from locked inputs, stage artifacts in a fresh directory and verify them against isolated state. Treat distribution credentials, signing, notarization and publication as distinct operator actions.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires combined [P15A, P15B and P15C evidence](P15-e2e-testing.md), [P14 migration fixtures](P14-memory-context.md) and the corresponding macOS client artifact. A Rust-only build can pass its own gate while the combined release stays blocked. Scope covers macOS only. No automatic publication, paid prompts or real customer data.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

I install a new Core next to the old one, verify the desktop can connect and upgrade a copy of my history. If checks fail I can restore the previous binary and compatible state without sacrificing the original data. I can provide a diagnostic report without sharing prompts or source.

## Rust Core and release artifacts

Create `scripts/release-check.sh`, `scripts/restore-drill.sh`, `tests/release.rs` and `RELEASE.md`. Use `Cargo.toml`, `Cargo.lock`, `tools/package-lock.json`, embedded workflow files and build profiles as release inputs. Run `setup.sh` only in an isolated build checkout when dependencies must be fetched. Separate dependency preparation from offline verification.

The proposed verifier accepts an explicit candidate path and a fresh scratch directory. Reject a dirty candidate source tree, symlinked destination, existing artifact, wrong target or unknown provenance. Record source revision, target architecture, toolchain versions, binary SHA-256, supported protocol, observed schema, test counts and verification state. Use a bounded allowlist for reports. Exclude absolute home paths, environment, raw SQLite contents, secrets, chat, prompts and file bodies.

## Database migration and rollback

P16 rehearses the actual supported migrations. It introduces no new schema. Stop the disposable old writer cleanly after all jobs settle. Take a consistent SQLite backup using a backup API with the service stopped. Include other required private state in a separately protected backup. Never copy just the database file from a running WAL installation.

1. Record the prior binary checksum, schema and synthetic record counts. Verify the backup with `PRAGMA integrity_check` and `PRAGMA foreign_key_check`.
2. Start the candidate in a fresh home containing a copy. Verify migration, reconnect, old run history, preset resolution, note isolation, conversation and candidate evidence.
3. Simulate a failed candidate startup. Stop only the test service, preserve the failed copy for local diagnosis and restore the old backup into another empty private directory.
4. Start the matching old binary against the restored copy. Compare pre-upgrade counts, selected digests and history. Never open upgraded state for writing with an older binary. Document how to retain post-upgrade work separately before a real rollback.

## IPC and CLI verification

Use existing `health`, `snapshot`, `conversation`, `history`, `ship` and `stop`. No release, signing, backup or publishing method is exposed over IPC. The following proposed scripts are terminal-only. Run in a clean release checkout with `OLD_CORE` set to the prior verified executable.

```sh
cargo build --locked --release
scratch=$(mktemp -d /private/tmp/omni-release.XXXXXXXX)
bash scripts/release-check.sh "$PWD/target/release/omni-core" "$scratch/candidate"
bash scripts/restore-drill.sh "${OLD_CORE:?Set the prior binary}" "$PWD/target/release/omni-core" "$scratch/drill"
```

Example minimal status excerpt from a local release report

```json
{"protocol":1,"schema":3,"core_checks":"passed","restore_drill":"passed","desktop_checks":"missing","signing":"unverified","distribution_ready":false,"blockers":["desktop_checks","signing"]}
```

The actual schema and versions must come from the build and disposable store. Never hardcode these sample values into the verifier.

## Implementation tasks

### 1. Establish release provenance

- [x] Add `p16_release_manifest` and `p16_release_refusals` to `tests/release.rs`. Exercise missing evidence, wrong binary hash, wrong architecture, old protocol, service home collision and untrusted report fields. Run `cargo test --locked --test release p16_release -- --include-ignored` and confirm failures before adding the verifier.
- [x] Implement `scripts/release-check.sh` with strict argument validation, private umask, fresh staging and failure cleanup limited to its own temporary processes. Verify the service PID and candidate path before accepting health. Do not stop a user's default daemon.
- [x] Build and inspect each claimed architecture on a matching runner. Verify compiler and test dependencies, executable permissions, service directory mode, socket ownership, CLI routing, UTF-8 path handling and the offline P15 matrix. Rerun the focused release tests.

### 2. Rehearse failure and support

- [x] Add `p16_restore_drill` for schema upgrade, future version refusal, corrupt backup, failed migration and missing old binary. Run `cargo test --locked --test release p16_restore -- --include-ignored` before implementing `scripts/restore-drill.sh`.
- [x] Implement the four-stage drill above. Fail on any integrity error, source-store mutation or missing receipt. Exercise startup with insufficient space in a disposable fixture without filling a real disk. Rerun the restore tests.
- [x] Add repeated connect and disconnect, four concurrent projects, an active-project conflict, a fifth submission, paused cancellation and interrupted recovery to the candidate smoke run. Record peak resource usage, timeouts, leaked child count and remaining sockets. Require zero leaked processes and no unexpected active service after shutdown.
- [x] Write `RELEASE.md` with install paths, compatibility matrix, identity verification, rollback, redacted support collection and known limits. Record signature and notarization evidence only from an authorized release operator. Keep all unavailable checks explicit.

Example report assertion in `tests/release.rs` for a deliberately unsigned candidate

```rust
assert_eq!(report["distribution_ready"], false);
assert!(report["blockers"].as_array().unwrap().iter().any(|v|v=="signing"));
assert!(!report.to_string().contains("PRIVATE_FIXTURE_MARKER"));
```

## Additional Core verification

- D runs a [bounded soak](../SUPPORT.md#d--exercise-one-daemon) on one disposable service. Require the original reviewed snapshot, exact task and cancellation counts, complete idle samples and verified cleanup. Retain aggregate evidence for the tested duration.
- E generates a [local support report](../SUPPORT.md#e--create-a-support-report). Verify the recorded release pair offline by default. Check malformed evidence, output collisions, wrong peers, secret markers and a single health request against an explicitly supplied test service. Record results independently of application acceptance.

## Acceptance and failure cases

| Gate | Required evidence | Stop condition |
| --- | --- | --- |
| Build | Checksums, target metadata, locked dependencies and source identity | Dirty source, missing provenance or checksum mismatch |
| Install | Fresh private home, expected binary PID, usable socket and compatible desktop | Wrong service, unsupported architecture or missing client checks |
| Upgrade | Restored history and successful rollback against a backup | Data loss, migration failure or failed integrity check |
| Reliability | Completed offline matrix, bounded retries and cleanup | Unexpected provider, network action, hung task or orphan |
| Privacy | Allowlisted report passes synthetic secret checks | Any raw secret, path, source or message in a shared artifact |
| Distribution | Independently verified signed artifacts and required release approvals | Missing evidence keeps distribution blocked even when local checks pass |

## SwiftUI requirements and prompt

> Work only in the macOS release worktree. Verify the candidate app locates the intended Core, negotiates features, explains incompatibility and reconnects after a controlled upgrade. Exercise clean launch, migration and rollback in disposable homes. Verify keyboard accessibility, Vietnamese strings and redacted diagnostics. Return build identities, target coverage and actual test counts. Never sign, publish, replace user data or change Rust as part of verification.

## Definition of Done

- [ ] A release candidate can be independently checked, installed and rolled back with the documented commands. Record measurable results for each supported target.
- [ ] `P16.md` links the candidate report, restoration evidence and `RELEASE.md`. Mark the phase complete only when all mandatory gates have evidence. A separate release decision is still required.

- [ ] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P15](P15-e2e-testing.md) ← [Roadmap](../ROADMAP.md) → [Release evidence](../HANDOFF.md)
