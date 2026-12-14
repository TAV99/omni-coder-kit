# P14 · Memory & Context Optimization Implementation Plan

> **For agentic workers** — Use the `executing-plans` skill to work through the checkboxes one task at a time. This is a proposed plan. No new command or field below is available until shipped.

**Goal** — Let users select durable project notes, inspect their origin and understand how much context reaches the Lead.

**Architecture** — Keep P7 transcripts as run history. Store curated project notes separately and plan an explicit, deterministic prompt budget. Personal memory reaches the Lead only through a user-selected Job snapshot.

**Tech stack** — Rust 2024, serde, rusqlite, local JSON-RPC v1, macOS CLI and a separately maintained SwiftUI client.

## Global constraints and dependencies

Requires [P7 bounded context](../P7.md), [P6 fingerprints](../P6.md) and [P13 invalidation](P13-advanced-replanning.md). Preserve every existing file boundary. Do not automatically learn, embed, index repositories or share notes with another project, tool or worker.

Use the [architecture rules](../ARCHITECTURE.md#shared-implementation-rules-for-the-plans) and [current IPC contract](../IPC.md). Paths and commands start in `native/`. Keep provider access CLI-only. The Rust task owner leaves the SwiftUI worktree untouched.

---

## User story and flow

I save a reviewed note about checkout terminology. On a later run I select it for the Lead, see the budget and inspect which prior exchanges were included. I can edit or remove the note and see why an old recovery no longer matches. A different project sees nothing.

## Rust Core and database migration

Create `src/memory.rs` for bounded selection and `src/store/memory.rs` for CRUD and migration. Register them in `src/lib.rs` and `src/store.rs`. Propose v3 only if the source schema remains v2. Run the existing bootstrap and older migrations in order inside the opening transaction. Update the maximum supported version, remove any unconditional downgrade to v2 and set the final version last. Before upgrade test a consistent backup and restore with a disposable copy.

```sql
CREATE TABLE project_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  project TEXT NOT NULL,
  version INTEGER NOT NULL CHECK (version > 0),
  body TEXT NOT NULL,
  digest TEXT NOT NULL,
  origin_run INTEGER REFERENCES runs(id),
  updated_at INTEGER NOT NULL
);
CREATE INDEX notes_by_project ON project_notes(project,id);
CREATE TABLE note_receipts (
  project TEXT NOT NULL,
  key_digest TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  note_id INTEGER NOT NULL,
  result_version INTEGER NOT NULL,
  result_digest TEXT,
  operation TEXT NOT NULL,
  PRIMARY KEY(project,key_digest)
);
PRAGMA user_version=3;
```

Receipts survive deletion without copying note bodies. For saves, retain the resulting digest and version in the receipt. For deletion, record the removed version and a null result digest. Use the same canonical typed request when recognizing a retry. Insert or change a note and its receipt atomically. Match the canonical project, note ID and expected version on update and delete. Refuse stale writers. Verify any supplied origin run belongs to that project. Never derive a note from an unapproved assistant response. Screen input with `context::check_text` and reject blank text or more than 2048 UTF-8 bytes per note.

## Proposed IPC and CLI

```sh
omni-core memory /private/tmp/demo
omni-core save-note /private/tmp/demo save-1 note.json
omni-core forget-note /private/tmp/demo 12 2 forget-1
omni-core context-budget 17
```

| Method | Input and result |
| --- | --- |
| `v1.memory` | `project,before?,limit?` → project-scoped notes, versions, origin, digest and exclusive next cursor. Limit 1–32. |
| `v1.save_note` | `project,key,body,origin_run?,id?,version?` → ID, version, digest and replay flag. Omit ID and version together to create. |
| `v1.forget_note` | `project,id,version,key` → deletion receipt. Same-key replay returns the original outcome. |
| `v1.context_budget` | `id` → byte counts by section, token estimate and estimator name, included IDs and omission reasons. No raw prompt. |

New Job field `lead_notes` is optional and omitted when empty. Use `--lead-notes FILE` to load a list of at most eight reviewed selections. Example selection object

```json
{"id":12,"version":2,"digest":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}
```

Resolve selections by project and exact digest. Store references and digests in the Job and audit events. Keep body text out of receipt history and diagnostics. Removing a note deletes the curated copy. Explain that existing conversations and previously delivered provider prompts cannot be recalled.

## Implementation tasks

### 1. Migrate and isolate projects

- [ ] Add `p14_memory_migration` in `src/store/memory.rs` using v2 fixtures for a completed run, a pending run and a preset. Run `cargo test --locked --lib p14_memory` before migration. Confirm missing schema, then test fresh creation, repeat open, failed migration rollback and future-version refusal.
- [ ] Implement transactional SQL and bound CRUD parameters. Canonicalize the project, reject moved paths, validate the origin, compare versions and deduplicate by key. Never reuse deleted IDs. Verify the old job JSON, events and candidate digests remain identical apart from normal interruption handling.
- [ ] Add `p14_memory_isolation` to `tests/lifecycle.rs`. Register methods in `src/service.rs` and commands in `src/bin/core.rs`. Reject cross-project references even for two identically named folders. Run `cargo test --locked p14_memory`.

### 2. Budget actual prompt inputs

- [ ] Add `p14_memory_budget` in `src/memory.rs`. Cover Vietnamese text, multi-byte emoji, JSON escaping, excessive goals, a revoked note, and a fallback with a smaller supported context. Verify failure before integrating prompt construction.
- [ ] In `src/engine_session.rs` bind selected note IDs, versions and digests to the snapshot. In `src/engine.rs` and `src/conversation.rs` reserve mandatory policy, goal and scoped inputs first. Add the requested notes and newest complete exchanges in deterministic order. Refuse a mandatory section that cannot fit. Never silently truncate grants or code.
- [ ] Measure the actual serialized prompt against the current 256 KiB provider ceiling. Retain P7's 12-pair and 32 KiB history bounds unless a stricter budget applies. Report a labeled estimate when a model-specific count is unavailable. Produce a user-reviewable summary draft only on explicit request using a P7 advisory turn. Save only the reviewed text.
- [ ] Recheck note versions before a new Lead turn and P6 recovery. Stop using changed or deleted selections. Require a new selection before another dependent turn. Keep a run that already started a provider call from claiming that transmitted data was erased. Repeat the focused suite and `cargo test --locked conversation`.

Example migration assertions against the upgraded test connection `db`

```rust
let version: i64 = db.pragma_query_value(None, "user_version", |r| r.get(0)).unwrap();
assert_eq!(version, 3);
let failures: i64 = db.query_row("SELECT count(*) FROM pragma_foreign_key_check",
                                [], |r| r.get(0)).unwrap();
assert_eq!(failures, 0);
```

## Acceptance and failure cases

| Exercise | Required observation |
| --- | --- |
| Open old store twice and restore backup | Same historical records, no duplicate notes or receipts. Older binary refuses unsupported schema. |
| Two windows edit note 12 version 2 | One succeeds. Second receives a stale version refusal. |
| Delete and replay a prior save key | No resurrection. Future prompts omit the note. Interrupted recovery detects drift. |
| Oversized context or unknown tokenizer | Deterministic exclusions and labeled estimates. Mandatory overflow blocks before a CLI call. |
| Worker, reviewer, tool and support export snapshots | No curated body is injected into those inputs or logs. |

## SwiftUI requirements and prompt

> Work only in OmniKit. Add project-scoped memory management with explicit Save, Edit, Forget and origin links. Show the selected note versions in New Run. Show estimated versus exact usage, omitted items and a plain explanation of history retention. Require review before saving a generated summary. Never auto-select a different project's notes. Handle deletion, stale versions and changed recovery inputs. Hide unavailable capabilities. Leave Rust unchanged.

## Definition of Done

- [ ] Migration and rollback evidence, deterministic prompt budgets and role isolation pass with disposable stores. Old clients can still submit unchanged jobs.
- [ ] Publish schema compatibility, consent, retention and budgeting examples in `IPC.md` and `P14.md`.

- [ ] Run the [shared checks](../ARCHITECTURE.md#verification-and-handoff), record the focused test count and residual risks, then update `HANDOFF.md` and `ROADMAP.md`. Track desktop verification separately.

[P13](P13-advanced-replanning.md) ← [Roadmap](../ROADMAP.md) → [P15](P15-e2e-testing.md)
