# Worker preview · W0–W3

The [worker roadmap](ROADMAP.md#worker-workspaces-w0w8) begins with a [compatibility audit](plans/workers/AUDIT.md) and a local command. Use this command to explore explicit files and verify proposed changes without starting a service. `develop`, `coordinate`, recovery, SwiftUI, SQLite and `health.methods` retain their existing behavior and limits. The preview never invokes a provider, writes project data or approves a run.

## Trust boundary

The caller chooses the project and grants on the command line. Pass one request on stdin and close it. A successful exit produces one JSON value. Errors exit nonzero with no partial result. Keep both requests and replies private. Read results, old text and diffs can contain source. Avoid terminal logging, shell tracing and shared files.

```sh
cd native
cargo build --locked --offline --release --bin omni-core
printf '%s\n' '{"op":"list"}' | target/release/omni-core worker-preview .. \
    --edit native/src/service.rs --read native/src/store.rs
```

- Select 1–32 distinct, exact, project-relative paths with `--read` or `--edit`. At most 12 can be editable. Edit includes read. Paths use the [existing filename rules](src/workspace.rs) and [source extensions](src/context.rs). No directory traversal, directory grants, duplicate names after ASCII case folding, hidden components, links, binary content or recognized credential patterns.
- The preview reads the complete selected text locally on each request. It checks up to 4 MiB per existing UTF-8 file and 16 MiB combined. This bounds local validation work. Only requested pages or changes appear in results. A credential marker outside the requested page still blocks the snapshot. Pattern matching can reject test strings and cannot guarantee secret detection.
- Keep the caller trusted. Anyone controlling the CLI arguments can choose a different project and different grants. A digest identifies the observed inputs. It confers no authorization. Each command reads files sequentially. There is no filesystem transaction or persistent workspace. [W4](WORKER-ISOLATION.md) separately freezes inputs and derives permissions from the approved task.
- The stdin limit is 64 KiB of JSON. Duplicate or unknown keys, trailing data, missing required fields and ambiguous requests fail. The encoded response limit is 128 KiB before the final newline. These limits are independent of the old worker context budget and event cap.

## Operations

`{"op":"list"}` returns `files` sorted by path with `path, edit, bytes, sha256` and one `snapshot` SHA-256 covering the canonical project path, directory device and inode, grant modes, paths and content digests. Reordering arguments is safe. All other requests must include this `snapshot`. A changed sibling invalidates the whole selection. On a mismatch start a new list, read and review cycle. Never silently substitute a fresh digest into an old edit.

| Operation | Additional fields | Result |
| --- | --- | --- |
| `read` | `path, offset, bytes` | Up to 1–16,384 requested bytes of text plus file digest, start and `next` byte offset or null. Offsets are zero-based UTF-8 boundaries. The end rounds down. EOF is valid. A page too small for even one character fails. |
| `search` | `query` | Literal case-sensitive, non-overlapping matches within lines. |
| `references` | `query` | Whole identifier occurrences including declarations. Identifier characters are Unicode alphanumerics, underscores and dollar signs. |
| `symbol` | `query`, optional `hint` | Lexical declarations such as `fn serve`, `class Service` or `def run`. A Graphify hint selects one verified declaration by file and line. |
| `patch` | `edits`, optional `format` | All changed paths, resulting sizes and SHA-256 before and after, plus a unified diff or verified edits. |

Navigation requests use a 1–256 byte query without control characters and an optional `limit` from 1 to 64 (default 32). Each hit contains `path, line, offset`. Lines start at one. Send the returned `next` object as `cursor` with the same operation, query, grants and snapshot. A null next ends the scan. Results sort by path then byte position. The cursor identifies the first unreturned hit. The lexical scanner can include comments and strings, miss unfamiliar syntax and cannot resolve types, aliases or overloads.

A Graphify hint has exactly `source_file` and `source_location` (for example `L875`). Omit the cursor. Only a matching lexical declaration in that granted file and line succeeds. If a location is stale, refresh Graphify or repeat the query without a hint. Source lookup works without Graphify. The Rust command never opens the index or executes a command supplied by a model.

## Checked edits

Each of 1–128 edits has `path, offset, old, new`. Use original byte offsets and non-empty exact anchors. Keep replacements in ascending order within a file. Interleaving files is allowed. For insertion retain a neighboring anchor in the replacement. To delete a span use an empty replacement. A change cannot create, rename or delete a file. No-op edits, overlapping spans, stale text, conflict markers, NUL, blank output, suspected secrets and excessive final sizes fail the batch. Untouched bytes including CRLF and a missing final newline are preserved.

The default `format` is `unified`. Its line tables are capped at 131,072 lines per input or output file. For a very long line, large diff or larger line count request `"format":"edits"` with the same snapshot. The same candidate validation runs and the result includes the original checked edit list with resulting digests. Neither format materializes a file or authorizes integration. W4 uses the same internal [patch engine](src/worker/patch.rs) on its own frozen inputs.

## Reproduce against this repository

From the repository root after the release build, follow [Graphify setup](../GRAPHIFY.md) and run the example. The fixed grant is independent of the index. The hypothetical rename only demonstrates preview behavior.

```sh
scripts/graphify check
python3 - <<'PY'
import json, pathlib, subprocess
path = "native/src/service.rs"
cli = ["native/target/release/omni-core", "worker-preview", ".", "--edit", path]

def call(**request):
    return json.loads(subprocess.check_output(cli, input=json.dumps(request).encode()))

base = call(op="list")["snapshot"]
graph = json.loads(pathlib.Path("graphify-out/graph.json").read_text())
node = next(n for n in graph["nodes"]
            if n.get("source_file") == path and n.get("label") == "serve()")
hint = {key: node[key] for key in ("source_file", "source_location")}
hit = call(op="symbol", snapshot=base, query="serve", hint=hint)["matches"][0]
offset = hit["offset"]
page = call(op="read", snapshot=base, path=path, offset=offset, bytes=48)
assert page["text"].startswith("serve(")
edit = dict(path=path, offset=offset, old="serve", new="serve_preview_only")
out = call(op="patch", snapshot=base, edits=[edit])
assert out["files"][0]["sha256"] != out["files"][0]["base_sha256"]
assert call(op="list")["snapshot"] == base
print("Verified line", hit["line"], "and previewed", len(out["diff"].encode()), "diff bytes")
PY
```

Run `cargo test --locked --offline --lib worker_limits` and `cargo test --locked --offline --test worker_preview` from `native/`. The [CLI cases](tests/worker_preview.rs) also apply a two-file diff in a disposable directory, compare the bytes and confirm the original snapshot is unchanged.
