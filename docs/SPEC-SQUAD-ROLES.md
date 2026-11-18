# SPEC — new kinds of roles in the squad (specialist reviewers, designer)

Status: approved (2026-11-18). The user took every recommendation in §7:
- D1: reviewers run one after another, stopping at the first NEEDS_FIX.
- D2: `reviewer-ui` runs only on UI tasks.
- D3: specialists are named per task in the plan.
- D4: omni ships template roles, and users may write their own.

Nothing here is coded yet.

**Gate before coding.** All three of these must be done first:
- LANDING-4 VERIFIED in one session;
- M3 (change a model at any time) checked in a live session;
- the orphaned-daemon fix (P8 open item 1).

Grounding. Orca (`stablyai/orca`) has no framework for agent role types; it runs one agent per workspace. This spec builds on omni's own pieces:
- the role files, pipeline and skill catalog;
- the single independent reviewer (SPEC-SQUAD-P5 §2);
- the isolated worker machinery;
- the Role Binding editor and its apply.

## 1. What the user wants

1. **A second reviewer with its own focus.** For example `reviewer-ui`, which checks layout, responsiveness, accessibility and visual quality, next to the code reviewer. Each has its own CLI, model and skills.
2. **A designer.** It produces a design brief, and mockups when useful, before the worker codes. The worker builds from it, and `reviewer-ui` checks the result against it.
3. **More of the same later**, without engine work each time: a security reviewer, a test writer, a docs writer.

## 2. What exists today

| Piece | Today | Blocks new roles because |
|---|---|---|
| Role files `.omni/squad/roles/*.yaml` (`lib/squad/roles.js`) | Loads every file. Requires orchestrator (`1`), worker (`1..N`), reviewer (`0..1`). | Nothing says what a fourth role *does*: the schema has no kind. |
| Binding `.omni/squad.local.json` (`lib/squad/bindings.js`) | `roles: { orchestrator, worker[], reviewer }`, strict | No slot for any other role. |
| Pipeline (`lib/squad/pipeline.js`) | `assertEngineSupports` accepts exactly spec → plan → scout → implement → review → qc → integrate. qc goes to the orchestrator or the reviewer. | No phase can name another role. |
| Skill catalog (`lib/squad/skills-catalog.js`) | `roles.<id>` accepts any defined role. A phase's skills go to its one holder. | A phase cannot have two holders. |
| Independent QC (`lib/dual/reviewer-qc.js`, daemon review loop) | One `reviewerConfig`. Per task one `qcReview` slot. Events `qc.review.started/completed/failed` without a reviewer id. | A second verdict would overwrite the first. |
| Worker tasks (isolated runner, capability) | A plan task names `worker: worker-N`; extra workers are probed at plan registration (`details.workers[id]`). | The worker prompt, skills and kind are the same for every worker. |
| omni ui (state, editor, apply, M3 change requests) | Role ids are `orchestrator`, `reviewer`, `worker-N` (regexes in `binding-changes.js`, `binding-apply.js`, contracts). | Other ids are refused. |

## 3. Concept: every new role is an instance of an engine **kind**

The engine stays with a small, fixed set of kinds that it knows how to run safely. A project can define any number of roles of the reviewer and specialist kinds:

| Kind | Runs | Writes | Existing machinery reused |
|---|---|---|---|
| `orchestrator` | the interactive pane | the project, through omni tools | unchanged; exactly one |
| `worker` | isolated attempts of plan tasks | the task's `allowed_files`, through the fence | unchanged |
| `reviewer` | read-only review of a released attempt in qc | nothing (a verdict) | `runReviewerQc`, generalised to N reviewers (§4) |
| `specialist` | isolated attempts of plan tasks that name it | the task's `allowed_files` | the worker machinery with its own prompt, skills and model (§5) |

A role file gains three keys:

```yaml
schema_version: 1
id: reviewer-ui
kind: reviewer            # orchestrator | worker | reviewer | specialist
description: Reviews UI changes — layout, responsiveness, accessibility, visual polish.
focus: |                  # added to that role's prompt, after omni's own rules
  Judge the change as a UI reviewer: layout at 320/390/768/1280/1920, contrast, focus order,
  reduced motion, consistency with the design brief when one is in context.
applies_to:               # optional; reviewer kind only. Absent = every task.
  files: ["**/*.html", "**/*.css", "src/components/**"]
  ui: true                # tasks whose QC measures the UI (F17 `ui_measure`)
cardinality: "0..1"
phases: []
permission: read-only
requires: [headless]
root: isolated
```

- **Kind.** `kind` defaults to the id for the three built-in roles, so existing projects keep working unchanged.
- **Prompt.** `focus` is data placed in the prompt. It never replaces omni's contract text, such as the verdict schema or scope rules.
- **Templates.** omni ships template role files that are inactive until bound: `reviewer-ui.yaml`, `reviewer-security.yaml`, `designer.yaml` and `test-writer.yaml`. Users may add their own files of kind `reviewer` or `specialist`.

## 4. R1 — several reviewers in qc

- **Binding.** A new optional map: `roles.extra: { "<role-id>": Slot }`, e.g. `"reviewer-ui": { runtime: "claude", model: "opus", effort: "high" }`. The legacy `roles.reviewer` stays and is the role `reviewer`. Old bindings validate unchanged.
- **Pipeline.** The qc phase may list several reviewers:

  ```yaml
  - { id: qc, role: reviewer, reviewers: [reviewer, reviewer-ui], on_needs_fix: implement, max_corrections: 3 }
  ```

  `assertEngineSupports` accepts `reviewers` only on qc, and only with roles of kind reviewer.
