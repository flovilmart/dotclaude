# Ticket workflow — full lane

Full lane only. Read this when config `lane` is `full` or the ticket has the label `full-pipeline`. It holds the steps that SKILL.md skips in the lean lane. Phase numbers are those of SKILL.md.

## Phase 2 — Spec gate (full lane)

**Full lane.** Delegate **spec-challenger** with: the issue (title, description, all comments, attachment list), the repo profile, the worktree path. Stop turn.

## Phase 3 — Plan and challenge (full lane)

**Full lane.**

1. Run the plan workflow and stop your turn:
   ```
   Workflow({ scriptPath: "<home>/.claude/workflows/plan.js",
              args: { ticket, worktree, spec, profile, baseBranch: <gitBranchName>, branchPattern: <slice_branch_pattern>, maxRounds: 1 } })
   ```
   It runs slice-planner, then design-challenger with one revision round, and returns `{ status, plan, review, rounds, reports }`.
2. On the result:
   - `APPROVED`: store `plan.report` and the slice table in the state file (status `todo` per slice). Go to **Plan approval and sub-issues (both lanes)** in `SKILL.md`.
   - `NEEDS_HUMAN` with `openQuestions`: treat them like a clarification round (Phase 2 mechanics: comment, label, message), then re-run the workflow with the answers appended to `spec`.
   - `NEEDS_HUMAN` for any other reason, or `FAILED`: read `reports`, decide, and either re-run with an adjusted brief in `args` or escalate with the exact reason.

## Phase 4 — Run the subtask workflow (full lane)

**Full lane: run the subtask workflow** and stop your turn:
```
Workflow({ scriptPath: "<home>/.claude/workflows/subtask.js",
           args: { ticket, branch, base: <previous subtask branch or default branch>, worktree,
                   slice: <slice details from the plan / sub-issue>, spec, profile, flag,
                   security: <security_review == always, or auto and slice.security>, smoke: <smoke_test == always, or auto and slice.smoke>,
                   maxRounds: <max_fix_rounds>, targetLines: <slice_target_lines>, fastModel: <fast_model>, verifyModel: <verify_model>, verifyScope: <verify_scope> } })
```
It runs implementer → code-challenger (fix rounds) → verifier (fix rounds, size measured) → security-reviewer and smoke-tester in parallel (fix rounds) → code-challenger again on any fix made after the first review, every agent with a four-part brief, and returns one result:

- `READY`: `commits`, `rounds`, `security`, `smoke`, `reports`, plus the validation packet's inputs: `coverage` (criterion → test), `smokeCriteria` and `smokeEvidence`, `uncertain` and `deviations` (what the owner should check first), `carried` (SHOULD and NIT findings still open), `changedLines`. Go to **Ship**.

  `carried.should` and `carried.nits` never start a run: they go in the validation note's **Open findings** only. Only a finding that is security, data loss, or an acceptance criterion without a test is fixed at once, and it is already BLOCKING. `deviations` may say the slice went over `targetLines`: say the real number in the note and ship.
- `BLOCKED` (`question`, `stage`): the implementer needs a human decision. Comment on the sub-issue with the precise question, message the dispatcher, mark `blocked`, end turn. On the answer, re-run the workflow with the answer appended to `slice` (use `resumeFromRunId` so finished stages replay from cache).
- `NEEDS_HUMAN` (`reason`, `stage`, `open`): a gate stayed red after `max_fix_rounds`, or a worker reported `MISALIGNED`. Decide: adjust the brief in `args` and re-run, or escalate with the exact `open` findings or failures. Never ship a draft past an open BLOCKING security finding.
- `FAILED`: an agent returned nothing (API error). Re-run once with `resumeFromRunId`; then escalate.

## Saved workflows

In the **full lane**, two steps are deterministic and run as **saved workflows** instead of hand-dispatched subagents: the plan (`~/.claude/workflows/plan.js`) and each subtask's inner loop (`~/.claude/workflows/subtask.js`). Call them with the `Workflow` tool and `scriptPath` set to the absolute path (expand `~`). A workflow runs in the background and wakes you with one structured result, so you stay free; the scripts build the four-part brief for every agent from the `args` you pass. Record each run id in the state file: `Workflow({scriptPath, resumeFromRunId})` replays finished stages from cache after a crash.
