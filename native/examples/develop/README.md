# CLI development run on macOS

Use this example to run a live, quota-consuming workflow in a temporary project. The example deliberately includes an incorrect [implementation](price.py) and a separate [six-test suite](checks.py). The test suite also specifies a limit of 250 units, which is absent from the original docstring. The [goal](goal) makes existing tests authoritative.

The [team](team.json) assigns Codex to plan and independently review in separate CLI turns, Claude Sonnet to edit price.py and Gemini 4 Hydrogen Low to analyze edge cases through AGY. All agents use CLI connections. Only Claude has edit permission in this example.

## Run

Start in the native directory on macOS with the Rust toolchain, Xcode Python and signed-in provider CLIs. The following commands create the disposable project and a separate private data directory. Keep the terminal open for the optional human decision.

```sh
cargo build --locked --release
core=./target/release/omni-core
demo=$(mktemp -d /private/tmp/omni-edit.XXXXXX)
export OMNI_NATIVE_HOME="$demo/state"
mkdir "$demo/project"
cp examples/develop/price.py "$demo/project/"
cp examples/develop/checks.py "$demo/project/test_price.py"
"$core" up
"$core" save Trio examples/develop/team.json
"$core" develop "$demo/project" edit-1 "$(cat examples/develop/goal)" Trio test_price.py
"$core" watch 1
"$core" changes 1
"$core" stop
```

Read the test output, changed lines and digest. To leave the project untouched, stop here. The local database retains the reviewed candidate even after the service stops. Use the same OMNI_NATIVE_HOME when returning.

## Human decision

Only a human can authorize integration in an interactive terminal. To consider applying the example, run `"$core" integrate 1` in that terminal. Verify the destination, recheck the diff and type the fresh challenge only if you approve. Any other input exits without applying the candidate. There is no automatic confirmation option. A successful application changes only the designated example source. It never stages, commits or publishes.

The CLI rejects a stale test, source, dependency, changed review or a reused approval. If another run is active on the same project, wait for it to settle first. If the source has changed, start a fresh run with a new key to rebase the work on the current files.

## Recorded verification on 2026-12-13

The [activity log](activity.json) contains the live events for three attempts with elapsed times and safe local paths omitted. The two successful runs are alternatives against the same sample baseline. Applying one makes the other stale. Neither was integrated.

| Run | Team and outcome |
| --- | --- |
| 1 | Codex Lead and reviewer, Claude Sonnet editor, Gemini 4 Hydrogen Low analyst. One of six real tests initially failed. A correction passed all six and the reviewer approved after 44 seconds. [Inspect the change](run-1.diff). |
| 2 | Same roster. Claude hit its five-hour subscription limit. Core stopped with a failed worker. A separate CLI diagnostic identified the quota error. The updated classifier now surfaces this condition. |
| 3 | Explicit retry with Codex replacing the editor and Gemini 4 Hydrogen Low retained. No prior handoff shared. The first attempt passed five of six. After one correction all six passed. Reviewer approval arrived after 37 seconds. [Inspect the change](run-3.diff). |

Run 1's initial failure header incorrectly showed zero passing tests because the old counter only emitted its marker on success. The individual unittest lines show five successes. Run 3 verifies the corrected counter and includes the candidate digest in the reviewer input. Core verified both final candidates against their respective stored test evidence after a service restart. No live run used an API adapter.

The two diffs are review artifacts only. The CLI performs the guarded integration using its local database, current project files and a fresh interactive human decision. The archived JSON cannot grant approval.
