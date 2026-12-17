# Lead P2–P4 offline Core readiness

**2026-12-16** · `codex/lead-readiness` from P1 at `cc4dcba`. The original readiness work at `7c2129a3` added test inputs and a disposable CLI laboratory without changing production behavior. The later [P3 Core review](P3-design-team.md#core-contract-review--2026-12-17) added a preset check during team recommendations. The [P4 Core checks](P4-continuity.md#core-verification--2026-12-17) cover worker controls in the feed, passive routing and reassignment during a question. Keep P0 on its own checkout. These checks do not complete desktop P2–P4 or the joint P5 exercise.

## A · Read the IPC samples

Each file contains a JSON array of `case`, `request` and `response`. Select examples by file and case. The [contract test](../../tests/e2e/contracts.rs) captures both sides of the real Unix socket with local provider doubles. It compares parsed JSON exactly, including absent fields, arrays, nulls, errors and receipt flags.

| Desktop work | Pairs | What to exercise |
| --- | ---: | --- |
| [P2 discovery](../../tests/lead/discovery.json) | 20 | Open, send, replay, choices, invalid selection, pending, stale cancel, cancelled, interrupted, failed |
| [P3 design and team](../../tests/lead/design-team.json) | 14 | Edit, stale decision, approve, manual assembly, provider registry, route, stale preview, single linked plan |
| [P4 continuity](../../tests/lead/continuity.json) | 11 | Rename, fork, archive, pinned feed pages, invalid cursor, task dialogue, expired request, answer and replay |

The 45 pairs cover 18 methods and six JSON-RPC errors. These examples model responses for client decoding. They omit setup calls and polling. Never replay sample paths, keys, IDs or digests against a real project. The fixture project becomes `/fixture/project`, timestamps named `at` become 1700000000 and SHA-256 digests receive consistent 64-character placeholders. Use the latest actual digest at each review. The historical ten P15 scenario files remain independent.

Run from `native/` on macOS with the Rust toolchain and dependencies cached, Apple command line tools and Node on PATH.

```sh
cargo test --locked --offline --release --test e2e -- readiness:: --test-threads=2
cargo test --locked --offline --release --test e2e -- discovery:: execution:: worker_dialogue --test-threads=2
```

For intentional contract changes only, generate candidates in `target/`, inspect the difference, update the affected reviewed sample and rerun the normal comparison. Capture mode alone cannot establish compatibility.

```sh
OMNI_CAPTURE_LEAD=1 cargo test --locked --offline --release --test e2e lead_wire_contracts
diff -ru tests/lead target/lead-contracts
```

## B and C · Protect conversation and approval state

[Conversation and review checks](../../tests/e2e/readiness.rs) use individual socket connections and a barrier for competing writes.

- An 8,192-byte Vietnamese message with emoji survives a lost reply and eight retries after restart. An additional byte must fail before dispatch. Only one answer can win a choice question. A late cancellation cannot stop a newer turn.
- When two edits share a version, only one wins. An older digest fails even with the current version. Changing provider, model, write scope, reviewer read access or fallback authorization invalidates a reviewed assembly. Restoring the original preset permits the same unconsumed start. Two windows approving one plan release workers once.
- The approval gate retains the execution policy. The design and team remain the only approved material passed into the run. The fixture rejects a private conversation marker in downstream prompts and checks projections for disclosure.

## E · Coordinate workers and recovery

[Coordination checks](../../tests/e2e/coordination.rs) cover two simultaneous human questions with eight competing submissions, a crossed turn ID, per-task answers and restart replay. A structural split waits at the human gate. Two decisions compete for one graph revision.

In the three-worker case the Lead and reviewer use the Claude double. The agy worker hits quota. The Codex worker either hits quota or supplies malformed task output. The slow Claude worker completes once. The Lead replans both unfinished tasks together and only the authorized fallback retries them. Graph and execution report must survive restart. A successful CLI call returning invalid task JSON counts as a task failure even when the provider call itself reports success. Preserve the literal task ID `api_route` in client projections.

## D · Page threads and measure a local library

[Continuity checks](../../tests/e2e/continuity.rs) compare a complete feed with three-item pages spanning two linked runs, a restart and a simultaneous rename. Hold `through` fixed until `has_more` is false. Poll after that bound to receive the rename once.

```sh
cargo test --locked --offline --release --test e2e -- readiness::continuity::profile_thread_library --exact --ignored --nocapture
```

Local release sample on Apple silicon. Each latency cell shows p50 / p95 in milliseconds over 21 serial samples. The benchmark loads short synthetic discussions into the private fixture database, keeps one two-run thread and uses actual IPC for reads and mutations. The larger library retains the earlier fork samples. The write group includes fixture verification. Full traversal and restart are single observations.

| Operation | 1,000 threads | 10,000 threads |
| --- | ---: | ---: |
| First 50 results | 0.186 / 0.277 | 0.176 / 0.256 |
| Body search with one early thread matching | 1.217 / 1.364 | 10.978 / 13.215 |
| Search with no matches | 1.164 / 1.349 | 11.132 / 12.000 |
| Read linked thread | 0.202 / 0.274 | 0.218 / 0.310 |
| Two-run timeline | 0.218 / 0.266 | 0.224 / 0.268 |
| Fork, archive and restore | 0.927 / 1.291 | 0.796 / 1.031 |
| Traverse all pages in strictly decreasing ID order | 3.490 | 34.053 |
| Service restart to CLI health | 39.724 | 42.217 |
| SQLite allocated pages in bytes | 663,552 | 5,480,448 |

Body search grew roughly with the number of threads. Keep the current storage layout for this workload. Repeat with long transcripts and concurrent writers before setting a latency budget. SQLite page totals exclude WAL and filesystem overhead. These measurements cannot predict desktop rendering or live provider latency.

## F · Open a disposable CLI sandbox

From the repository root run one scenario in a separate terminal. The default lifetime is 600 seconds. Use `--seconds 1` through `--seconds 3600` for a bounded session or `--check` to verify setup and immediately tear it down.

```sh
./native/dev-sandbox.sh worker-questions --seconds 300
```

The script prints one JSON object on stdout when ready. It includes the exact CLI binary, private `OMNI_NATIVE_HOME`, project, daemon PID and current thread or run ID. Use those values in a second terminal while the first stays open. For example, copy the printed values into the following command.

```sh
OMNI_NATIVE_HOME='<private state directory>' '<cli path>' snapshot '<run id>'
```

| Scenario | State and next CLI command |
| --- | --- |
| `discovery` | `discovery-read THREAD` shows the required methods choice. Select `email`, `apple` or both. |
| `design-review` | `discovery-read THREAD` shows an unapproved design. |
| `team-assembly` | `discovery-read THREAD` shows a reviewed design and a proposed team. No run exists yet. |
| `worker-questions` | `snapshot ID` shows two pending questions. Use the exact live turn and request IDs with `worker-answer ID TASK TURN REQUEST KEY FILE`. The answers file contains `[{"id":"method","text":"Use one unit"}]` for a and `[{"id":"method","text":"Second unit"}]` for b. Use distinct keys. |
| `quota-recovery` | `snapshot ID` shows task a completed and b waiting for a recovery decision. Inspect `recovery-options ID b` before choosing a worker. |

Stop with Ctrl+C or wait for expiry. Each invocation owns a temporary home, project, SQLite database and socket. It runs the regular service with a restricted PATH containing verified CLI doubles and Node. Keep all experiments inside the temporary project. Avoid accepting changes or supplying external paths or credentials. The fixture checks that the source tree remains unchanged. Never point an installed app or an active P0 test session at this sandbox.

```sh
for scenario in discovery design-review team-assembly worker-questions quota-recovery
do
  ./native/dev-sandbox.sh "$scenario" --check || exit 1
done
```
