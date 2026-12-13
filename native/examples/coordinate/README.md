# Checkout with a task dependency graph

The [team](team.json) uses Codex CLI for the Lead, Pricing and independent review turns. Delivery uses AGY CLI with Gemini 4 Hydrogen Low. The [goal](goal.txt) defines the interfaces and the [project](project) contains the original sources and five tests. The Lead selects the edges and assigns work within the preset grants.

## Recorded macOS run on 2026-12-14

| Elapsed | What Core recorded |
| --- | --- |
| 12 s | A and B started in parallel. Pricing and Delivery each edited a module and the same array in src/features.ts. |
| 20 s | A and B proposed different replacements for one line. Core requested a combined version from Delivery. |
| 26 s | Core accepted the resolved file and started C with both prerequisite summaries. |
| 34 s | Pricing finished checkout. Core built the four-file candidate with strict TypeScript and NodeNext and ran five Node tests. All five passed. |
| 43 s | The reviewer approved the source. The service verified the recorded changes and entered awaiting_human. |

See [graph.json](graph.json), [activity.json](activity.json) and [review.diff](review.diff). The local run ID belongs to that recording. Events use elapsed seconds. The reviewer's observations cover static analysis. Core independently checks build and test evidence. The original test project remained unchanged.

## Run from the native directory

Run `bash setup.sh` once to prepare the TypeScript toolchain. The following live example sends the example inputs to the two signed-in CLI providers and can consume subscription quota. Use a fresh state directory so the first local run has ID 1.

```sh
cargo build --locked --release
demo=$(mktemp -d /private/tmp/omni-coord.XXXXXX)
export OMNI_NATIVE_HOME="$demo/state"
cp -R examples/coordinate/project "$demo/project"
core=./target/release/omni-core
"$core" up
"$core" save Checkout examples/coordinate/team.json
"$core" coordinate "$demo/project" checkout-1 "$(cat examples/coordinate/goal.txt)" Checkout tests/checkout.test.ts
"$core" graph 1
"$core" watch 1
"$core" graph 1
"$core" changes 1
"$core" stop
```

The plan, timings and outcome can vary by run. A conflict that cannot be resolved stops processing before approval. Only an explicit local human decision can integrate an accepted candidate.

To replay the recorded graph and rebuild the saved proposals without model calls, use `cargo test --locked rebuild_recorded_cli_batches` on macOS. The test also rebuilds the Rust and TypeScript module examples.
