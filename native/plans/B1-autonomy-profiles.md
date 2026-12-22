# B1 · Autonomy profiles and approval consolidation (design)

- **Status:** design approved by the owner on 2026-12-20, with D1–D4 as recommended. No code yet.
- **Core work order:** [B1A-autonomy](core/B1A-autonomy.md), 2026-12-22. It lists where the current code needs more than this design assumed.
- **Source:** research roadmap item `B1` (`guides/upgrade-roadmap-agent-reference.md` on branch `research`), checked against `main@81e3801b`.
- **Owners:** Core contract and enforcement go to the Core agent (Codex) after Phase A. The SwiftUI picker, badge and settings go to the desktop agent.

## 1. Problem

A full interactive run asks the person to decide at up to eleven points, and turning features on takes more flags than one run needs. Each feature was added behind its own opt-in: `interactive`, `manual_recovery`, `interactive_questions`, `execution_policy`, quota policy and tools. Solo daily coding pays that cost on every run.

B1 groups these choices into three named profiles chosen once per project, overridable per run, and frozen into the run. A profile changes only:
- which optional features start on;
- which routine in-scope decisions Core may take by itself.

A profile never relaxes a Core security invariant.

## 2. Owner decisions this design keeps

- **No default run budget** (2026-12-19). The research text says budgets are "always active". This design does not do that. No profile sets `run_budget`; the person still adds one per run as today. Where a profile lets Core act without asking, a fixed round cap bounds that action instead of a call budget (§5).
- **Never default to full access.** Even the most autonomous profile keeps the four fixed human decisions (§4).
- **Chat never authorizes.** Lead chat, worker text and project files cannot change a profile, grant a permission or approve a gate. This is already the rule in P7, P8, P10 and P12, and B1 keeps it.

## 3. Profiles

| Profile | For | Behaviour |
| --- | --- | --- |
| `strict` | Unfamiliar repos and first runs | Every decision is asked; manual recovery and Lead questions are on. This is today's behaviour with every safety opt-in enabled. |
| `balanced` (default for new projects) | Daily work in a known repo | Asks for the design and team, the plan, and the final candidate. Routine recovery and a bounded automatic fix of review findings happen without asking. |
| `trusted_local` | Owner's own repos, sandboxed editors only | As `balanced`, plus Core may accept a Lead replan that stays inside the approved grants, and may wait for a quota reset. Requires `workspace: isolated`. |

A run that does not name a profile, which includes every run and stored job that exists today, keeps its current behaviour exactly. No existing run or digest changes meaning.

## 4. Decisions that no profile removes

These stay human in every profile, and Core rejects any policy that tries to remove them:

1. **Design and team.** On the Lead Discovery path, approving the design digest and submitting the team preview.
2. **Plan approval** (`approve_plan`): the versioned plan gate.
3. **Final candidate** (`decide_candidate`): accept or reject the tested result.
4. **Anything that leaves the sandbox:**
   - applying, exporting, committing, pushing or opening a PR (still terminal-only per P3);
   - each P12 tool call (see §6, decision D3);
   - paid APIs, credentials and sign-in;
   - file grants outside the approved write sets.

The person's own actions stay theirs in every profile: steering (`decide_steering`), stop, cancel and pause.

## 5. Gate inventory and per-profile behaviour

"Ask" means the gate opens exactly as today. "Core" means Core records the same decision event as a human would, with `decided_by: "profile"` and the profile name, so the journal shows who decided.

