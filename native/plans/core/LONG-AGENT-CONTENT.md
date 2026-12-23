# Long content between agents and from tools

- **Status:** agreed as a direction by the owner on 2026-12-23, to follow [K3b](K3B-chat-or-team.md). It needs its own design and approval before any code.
- **Source:** the owner's study of messages over 8 KiB, checked against `325fce90`.

## Order

1. **MCP tool results.** `gateway/transport.rs` cuts a result at 8 KiB and adds `[truncated]`. The agent cannot read the rest, and JSON may be cut in the middle. This is a real fault today, so it comes first.
2. **Worker questions and answers**, limited to 2 KiB a field and 16 KiB a group in `questions.rs`, and the 8 KiB handoff in `engine.rs`. Check first whether real runs meet these limits.
3. **Office Intercom (D1)**, when it is built. It should use the same mechanism from the start.

## Shape

- Core keeps the whole result once, unchanged, tied to its run, with a size and a digest, after the credential check.
- The agent gets a short envelope: an ID, a short start, total and returned bytes, a clear mark that it is shortened, and the next offset.
- It reads the rest by offset. Workers already read files this way, 1 to 16 KiB at a time (`worker/providers.rs`). It never sees a host path.
- Each read counts against a fixed number of pages and the run's limits, so a changing cursor cannot loop for ever.
- An agent names `path:line` or a saved ID instead of copying code. Core checks that the reader may see it.

## To decide in the design

- How long results are kept, and that they are left out of diagnostic exports.
- Whether one agent's result may be read by another with a narrower file scope. The safe default is no.
