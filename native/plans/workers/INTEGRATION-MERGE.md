# Integration conflict review

Rehearsal only. No refs, index entries or working files have to change to check these inputs. Run in the repository root. Exit 1 from merge-tree means a conflict. Other nonzero exits need investigation.

```sh
git merge-base 251c5231 7d4ded53
git log --oneline 251c5231..7d4ded53
git diff --stat 251c5231...7d4ded53
git merge-tree --write-tree --name-only 251c5231 7d4ded53
```

The base is `1237abe1`. The only target-side commit is `7d4ded53`, which fixes rejected CLI sign-in after P15C LF2. Git reports five conflicts. The integrated tree already implements the intent with broader quota and worker checks. Verify the behavior after reconciliation. Retain the target's history when the owner authorizes integration.

| Conflict in native/ | Content to preserve |
| --- | --- |
| IPC.md | Preserve the worker capabilities and receipt sections. Keep auth_required for the affected executor, precedence over quota wording and manual retry after sign-in. |
| src/provider.rs | Keep the shared sign_in_rejected predicate for the nonzero exit path and parsed Claude error. Keep strict worker parsing, quota precedence tests, redaction and worker_pin_eligible. Avoid adding a second predicate. |
| src/graph.rs | Keep the shared error classification including Check CLI sign-in → auth_required, worker tool errors, workspace verification and context refusal. |
| src/graph/recovery.rs | Keep the sorted, deduplicated list of CLI providers for the affected executors. Stop before consuming a revision. Preserve the independent worker and existing policy checks. |
| src/graph/recovery_tests.rs | Retain signed_out_worker_stops_recovery_and_names_the_cli and the later recovery coverage. Check the absence of replanning and private text. |

Re-run the simulation with the exact accepted I3 and target hashes before resolving. If the base, target delta or conflict list changed, review the new diff and invalidate this file-level recommendation. Inspect each conflicting hunk. Avoid a blanket merge strategy. No target-side file is safe to discard on the basis of a file name.

The following six tests passed on the integration baseline. Require exactly three passes per command and repeat on the resolved tree before selecting a release candidate.

```sh
cd native
cargo test --locked --offline --release --lib -- --exact --test-threads=1 \
  graph::recovery_tests::signed_out_worker_stops_recovery_and_names_the_cli \
  provider::tests::claude_revoked_sign_in_is_a_sign_in_error_without_echoing_output \
  provider::tests::m_claude_auth_rejection_takes_precedence_over_quota_words
cargo test --locked --offline --release --test e2e -- --exact --test-threads=1 \
  discovery::registry_routes_around_known_resets_and_rejected_sign_in \
  readiness::coordination::m_quota_probe_preserves_sign_in_failure_and_completed_sibling \
  reliability::revoked_sign_in_preserves_sibling_without_replanning
```

Then repeat the full offline suites, I3 contract and desktop acceptance on the same pair. A clean textual merge alone does not establish sign-in behavior.

## Resolution · 2026-12-19

On `codex/i6-target`, merge `4e15fd95` joined `e5129947` with `7d4ded53`. The base and target delta were the same as above, and Git reported the same five conflicts. Each hunk was inspected.

| File | Decision |
| --- | --- |
| IPC.md | Kept the integration text. It already names `auth_required` and manual retry after sign-in, and also adds worker dialogue retry rules. |
| src/provider.rs | Kept the shared `pub(crate) sign_in_rejected`, worker parsing and the quota precedence test. Removed the auto-merged second sign-in check in `parse_reply`. It was unreachable because the first check runs before quota. |
| src/graph.rs | Kept `task_failure`, which already maps `Check CLI sign-in` to `auth_required` alongside worker tool, workspace and context codes. |
| src/graph/recovery.rs | Kept the workspace, context and worker tool refusals. The sorted, deduplicated signed-out provider stop is present once. |
| src/graph/recovery_tests.rs | Kept the later recovery coverage. `signed_out_worker_stops_recovery_and_names_the_cli` is present once. |

The resulting tree `018bf1b0` equals `e5129947`. The six sign-in tests above passed three times per command, and the full Rust, Swift, contract and Python suites passed on this checkout. Keep P16 pins unchanged until the candidate is reviewed.
