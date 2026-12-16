# Lead P1 · Cross-workflow contract implementation plan

> For agentic workers, use the repository’s `executing-plans` skill and track each checkbox independently.

**Goal** — Prove that reviewed discovery inputs survive plan creation, execution and recovery.

**Architecture** — Extend the current Rust E2E harness and validate the Swift client separately. Use the same service state throughout each scenario and restart only its private daemon.

**Tech stack** — Rust, Cargo, serde_json, CLI doubles, Swift Testing and the xUnit validator.

## Global constraints

Core owner. Parallel with [P0](P0-retry.md). The existing D/E/F and discovery tests are the baseline. No new RPC or storage migration is assumed. Follow the [Lead handoff and shared checks](README.md). All paths start at the repository root unless scoped below.

## 1. Connect assembly to execution

- [ ] Run the baseline command below. Inspect `native/tests/e2e/discovery.rs` helpers `open`, `approve` and `read` and `native/tests/e2e/execution.rs` for existing assertions. Avoid duplicating single-feature cases.
- [ ] In `native/tests/e2e/discovery.rs` add `discovery_policy_survives_start_and_replay` using `Fixture::new()`, `launch`, `open` and `approve`. Initialize `p` from `approve(&f, t)`. Set the worker-question flag but withhold the policy first to confirm the positive assertion fails. Then supply the reviewed fields below.

```rust
p["workers"] = json!(["Backend", "Frontend"]);
p["worker_questions"] = json!(true);
p["execution_policy"] = json!({
    "max_parallel": 1, "worker_context": "task",
    "max_worker_bytes": 65536, "workspace": "git_worktree"
});
f.rpc("team_propose", p);
let preview = read(&f, t);
let a = &preview["assembly"];
assert_eq!(a["execution_policy"]["max_parallel"], 1);
assert_eq!(a["worker_questions"], true);
```

- [ ] Submit `v1.design_start_plan` with the returned version and assembly digest. Compare normalized policy across assembly, `v1.run` and plan gate. Assert zero worker launches until approval. After approval verify `v1.execution_report`, `v1.task_workspaces`, the requested `v1.task_diff` and unchanged project. Verify reviewer evidence still uses the merged candidate.
- [ ] Repeat with `v1.team_route` on the same preset in an independent fixture. Confirm routing launches no provider process. For policy absence assert legacy behavior. Reject an invalid limit before provider dispatch.

## 2. Exercise failure boundaries

- [ ] Change the preset or replace the preview with a different worker-question flag or policy. Reject the old digest. Verify two concurrent starts create one link. Drop the winning receipt, restart and replay the identical request. Expect one history item and the original ID.
- [ ] Extend `native/tests/e2e/execution.rs` with an explicit retry using the stopped parent, equal team and policy, no shared handoff and one eligible completed task. Compare the worker launch count and `reused_tasks` against a changed policy. Keep the existing `v1.recover` case. A different policy disqualifies ordinary retry reuse.
- [ ] Exercise quota reassignment with one completed sibling. Verify the completed task is preserved. Keep source and private chat out of the usage report. If a case exposes a defect, isolate it in `native/src/store/discovery.rs`, `native/src/store.rs` or `native/src/store/session.rs` before changing production code.

```sh
(cd native && cargo test --locked --offline --release --test e2e -- discovery:: execution:: worker_dialogue)
(cd native && cargo test --locked --offline --release --test e2e discovery_policy_survives_start_and_replay)
```

## 3. Close the contract

- [ ] Require a nonzero targeted test count. Run `CARGO_NET_OFFLINE=true bash native/test-swift-contract.sh` against the intended kit. Confirm the [P0](P0-retry.md) suite runs when present. Keep the ten shared JSON cases unchanged unless a coordinated contract revision is approved.
- [ ] Move valuable D/E/F assertions from the temporary probe into lasting desktop coverage with the UI owner. Check `native/tests/support/swift_contract.py` before requiring new suite names in older kits. Report missing suites separately.
- [ ] Record the tested revisions, changes and results in [Core handoff](../../HANDOFF.md). Pass the verified request shapes and failure cases to [P2](P2-discovery.md) and [P3](P3-design-team.md).