- **Order** (decision D1). Reviewers run one after another, in the listed order, and stop at the first NEEDS_FIX or REJECT. This avoids paying for a UI review of a change the code reviewer already sent back. Each applicable reviewer must APPROVE before command QC.
- **Applicability** (decision D2). A reviewer whose `applies_to` does not match the task is recorded as skipped, with the reason. A backend task never pays for a UI review. A UI reviewer's evidence includes the F17 UI-runner measurements and screenshots when they were taken. Today `ui_measure` is a parameter of `quality.execute`, which runs after the reviewers, so R1 also moves the measurement before the reviewers for tasks that a UI reviewer applies to.
- **Ledger.**
  - `qc.review.*` events gain an optional `reviewer` (role id); when absent it means `reviewer`, so old journals replay.
  - A new event `qc.review.skipped` records a reviewer that does not apply.
  - The reducer keeps `task.qcReviews[roleId]` for each attempt.
  - `task.qcReview` stays as the aggregate: APPROVE when every applicable reviewer approved, otherwise the first blocking verdict. Every existing reader keeps working.
  - Each reviewer has its own `max_turns` budget, taken from its role file.
- **Settlement.** One rejection per attempt carries the blocking reviewer's findings, verbatim, with ids prefixed by the reviewer (`qc-ui-2-1`). One correction follows, as today.
- **Skills.** `skills.yaml` gets `roles.reviewer-ui: [...]`, for example `frontend-ui-engineering`, `high-end-visual-design` and `browser-testing-with-devtools`. The qc phase skills go to every reviewer: a phase may now have several holders. `skills:doctor` flags overlaps between reviewers, as it does between roles today.
- **omni ui.**
  - Each extra reviewer becomes a sidebar role, with a chip and Models (M4), and an editor tab.
  - In the editor, "Thêm vai" lists the role files that are not bound yet. Binding one adds it to `roles.extra`, and to the qc `reviewers` list when you confirm. Unbinding a reviewer follows the topology rules of the binding apply: not while a task runs.
  - M3 change requests and message recipients accept any bound role id.

## 5. R2 — specialists (designer, test writer)

**Decision D3: a specialist is task-level, not a fixed phase.** The orchestrator's plan names the specialist on the tasks that need it. A specialist task is an ordinary isolated task, so isolation, the write fence, harvest, QC and integration are reused unchanged:

```yaml
- task_id: LANDING-5a
  role: designer                  # a role of kind specialist (default: the task's worker)
  goal: Design brief and mockup for the pricing section
  allowed_files: [design/pricing.md, design/pricing.svg]
- task_id: LANDING-5b
  worker: worker-1
  depends_on: [LANDING-5a]
  context_files: [design/pricing.md, design/pricing.svg]
  goal: Build the pricing section from design/pricing.md
```

- **Capability.** A specialist is probed at plan registration like an extra worker: `details.workers[roleId]`. M3 model changes apply at its next attempt, through the same capability key.
- **Prompt and skills.** The prompt is the worker contract plus the role's `focus`. Skills come from `roles.designer`.
- **Review.** A designer's handoff is reviewed by the reviewers that apply to it. For `design/**`, that means `reviewer-ui` with `applies_to.files` including `design/**`. The usual QC then integrates it, so the brief lands in the project and the dependent task can read it.
- **Planning.** The orchestrator learns the available specialists from the binding, through the omni plan tool's role list, and picks them per task. A plan naming an unbound role is refused at registration with the list of bound roles.

## 6. Order of work and tests

Each step is a commit with `node:test` cases that fail before it, and must be green in both the normal and the loaded `npm test`.

1. **R0 — kinds and slots.**
   - Role `kind` / `focus` / `applies_to`.
   - Binding `roles.extra`.
   - Role-id validation widened in contracts, M3 changes, binding apply and UI state.
   - Templates shipped, inactive.
   - Tests: old projects load unchanged; an unknown kind is refused; an extra role binds and shows in `/api/state`.
2. **R1 — several reviewers.**
   - Pipeline `reviewers`, sequential runs, `qc.review.skipped`, `qcReviews`, aggregate verdict, findings prefixed by reviewer, skills to every holder.
   - Tests:
     - code APPROVE then UI NEEDS_FIX → one correction carrying UI findings;
     - a backend-only task skips `reviewer-ui`;
     - old journals replay;
     - the review budget applies per reviewer.
3. **R1 UI.**
   - "Thêm vai" from the available role files, extra roles in the sidebar, chips and editor tabs.
   - Tests: routes and the editor helpers; a browser check on a temp project.
4. **R2 — specialists.**
   - Plan task `role`, registration probe, prompt with `focus`, the role's skills.
   - Tests:
     - the designer task runs isolated with its own model and skills;
     - the dependent worker sees the integrated brief;
     - an unbound role in a plan is refused.
5. **Live check.** In omni-p8-test or a fresh project: one UI task reviewed by `reviewer` and `reviewer-ui`, and one design → build pair.

## 7. Decisions (approved 2026-11-18: the recommended option each time)

- **D1.** Reviewers run in order and stop at the first NEEDS_FIX (cheaper, recommended), or all run every time (more findings per round).
- **D2.** `reviewer-ui` runs only on UI tasks, by file globs or UI measurement (recommended), or on every task.
- **D3.** Specialists are named per task by the plan (recommended), or every task gets a fixed design phase.
- **D4.** omni ships template roles (reviewer-ui, reviewer-security, designer, test-writer) that you bind in the UI (recommended). Users can also write their own role files of kind reviewer or specialist.

## 8. Not in scope

- New kinds beyond those four.
- Roles messaging each other directly: all hand-offs stay artifacts and verdicts, as in orchestration-patterns.
- A second orchestrator.
- Per-role pipelines.
- Cost budgets per role. Only turn budgets exist today.
