# Multiple files per CLI task

The checkout exercise changes an entry point and a pricing module and adds a discount module in a new subdirectory. Both sample projects deliberately contain an incomplete implementation. Their original tests are immutable. The two runs used separate projects and run keys and executed concurrently on macOS.

| Task | Editor | Build and test evidence | Review |
| --- | --- | --- | --- |
| [Rust preset](rust/team.json) | Codex CLI | [28 seconds, 3 of 3 tests passed](rust/activity.json) | [Two replacements and a new Rust module](rust/review.diff) |
| [TypeScript preset](typescript/team.json) | Gemini 4 Hydrogen Low via AGY | [27 seconds, 3 of 3 tests passed](typescript/activity.json) | [Two replacements and a new TypeScript module](typescript/review.diff) |

Codex planned and reviewed each job in separate turns. Both runs passed on the first candidate. The recordings use elapsed seconds. Neither candidate was applied. The regression suite can compile both stored batches again, run their real tests and compare the resulting fingerprints without contacting a model.

## Verify the recordings locally

Run these commands from the native directory with Xcode Command Line Tools, rustup, Node and npm installed. Setup installs the pinned compiler and type definitions under tools. The test runs offline after setup.

~~~sh
source "$HOME/.cargo/env"
bash setup.sh
cargo test --locked rebuild_recorded_cli_batches
~~~

## Run live with subscription CLIs

These commands use Codex and AGY quota. They copy both projects into a disposable directory before submitting the jobs. The examples assume an empty state directory. Actual model outputs may differ.

~~~sh
cargo build --locked --release
core=./target/release/omni-core
demo=$(mktemp -d /private/tmp/omni-modules.XXXXXX)
export OMNI_NATIVE_HOME="$demo/state"
echo "$demo"
"$core" up
for lang in rust typescript; do
    cp -R "examples/modules/$lang/project" "$demo/$lang"
    "$core" save "$lang" "examples/modules/$lang/team.json"
done
"$core" develop "$demo/rust" rust-1 "$(cat examples/modules/rust/goal.txt)" rust tests/order.rs
"$core" develop "$demo/typescript" ts-1 "$(cat examples/modules/typescript/goal.txt)" typescript tests/order.test.ts
"$core" watch 1
"$core" watch 2
"$core" changes 1
"$core" changes 2
"$core" stop
~~~

Inspect all paths. New files have /dev/null as the diff source. The terminal-only integrate command shows the complete diff again and asks the human for a fresh decision. Until then the original projects remain untouched. The service never stages or commits changes.

## Configure a different task

An edit worker can combine scope (one existing file), edit_files (additional existing files) and create_files (new destinations). For a creation-only task omit scope or use an empty string. Paths must be explicit, not directory globs. Use a read agent scoped to the relevant directory to include unchanged local dependencies. That agent receives the files it reads. Only the selected snapshots, test suite and recognized build configuration enter the private workspace.

~~~json
{
  "name": "Developer",
  "role": "worker",
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "connection": "cli",
  "permission": "edit",
  "scope": "src/index.ts",
  "edit_files": ["src/pricing.ts"],
  "create_files": ["src/pricing/discount.ts"]
}
~~~

Each attempt returns the complete file set in one JSON object with a files array. Each entry contains path and content. Core rejects missing, extra, repeated or overlapping paths, disallows links and rechecks the original file hashes and absent paths before integration. There are no delete, rename or wildcard grants.
