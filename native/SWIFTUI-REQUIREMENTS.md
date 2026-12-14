# SwiftUI requirements after P0

## Starting point

Keep the existing macOS visual language, window structure, accessibility, keyboard shortcuts, dark appearance and Vietnamese copy. The production path is RustWindow → AppModel → RustSession → RustCoreClient → Rust Core. Local previews continue to use MockCore. Use [desktop launch instructions](DESKTOP.md) and [the v1 contract](IPC.md). No UI code may open SQLite, invoke a model directly, grant itself files or call integration.

P0 connects both entry points, submits an interactive run, displays the approval gate, routes chat, correction, recovery and stop commands, reads one tested manifest and exports its patch. A window currently displays one run and launch variables select the project and execution mode. The current bridge puts the single merged proposal into one presentation slot for compatibility. These are the first constraints to remove.

## Next UI work with existing Core capabilities

| Priority | Surface | Required behavior | Acceptance check |
| --- | --- | --- | --- |
| 1 | Project and history | Use a directory picker, real preset list, reconnect state and paginated history grouped by canonical project. Restore the selected run and its gate. Distinguish disconnected, paused, cancelling, interrupted, failed, awaiting_human, rejected and integrated. | Open a second window, kill only the disposable test service, reconnect and see the interrupted run without duplicate dispatch. A late event from another run never changes the selection. |
| 1 | New run | Expose rehearsal, live, develop and coordinate explicitly. Collect immutable suite, exact existing and new file grants, shared ownership and authorized fallback workers. Show the complete team snapshot, CLI provider, configured model, skills and inputs before submission. | Rehearsal cannot call a provider. Live produces text. Develop and coordinate require edit grants and tests. Only coordinate allows shared files. Invalid input stays editable. No paid or API switch. |
| 1 | Plan and Lead | Present plan version, changes since the prior version, dependency waves, owner, grants and the named reviewer from the team. Keep approval bound to the displayed version. Show queued, delivered, answered, failed and undelivered questions separately. | Workers remain idle through a change request. Stale approval is rejected. A chat answer cannot approve or revise the plan. Cancelling a run is explicit. |
| 1 | Tasks and graph | Add an accessible dependency view alongside the existing list. Show blocked prerequisites, current executor next to owner, wave, task attempt, checkpoint reuse and shared-file badges. Keep a list equivalent usable by keyboard and VoiceOver. | A quota failure on B moves B to an eligible executor. A stays complete. A valid reused submission never claims new provider work. |
| 1 | Recovery and control | Show the original failure, exhausted provider, remaining revisions and each replan. Expose pause/resume run, pause/resume task, stop turn and cancel task as separate actions. Bind commands to the displayed run and turn. Offer only gate options for retry or reassignment. | A held result cannot publish until resume. Cancelling a required task explains why the full candidate cannot finish. No fallback shows a stopped run and an explicit parent retry. No mid-turn draft promise. |
| 1 | Review and correction | Render the candidate verdict and notes, task-linked findings, optional anchors and suggestion text. Keep selections within one task per submission. Show remaining correction attempts separately from replans. | Reject unknown IDs. A general finding has no invented line number. A new attempt clears obsolete evidence and restores review only after validation. |
| 1 | Accept and export | Replace the temporary task slot with a run-level candidate. Display one file per manifest path, owners, resolution method, additions, removals and unified diff. Display test suite, build status if applicable, tested digest and reviewed digest with distinct labels. | A shared file appears once. Both copy and Save use Core patch bytes. Changed inputs invalidate the preview. Reject affects the entire candidate. Accept selects export only. Integrated requires a confirmed Core status. |
| 2 | Telemetry and settings | Show elapsed time, provider, configured model, supplied input paths, handoffs, skills and retry reason. Use probe only as evidence of CLI version availability. Save full validated presets for future runs. | No fake login, quota, model availability, file reads or applied changes. Changing a preset leaves active runs unchanged. Keep raw checkpoints, diagnostics and source out of the activity feed and copy-log action. |

## State and implementation rules

- Preserve run ID, parent ID, plan version, graph revision, workspace attempt, task attempt, turn ID and per-run through_seq as different values. Never reuse a Swift presentation sequence as a database cursor.
- Extend the typed desktop projection for graph edges, shared files, findings, available actions and evidence. Reuse validated IPC types and map them to view data. Keep goal, status and raw phase available even when the eight-stage UI groups build and test under Check.
- Include an explicit run-level retry affordance even if planning failed before there were tasks. Confirm before sharing a prior handoff. A new run needs a new key. Reuse the identical key and payload only after an uncertain submission outcome.
- Do not offer an arbitrary model dropdown for a live recovery. A different executor retains the owner's grant. Keep provider errors actionable without revealing raw provider text.
- Keep feedback from the last verified candidate available as history. Only current, matching evidence enables actions. Present source and provider output as untrusted selectable text.
- Preserve previews as a clearly labeled separate mode. No sample providers, mock timeline or simulated permissions on a real connection. Show unsupported controls as unavailable with a reason.

## Later work requiring new Core capabilities

Lead or reviewer failover, reliable account and quota discovery, skill registry, MCP and plugin enforcement, automated Git branches, commits, pull requests and release are separate work. Keep them unavailable until the service advertises a tested contract. Human integration remains terminal-only.

## Verification

Use the CLI checks in [DESKTOP.md](DESKTOP.md) plus all Swift package tests and the macOS build. Exercise the real service with offline doubles, test rejected and stale candidates, and compare both compact and wide layouts in light and dark appearance when visual work is authorized. Report each unsupported capability and every check skipped. Never send a real subscription prompt during automated checks.
