# B1a follow-up · A finding without a task can be sent back

- **Status:** built by Codex on `codex/b1a-autonomy`, reviewed and tested on 2026-12-23. Not committed.
- **Desktop:** built. The person opens a task and sends the finding to it. With an older Core the run page says it cannot be sent.

## Problem

In a run with a profile, a `must_fix` finding whose `task_id` names no task is kept, and Core opens a correction gate for the person. `v1.send_correction` then accepts only findings whose `task_id` equals the chosen task. No request can match, so the person can only cancel the run.

## Change

1. At a correction gate, a finding whose `task_id` names no task of the current graph may be sent to **any one task the person chooses**. Findings that do name a task keep today's rule.
2. The person's request is the only source of the choice. Core never picks a task for such a finding, and it still never corrects it by itself.
3. The chosen task keeps its frozen worker, files and grants. The round count, the run budget and invalidation of later tasks stay as they are.
4. `correction_requested` keeps its shape. Its `task_id` is the chosen task. Replay must accept it and give the same result after a restart.
5. `v1.health.autonomy_capabilities` gains `"assign_findings":true`, so the desktop knows. Its `version` stays 1.
6. Runs without a profile do not change, in behaviour or stored bytes.

## Tests, written first

- The `autonomy-unroutable` double: the gate opens, the person sends F1 to task `a`, the review runs again and the run reaches the candidate gate.
- A gate with F1 (no task) and F2 (task `b`): F1 can go to `a` or `b`; F2 sent to `a` is refused.
- Unknown task, unknown finding, duplicates and a stale version are still refused.
- Restart after the decision replays it once. A forged journal row that sends F2 to `a` is still refused.

## Also in the K1 worktree (done)

`native/IPC.md` and `native/LEAD-DISCOVERY.md` say a list record holds "its folder and counts". It holds the folder only. Correct the text, not the code. Tick the finished steps in `K1-lead-reads-project.md`.