| # | Decision point | Today | `strict` | `balanced` | `trusted_local` |
| --- | --- | --- | --- | --- | --- |
| 1 | Design approve and team submit (Discovery) | Two separate steps | Ask, two steps | Ask, **one screen** where Core allows it (A1 below); otherwise two steps | Same as balanced |
| 2 | P8 clarification questions | Off unless `interactive_questions` | On (ask) | Off | Off |
| 3 | Plan gate | Ask | Ask | Ask | Ask |
| 4 | P14 memory selection | Person picks note versions | Person picks | Current versions preselected and shown; person can untick | Same as balanced |
| 5 | Recovery after a worker failure | Automatic unless `manual_recovery` | Manual (ask) | Automatic (today's default) | Automatic |
| 6 | Review NEEDS_FIX correction | Ask: pick findings | Ask | **Core**: sends every `must_fix` finding, at most **2 rounds**; then ask | Core, at most 2 rounds; then ask |
| 7 | P13 replan between waves | Ask | Ask | Ask | **Core**, only when the replan stays inside the grants: same workers, union of write sets unchanged or smaller, reviewer unchanged, no new tools. Otherwise ask. |
| 8 | P10 steering | Person proposes, then decides | Ask | Ask | Ask |
| 9 | P11 quota wait | Off | Off | Off | On, with a wait bound the person sets once per project; no default value |
| 10 | P12 tool call | Ask per call, at most 3 | Ask | Ask | Ask (see D3) |
| 11 | Worker question escalated to the person | Ask | Ask | Ask | Ask |
| 12 | Final candidate | Ask | Ask | Ask | Ask |

**Result against the B1 definition of done** (3 workers, `balanced`, nothing fails):
- New Run path: plan and final, 2 decisions, which meets "≤ 2".
- Lead Discovery path: design and team, plan, and final, 3 decisions (4 if A1 fails). Design review exists to keep private details out of shared material, so this design does not fold it into plan approval. The DoD is measured on the New Run path, and D1 asks the owner to confirm that.

**A1 · Assumption for Codex to confirm (row 1).** The one-screen step needs Core to preview the team against a design digest in the same confirmation, approving the design and then submitting the team. If Core requires the approval to be persisted before it builds the team preview, the app keeps two steps and the Discovery path counts 4 decisions.

**Round cap on automatic corrections (row 6).** Without a default budget, an automatic NEEDS_FIX loop needs its own bound. The cap is two automatic rounds per run, fixed by the profile and shown before the run. After that the correction gate opens for the person, exactly as today. If a run also has a `run_budget`, automatic rounds debit `max_auto_retries` as "Failed build or tests" already does.

## 6. Owner decisions (approved 2026-12-20 as recommended)

The owner approved every recommendation below: D1 accepted, D2 accept, D3 B1a without standing grants, and D4 accepted.


- **D1 · Definition of done.** Accept "≤ 2 decisions on the New Run path, 3 on Lead Discovery" as the B1 definition of done. (Recommended.)
- **D2 · Automatic correction in `balanced`.** Accept automatic `must_fix` corrections, capped at 2 rounds, in `balanced`. The alternative is to keep it `trusted_local` only. (Recommended: accept.)
- **D3 · Tool calls and "always allow in this project".** The research asks for "always allow in this project" on reviewed low-risk tool and policy decisions. P12 states the opposite as a security rule: an earlier grant cannot authorize an invocation, and each call needs its own decision.
  - Recommendation: B1 keeps per-call approval in every profile and ships without standing grants (**B1a**).
  - A later **B1b** could add revocable per-project grants for one exact read-only adapter, operation and binary hash, still capped at three calls per run. B1b needs its own security review and a P12 spec change, and only the owner can approve that.
- **D4 · Default for existing projects.** New projects default to `balanced`. Existing projects keep "no profile" (today's behaviour) until the person picks one. (Recommended; the alternative silently changes how existing repos behave.)

## 7. Core contract (Codex, after Phase A)

**Wire format**
- `execution_policy.autonomy`: `"strict" | "balanced" | "trusted_local"`.
- It is optional and omitted when absent. A null, unknown or malformed value fails validation, matching `run_budget`.
- A new capability `health.autonomy_capabilities.version == 1` lists the supported profiles and the correction round cap. Without that capability, the app sends no profile and shows "Core này chưa hỗ trợ mức tự chủ".

**Freezing**
- The profile is fixed before planning. It appears in the assembly digest, the job, the plan gate and `v1.execution_report`.
- Steering, replan, recovery, chat and tool results cannot change it. A child or retry run copies it only when the person's start request names it again.

**Ceiling inheritance**
- Every task, replacement, reassignment and replan-created task runs under the run's profile.
- A worker's permission can never exceed what its approved assignment grants.
- `trusted_local` without `workspace: isolated` is rejected at validation.

**Profile decisions**
- Each automatic decision writes the same event a human decision writes, plus `decided_by: "profile"`, `profile` and, for corrections, `round`.
- Core persists the decision before acting, as for human decisions.

**Expanding profiles into flags**
- At validation, Core expands a profile into the existing flags (`manual_recovery`, `interactive_questions`, quota policy), so no new code path bypasses the existing checks.
- An explicit flag the person also sent wins only when it is stricter than the profile.

**Tests**
- The DoD table rows, on CLI doubles.
- A legacy run without a profile, whose digests must stay byte-identical.
- Rejected policies: `trusted_local` without isolation, and a profile combined with a looser explicit flag.
- The correction cap: two automatic rounds, then a human gate.
- `trusted_local` replans: one inside the grants is accepted by Core; one that adds a write path asks.
- Restart while an automatic decision is pending must not double-apply.

## 8. Desktop work

- **Picker.** "Mức tự chủ: Chặt · Cân bằng · Tin cậy trên máy" in New Run and in the Lead Discovery team step. It shows the gate table above in short form, and shows the profile's rows on the plan gate.
  - New Run lives in `CoreNewRunSheet`, which Codex is editing. Coordinate before touching it.
- **Project default.** Stored in the app per project and sent explicitly with each run. Core stays the authority for the run.
- **Badge.** The shield badge on the Lead composer (left out of B2 Stage 1) shows the run's frozen profile.
- **Journal.** Decisions with `decided_by: "profile"` show in the thread and in the Subagents detail as "Tự quyết theo mức Cân bằng · vòng 1/2".
- **Settings in B1b only.** "Đã cho phép trong dự án" with a Revoke button for each grant.

## 9. Delivery

| Step | Scope | Who |
| --- | --- | --- |
| B1a-1 | Contract, validation, expanding profiles into flags, legacy byte-identity, health capability | Codex |
| B1a-2 | Automatic correction with round cap, `trusted_local` replan check, `decided_by` events | Codex |
| B1a-3 | Picker, plan-gate summary, badge, journal labels, one-screen design and team | Desktop |
| B1a-4 | DoD run on CLI doubles; one live run only with owner approval | Both |
| B1b | Standing tool grants, after D3 and a P12 security review | Not scheduled |

## 10. Out of scope

- Default call budgets.
- Auto-approving plans or candidates.
- Any Git mutation from the app.
- Profile changes during a run.
- Cross-project grants.
