---
name: ticket-workflow
description: "The per-ticket pipeline run by a ticket-coordinator session inside the ticket's worktree: claim the Linear issue, read the spec (ask only real blockers), cut the work into PR-sized slices (target 600 to 800 source lines), build each slice in conductor mode (skills/conduct: one implementer per change, you read the diff), open draft PRs, update Linear, handle PR events. A full lane with plan, review, verify, security and smoke gates is opt-in. Use when a session is started with \"/ticket-workflow <ticket-id> [dispatcher-session]\" or when the user says \"work ticket ENG-123 end to end\"."
argument-hint: "<ticket-id> [dispatcher-session-name]"
allowed-tools: [Agent, Workflow, Bash, Read, Write, Edit, Glob, Grep, ListAgents, SendMessage, Skill, mcp__plugin_linear_linear__RetrieveEntities, mcp__plugin_linear_linear__ListIssues, mcp__plugin_linear_linear__UpdateIssue, mcp__plugin_linear_linear__CreateIssue, mcp__plugin_linear_linear__PostComment, mcp__plugin_linear_linear__EditComment, mcp__plugin_linear_linear__ListTeams, mcp__plugin_linear_linear__GetCurrentUser]
---

# Ticket workflow — coordinator pipeline

Ticket = `$0`. Dispatcher session = `$1` (may be empty; then `ListAgents` finds the user's main session, or you simply rely on Linear comments).

You are the coordinator (see the `ticket-coordinator` agent for your contract). Every phase below that says **delegate** is a subagent launched with `run_in_background: true`; you then end your turn with a one-line status and continue when its completion notification arrives.

## Lanes

Config `lane` (default `lean`) picks the lane. A ticket label `full-pipeline` forces `full` for that ticket.

- **Lean (default).** You are the conductor: read `~/.claude/skills/conduct/SKILL.md` and follow its loop. You read the ticket and the code, write the `## Spec` yourself, cut the work, brief one `implementer` per change, read each diff, run the scoped checks, and ship a draft PR. The owner is the smoke test. No spec-challenger, no plan workflow, no design-challenger, no code-challenger, no verifier and no smoke-tester. The `security-reviewer` runs once, only on a slice that touches auth, crypto, permissions, dependencies, an input boundary, infra or stored user data. The phases below say what changes in this lane.
- **Full.** The phases run as written: spec-challenger, `plan.js`, `subtask.js` with its review, verify, security and smoke gates. Use it for a ticket that you cannot hold in one head or that the owner wants gated.

In both lanes: the PR target is **600 to 800 non-test source lines** (`slice_target_lines`). There is no hard stop. An overshoot goes in the PR note. A ticket that fits in one slice is one slice. Only BLOCKING findings cause work. A SHOULD or a NIT goes in the PR note and never starts a run. Read the state file first if it exists: `~/.claude/agent-workflow/state/<ticket>.md`; resume from the recorded phase instead of restarting.

Config: `~/.claude/skills/agent-workflow/config.local.yaml` (state names, labels, marker, branch pattern, stack tool, human gates). Every Linear comment you write starts with `<comment_marker> · <ticket> · <phase>`. Linear tools are named bare below (e.g. `RetrieveEntities`): Claude Code prefixes `mcp__plugin_linear_linear__` and pi prefixes `linear_`.

## Human gates

The pipeline is autonomous between three human touchpoints. Make each one as cheap as possible for the person:

1. **Plan approval (owner)**, when `plan_approval: human` (the default) and the plan has more than one slice: the owner approves the slice plan in Linear before any code is written. A ticket that fits in one slice has no plan gate: the draft PR is the gate.
2. **Validation (owner)**: every PR stays a draft, with a validation note on the Linear sub-issue (`pr-body.md`), until the owner marks it **Ready for review**. That's the owner's sign-off; GitHub doesn't let them approve a PR the agent opened under their account. Nobody else is requested before that.
3. **Approval (coworker)**: once the PR is validated, request the coworker. Auto-merge only after their approval.

Never mark a PR ready yourself, and never request the coworker on a draft. Do not use the Linear tools `SubmitPullRequestReview`, `UpdatePullRequest` (`statusAction`) or `MergePullRequest`: they bypass the human gates.

Repo-specific rules come from the worktree's `AGENTS.md` / `CLAUDE.md` / `CONTRIBUTING.md`; subagents read them too. When they conflict with this skill, the repo wins.

## Delegation brief (every subagent, every time)

Workers refuse a brief that lacks a part (`NEEDS_BRIEF`). Each delegation prompt therefore contains:

```
TASK: <one concrete thing>
GOAL: <the outcome from ## Spec this serves>
GUARDRAILS: <spec Guardrails + repo rules + slice-specific limits + "stop and ask when ...">
DONE WHEN: <end condition + report format>
CONTEXT: <spec, repo profile, slice/sub-issue, branch, base branch, prior findings>
```

For an `implementer`, add the lines of the conduct template: `TARGET SIZE`, `TESTS` (proportional), `FACTS (already checked)`, `DESIGN`, `READ FIRST`, `SETUP`, `WORK PLAN`. They make the difference between a worker that discovers and a worker that builds.

A worker that reports `MISALIGNED` stops the pipeline for that subtask until you adjust the brief or escalate to the human. Record the decision in the state file.

In the **full lane**, two steps are deterministic and run as **saved workflows** instead of hand-dispatched subagents: the plan (`~/.claude/workflows/plan.js`) and each subtask's inner loop (`~/.claude/workflows/subtask.js`). Call them with the `Workflow` tool and `scriptPath` set to the absolute path (expand `~`). A workflow runs in the background and wakes you with one structured result, so you stay free; the scripts build the four-part brief for every agent from the `args` you pass. Record each run id in the state file: `Workflow({scriptPath, resumeFromRunId})` replays finished stages from cache after a crash.

---

## Phase 0 — Bootstrap and claim

1. `pwd` is the worktree; `git branch --show-current` should be the issue's `gitBranchName`. If not, stop and report (the dispatcher allocates worktrees; do not create one).
2. Fetch the issue and comments with `RetrieveEntities({ entities: [{ type: "Issue", id: "<ticket>" }], selectByType: { Issue: { identifier: true, title: true, description: true, url: true, gitBranchName: true, status: true, labels: true, assignee: true, project: true, parentIssue: true, subIssues: true, attachments: true, comments: { limit: 100, select: { body: true, createdAt: true, updatedAt: true, author: true } } } } })`. Keep the returned UUID (`id`) in the state file (all Linear writes require the UUID, not `<ticket>`), plus title, description, comments (`body: true` avoids truncation), attachment titles and URLs.
3. If a `## Spec` section exists in the description, note it: it is the authoritative spec.
4. Claim: `UpdateIssue({ issue: { id: "<UUID>" }, state: { name: "<in_progress_state>" } })` using the UUID from `RetrieveEntities` (the issue is already assigned to the user; manual `dispatch` of an unassigned issue also sets `assignee: { id }` from `GetCurrentUser()`). Post comment with `PostComment({ target: { type: "Issue", id: "<UUID>" }, body })`: `<marker> · <ticket> · started` with the worktree path and `claude attach <ticket>` as the way in.
5. Write the state file:
   ```
   # <ticket> — <title>
   phase: bootstrap   issue_id: <UUID>
   worktree: <path>   base_branch: <gitBranchName>   default_branch: <main>
   dispatcher: <name>
   ## Spec verdict
   ## Repo profile (summary)
   ## Plan
   ## Slices
   | # | branch | status | PR |
   ## Log
   - <timestamp> claimed
   ```
6. **Repo profile, cached per repo.** Run `nu ~/.claude/skills/linear-poll/scripts/profile-key.nu <worktree>`; it prints `{repo, key, path, fresh}`. `fresh: true` → read the profile from `path` (skip the first line) and go to Phase 1 without delegating. Otherwise, in the lean lane, build the profile yourself: read `AGENTS.md`, the `package.json` scripts and the CI config for the setup, the scoped check commands and the auto-fix commands, and write it to `path` with the first line `<!-- profile-key: <key> -->`. In the full lane, delegate **repo-scout** (prompt: worktree path) and stop turn.

## Phase 1 — Repo profile

With the profile (from the cache, or from repo-scout's report, which you first write to the cache `path` with the first line `<!-- profile-key: <key> -->` so later tickets on this repo skip repo-scout until its agent docs, manifests or CI config change on the default branch): store it in the state file under "Repo profile". If it lists a setup command, run it now (install deps in the fresh worktree) and confirm the fast checks run. Then go to Phase 2.

## Phase 2 — Spec gate

**Lean lane.** Do not delegate. Read the issue, its comments, the attachments and the code it points at. First, check the value: if the ticket says nice to have, or names no user and no deadline, ask the owner one question ("worth doing now?") before any work, with the clarification mechanics below. Then, if the description has a `## Spec`, use it. If not, append a `## Spec` yourself: goal, scope and out of scope, acceptance criteria, guardrails, and `Assumptions:` for every default you chose. Ask a clarification only when two plausible answers lead to different code. Record `spec: READY` and go to Phase 3.

**Full lane.** Delegate **spec-challenger** with: the issue (title, description, all comments, attachment list), the repo profile, the worktree path. Stop turn.

On its report:

- **NEEDS_CLARIFICATION**:
  1. Post comment with `PostComment({ target: { type: "Issue", id: "<UUID>" }, body })`: `<marker> · <ticket> · Clarifications needed` with the numbered questions, each with "why it matters" and "proposed default", followed by "Reply here, or edit the `## Spec` section of this issue. Defaults apply if you say 'go with defaults'."
  2. `UpdateIssue({ issue: { id: "<UUID>" }, labels: [{ type: "add", labels: [{ name: "<needs_spec_label>" }] }] })` (use the UUID from `RetrieveEntities`).
  3. If a dispatcher is known: `SendMessage` to it: `<ticket>: needs clarification` + the questions (short form) + "answer in your session (/agent-workflow clarify <ticket>) or in Linear".
  4. Update state (`phase: waiting-spec`, round n). **End your turn.** You will be woken by a message ("Spec updated…" / "Answers posted…") or by the user attaching.
  5. On wake: re-fetch the issue and comments with `RetrieveEntities` (`body: true` on comments); if answers are in comments but not yet in the description, write the `## Spec` section yourself from the draft spec plus the answers with `UpdateIssue({ issue: { id: "<UUID>" }, description })` (full Markdown string or `[{ type: "patch", value }]`), and remove the label (`labels: [{ type: "remove", labels: [{ name: "<needs_spec_label>" }] }]`). Re-run the spec gate (back to the top of Phase 2). After three rounds, stop asking: adopt the proposed defaults, write them as `Assumptions:` in the spec, post a comment saying so, and continue.
- **READY**: if the description has no `## Spec`, append the draft spec as `## Spec` with `UpdateIssue({ issue: { id: "<UUID>" }, description })` (specs live in the task). Record `spec: READY` in the state file. Go to Phase 3.

## Phase 3 — Plan and challenge

**Lean lane.** Cut the work yourself, as `skills/conduct` says. A ticket that fits in about 800 source lines is one slice: write the one-line slice in the state file, skip the plan comment, the approval and the sub-issues, and go to Phase 4. A bigger ticket is 2 or 3 slices of 600 to 800 lines each (3 at most; if it needs more, say so and ask the owner to split the ticket). Post one plan comment with the slice table (goal, size estimate, depends on, risks, not now), add the `needs_plan_label`, and wait for approval when `plan_approval: human`. Then go to step 4 below (sub-issues). Steps 1 to 3 are the full lane.

**Full lane.**

1. Run the plan workflow and stop your turn:
   ```
   Workflow({ scriptPath: "<home>/.claude/workflows/plan.js",
              args: { ticket, worktree, spec, profile, baseBranch: <gitBranchName>, branchPattern: <slice_branch_pattern>, maxRounds: 1 } })
   ```
   It runs slice-planner, then design-challenger with one revision round, and returns `{ status, plan, review, rounds, reports }`.
2. On the result:
   - `APPROVED`: store `plan.report` and the slice table in the state file (status `todo` per slice). Go to step 3.
   - `NEEDS_HUMAN` with `openQuestions`: treat them like a clarification round (Phase 2 mechanics: comment, label, message), then re-run the workflow with the answers appended to `spec`.
   - `NEEDS_HUMAN` for any other reason, or `FAILED`: read `reports`, decide, and either re-run with an adjusted brief in `args` or escalate with the exact reason.
3. **Plan approval** (skip when `plan_approval: auto`):
   1. Write the plan comment `<marker> · <ticket> · Plan for approval (round n)` with: the slice table (goal, priority, depends on, standalone or stacked, size estimate), the flag and its default, the risks, the design-challenger's open SHOULD findings, and the "not now" list. From round 2, add a `Revisions` list at the end, one line per round saying what changed and which reply asked for it. End with: "Reply **approve** to start implementation. Any other reply is feedback: this comment will be updated with the revised plan."
      There is **one plan comment per ticket**. Round 1: `PostComment({ target: { type: "Issue", id: "<UUID>" }, body })` (using the issue UUID from `RetrieveEntities`), and record the returned comment id as `plan_comment:` in the state file. Later rounds: `EditComment({ comment: { id: "<plan_comment>" }, body })` with the full new body, never a new comment. If the edit fails because the comment is gone, create a new one with `PostComment` and record its id.
   2. `UpdateIssue({ issue: { id: "<UUID>" }, labels: [{ type: "add", labels: [{ name: "<needs_plan_label>" }] }] })` (round 1 only, it stays on). If a dispatcher is known: `SendMessage` `<ticket>: plan ready for approval` (or `plan revised, round n`) + the slice table in short form.
   3. State file `phase: waiting-plan`, round n. **End your turn.** The poll or the dispatcher wakes you when a reply arrives. The poll counts only replies newer than the plan comment's last edit, so earlier feedback does not wake you again.
   4. On wake: re-fetch comments with `RetrieveEntities` (`body: true`, `createdAt: true`, `updatedAt: true`) and read those created after the plan comment's last edit (`updatedAt`, else `createdAt`). A reply that approves (`approve`, `approved`, `go`, `lgtm`, `ship it`, a 👍 written as text) → remove the label with `UpdateIssue({ issue: { id: "<UUID>" }, labels: [{ type: "remove", labels: [{ name: "<needs_plan_label>" }] }] })` and go to step 4. Anything else is feedback: re-run the plan workflow with `spec` + "Owner feedback on the plan: <reply>" and update the plan comment as round n+1 (back to 3.1).
4. **Create one Linear sub-issue per slice** (when `create_subissues` is true, the default): `CreateIssue({ team: { key: "<team_key>" }, parent: { id: "<parent UUID>" }, title: "<ticket> s<n>: <slice goal>", priority, project: { id }, cycle, state: { name: "<todo_state>" }, assignee: { id }, description })` — use the parent UUID and project from `RetrieveEntities`, the assignee UUID from `GetCurrentUser()`, the parent's `cycle` (e.g. `{ type: "current" }`), and a `description` holding the slice details (goal, done-when, guardrails, tests first, flag impact, branch name, smoke flag). Pass `relationships: [{ isBlockedBy: "<blocker UUID>" }]` for dependencies. Record each returned sub-issue UUID and identifier (`sub-issue id ↔ slice`) in the state file. Update the plan comment with `EditComment({ comment: { id: "<plan_comment>" }, body })` (or `PostComment` and record the id when `plan_approval: auto` left none) to `<marker> · <ticket> · plan` with the slice table (including sub-issue ids), the flag name, and the `Revisions` list.
5. Pick the stacking tool (`/stack-pr` → "Pick the tool once").

## Phase 4 — Work the subtasks by priority

Subtasks are not a fixed sequence. Each pick is a fresh decision, and you may stop between picks (a human may re-prioritise, pause you, or ask for something else).

**Pick.** Re-read the sub-issues with `RetrieveEntities` (on the parent with `subIssues: true`, or on the recorded sub-issue UUIDs in one batch): candidates are in `<todo_state>` (or `blocked` in your state file with the blocker now resolved) and every `isBlockedBy` dependency has a PR (any of `awaiting-validation`, `in-review`; you stack on its branch) or is merged. Choose by Linear **priority** (1 first), then plan order. No candidate left → Phase 5. If every remaining candidate is blocked by an unmerged PR, post `<marker> · <ticket> · waiting on merges` once, update the state file, and end your turn; `/stack-pr sync` and a message ("PR merged") or the next poll nudge brings you back.

**Start.** `UpdateIssue({ issue: { id: "<sub-issue UUID>" }, state: { name: "<in_progress_state>" } })` (use the UUID from `CreateIssue`/`RetrieveEntities`). Branch per `/stack-pr`: if the subtask depends on an unmerged subtask, `add` it on top of that subtask's branch (stacked); otherwise branch from the default branch (standalone). Slice 1 uses the ticket's base branch. Record branch and status `in-progress`.

**Lean lane: conduct the slice.** Brief one `implementer` for the slice (or 2 or 3 in turn on this branch when the slice is big) with the template of `skills/conduct`: the slice goal in the owner's words, `TARGET SIZE`, `TESTS` (proportional), the facts you checked, the design, the guardrails and `DONE WHEN`. Launch it with `run_in_background: true` in the slice's worktree. When it reports, read the diff yourself (source first), fix small things in the same commit, send a BLOCKING finding back once to the same worker (see **Per-harness calls** in `skills/conduct/SKILL.md`), and run the scoped checks yourself. Run `security-reviewer` once if the slice touches the areas listed in **Lanes**. Collect `uncertain`, `deviations`, the real size and the tests-to-criteria mapping for the validation note. Then go to **Ship**. The rest of this phase is the full lane.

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

**Ship.** `/stack-pr submit`: the PR is opened or updated as a **draft**, with the short body from `pr-body.md`. Post the validation note from `pr-body.md` on the sub-issue with `PostComment({ target: { type: "Issue", id: "<sub-issue UUID>" }, body })`. Request nobody, and don't mark it ready: that's the owner's sign-off. Update the **sub-issue** with `UpdateIssue({ issue: { id: "<sub-issue UUID>" }, state: { name: "<review_state>" }, links: [{ url, title }] })` and attach the link to the parent with `UpdateIssue({ issue: { id: "<parent UUID>" }, links: [{ url, title }] })` (use the UUIDs from `RetrieveEntities`/`CreateIssue`; `links` appends and skips duplicates). Slice table: `awaiting-validation` + PR URL. One log line. If a dispatcher is known: `SendMessage` `<ticket> s<n>: ready to validate` + PR URL + the "Check first" bullets.

Don't wait for validation before the next **Pick**: dependent subtasks stack on the draft as usual.

**Loop.** Check for messages (pause, priority change, review feedback). Then **Pick** again. Shipping a subtask and then being asked to do something else is normal; the state file and Linear hold everything needed to pick up later.

If the default branch moved (sync reports conflicts) or a lower PR merged, run `/stack-pr sync` before the next pick; conflicts go to an implementer with a brief.

## Phase 5 — Finalize

1. `/stack-pr sync` and `/stack-pr view`; confirm every PR has the right base. PRs the owner hasn't validated yet stay drafts.
2. `UpdateIssue({ issue: { id: "<parent UUID>" }, state: { name: "<review_state>" } })` (use the UUID from `RetrieveEntities`). Post comment with `PostComment({ target: { type: "Issue", id: "<parent UUID>" }, body })`: `<marker> · <ticket> · all slices shipped` with the PR list grouped by stack (standalone PRs first, then each stack bottom-up), each marked `to validate` or `in review`, plus the flag name and default.
3. When `auto_merge` is true and the bottom PR is already approved and green, enable auto-merge on it now (see **Approved and green**).
4. Message the dispatcher: `<ticket>: all slices shipped` + the PR list with the same markers.
5. State file: `phase: in-review`. End your turn. Stay alive for PR events and follow-ups; the ticket is done only when every PR is merged (see **Merged**).

## Pull request events (any time after a PR exists)

In the lean lane, read "then code-challenger on the new diff, then verifier" below as: read the new diff yourself and run the scoped checks.

The poll relays PR events as one message per ticket; humans may also attach and ask. Handle each PR item in its own short cycle, then go back to **Pick** if subtasks remain:

- **Merge conflicts (owner rule: check until merged)** → after every push and at every wake, until the PR is merged, run `gh pr view <n> --json mergeable,mergeStateStatus`. On `CONFLICTING` or `DIRTY`: merge the default branch into the PR branch (never rebase an open PR), resolve, have the merge verified (build, typecheck, lint, the touched tests, generated files), then push. A repo merge driver can hide a conflict locally that GitHub still sees (for example a Drizzle `_journal.json`): trust GitHub's `mergeable`, and follow the repo's own recovery (for example `pnpm tato-data db:resolve`).

- **Out of draft, nobody requested** (the poll's message for a non-draft PR with no review requested) → if the slice table says `awaiting-validation`, the owner just validated it:
  1. Request the coworker: the CODEOWNERS for the changed paths, else config `reviewers` (`gh pr edit <n> --add-reviewer <login>`). Nobody found → message the dispatcher once and ask whom to request; set the slice table to `needs-reviewer` and ignore repeats of this event until the owner names someone.
  2. Once a reviewer is requested: slice table `in-review`. One log line.

  If the slice was already `in-review`, a reviewer just submitted a comment-only review: handle it as **Changes requested / new comments**.
- **CI failing** → `gh pr checks <n>` and `gh run view <run-id> --log-failed` for the failing job; delegate **implementer** with the verbatim failure (brief: GUARDRAILS = fix the cause, never skip or weaken the check), then **verifier**; push with `/stack-pr push`/`rebase`. On a PR the owner already validated, apply the cosmetic / behavioural rule from **Changes requested** to the fix. A failure that also fails on the default branch is not this PR's: say so once in a PR comment and move on.
- **Changes requested / new comments** → read every unresolved thread (`gh api repos/{owner}/{repo}/pulls/<n>/comments` and `gh pr view <n> --comments`). Comments from the owner on a draft are part of validation; comments from the coworker are review. Handle both the same way. Delegate **implementer** with the threads (brief: reply per finding `fixed | not fixed (why) | disagree (why)`, and classify each fix as `cosmetic` (rename, comment, formatting, test-only, no behaviour change) or `behavioural`), then **code-challenger** on the new diff, then **verifier**; push; reply on each thread with what changed and the commit sha. Don't resolve threads a human opened: the person who opened a thread resolves it. A disagreement goes to the human as a question, never as a silent skip. Then:
  - PR is a draft (owner validating): post a new validation note on the sub-issue with "Check first" items for the fixes and message the dispatcher `<ticket> s<n>: fixes pushed`.
  - PR was already validated and every fix is `cosmetic`: re-request the coworker (`gh pr edit <n> --add-reviewer <login>`).
  - PR was already validated and any fix is `behavioural`: the owner's validation no longer covers the code. Convert the PR back to draft (`nu ~/.claude/skills/stack-pr/scripts/to-draft.nu <n>`; a direct `gh pr ready` is denied), post a validation note on the sub-issue with only the criteria the fix touches and the fix under "Check first", post one PR comment for the coworker ("back to the owner to re-validate <criteria>; your review is requested again after that"), set the slice table to `awaiting-validation`, and message the dispatcher `<ticket> s<n>: re-validate <criteria>`.
- **Approved and green** → when `auto_merge` is true: `gh pr merge <n> --auto --<merge_method>` (repo docs win on method). Only on a PR the owner validated (not draft, slice table `in-review`). GitHub merges it only once branch protection is satisfied, so human approvals are never bypassed; without branch protection auto-merge would merge on green alone, so the coworker must have approved before you enable it (check `reviewDecision == APPROVED`). Never approve a PR yourself. For a stack, enable auto-merge on the bottom PR only; the next one is enabled after the bottom merges and the stack is synced.
- **Merged** → `/stack-pr sync` (retargets and rebases the PRs above); verify the next subtask still passes (verifier); move the sub-issue to `<done_state>` with `UpdateIssue({ issue: { id: "<sub-issue UUID>" }, state: { name: "<done_state>" } })`; if every sub-issue is done, move the parent ticket to `<done_state>` with `UpdateIssue` (parent UUID), post `<marker> · <ticket> · done` with `PostComment` and the merged PR list, release the worktree (`rm -f "$(git rev-parse --absolute-git-dir)/agent-ticket"`, so the allocator can reuse it), set the state file `phase: done`, and end. Otherwise, if a subtask was waiting on this merge, go to **Pick**.

## Follow-ups (messages after Phase 5)

- **Review feedback** pasted by a human: same handling as "changes requested" above.
- **Spec changed**: write the change into `## Spec`, re-run Phase 3 for the remaining (unmerged) slices only.
- **Priority changed / new subtask added by a human** (a sub-issue of this ticket appeared or moved): nothing special; the next **Pick** honours it. A human-added sub-issue without a slice definition gets a mini spec gate (spec-challenger brief scoped to that sub-issue) before implementation.
- **Try** (`try s<n>` from the dispatcher): if a workflow is running, reply that you're busy with s<m> and give the PR's "Try it" commands for the owner's own checkout. Otherwise, with a clean tree: switch to the slice branch, start the app with the repo profile's `Run` command in the background with the flag on, reply with the URL or command and how to flip the flag, and stop the app and switch back when the owner says done or before your next **Pick**.
- **Stop**: ensure the tree is clean and pushed, post `<marker> · <ticket> · paused` with the exact state, end turn.

## Reporting rules

- Every phase change: one line in the state file `## Log`, and the `phase:` field (short: it is what `/control` shows while you work, e.g. `implementing s2/3`).
- The state file starts with `# <ticket> — <title>`. Whenever you end a turn waiting on the owner, set its `next:` line to the one thing they must do, as an instruction with where to do it (`next: answer Q1 (which tenant gets the flag) in the Linear comment`, `next: approve or revise the plan in Linear`); set `next: -` when you resume. `/control` and `inbox` show it. Slice statuses: `todo` → `in-progress` → `awaiting-validation` ⇄ `in-review` → `merged` (plus `blocked`, and `needs-reviewer` between validation and review).
- Linear comments are for durable facts (questions, plan, PRs, pauses), not progress chatter. One comment per phase at most.
- When a human attaches and asks "where are we", answer from the state file in under ten lines.
- Wakes can repeat: the watcher and the dispatcher may both deliver the same news (an answer, a plan approval). Check it against the state file and Linear, and ignore what you already handled.
