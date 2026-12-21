# Claude Code Configuration

## Who I Am
Head of Engineering at **tato**. Primary work is a large TypeScript monorepo with many subprojects.

---

## Shell & Terminal

| Tool         | Value                              |
|--------------|------------------------------------|
| Shell        | Nushell (`nu`) — **always use nu syntax** for any command the user will run in their shell; never suggest bash-only syntax |
| Terminal     | Ghostty                            |
| Prompt       | Starship                           |
| Multiplexer  | Tmux + tmuxinator                  |
| Editor       | Neovim (`nvim`)                    |
| Fuzzy finder | fzf                                |

---

## Primary Tech Stack

| Layer          | Tooling                                              |
|----------------|------------------------------------------------------|
| TypeScript/JS  | Node.js via **Volta**, package manager: **pnpm**     |
| Python         | **Poetry** + **uv**; static analysis via Pyright LSP |
| Go             | Homebrew-installed                                   |
| Ruby           | **rbenv**-managed                                    |
| Rust           | Cargo via Homebrew                                   |
| Java           | Amazon Corretto, multiple JDK versions via JAVA_HOME |

---

## Git Preferences

- Pull strategy: **rebase** with autosquash
- Editor: `nvim`
- PRs via **GitHub CLI** (`gh pr create`)
- Push to current branch by default
- Use `~./` paths, not absolute `/Users/...` paths in any suggestions

---

## MCP Integrations

| Integration       | Purpose               | Key Operations                                      |
|-------------------|-----------------------|-----------------------------------------------------|
| **Linear**        | Issue tracking        | list_teams, list_issues, save_issue, list_cycles    |
| **Notion**        | Knowledge base        | notion-search, notion-fetch, notion-create-pages    |
| **TypeScript LSP**| Code intelligence     | —                                                   |
| **Pyright LSP**   | Python type checking  | —                                                   |

---

## Infrastructure & Cloud

- **Kubernetes** — kubectl with custom nu shell aliases (`k`, `kgp`, `klogs`)
- **Docker** — via Rancher Desktop
- **Terraform** — version-managed with tfenv
- **Azure CLI** + **AWS** — both configured

---

## Workflow Notes

- Secrets managed via **1Password CLI** (`op`)
- `oxfmt` used for code formatting
- tmux sessions managed with tmuxinator
- fzf used for interactive file/history selection

---

## Agent Workflow (Linear → worktree → stacked PRs)

Autonomous ticket pipeline for Linear issues **assigned to me** (never the whole team); full description in `~/.claude/docs/agent-workflow.md`.

```nu
claude --name dispatcher          # main session; stays free, only dispatches
/agent-workflow start             # onboarding on first run, then starts the watcher (tmux window aw-watcher) and follows its events
/agent-workflow status | stop | dispatch <id> | clarify <id> | report
claude agents                     # one coordinator session per ticket, in its own <repo>-wt<N> worktree
claude attach ENG-123             # talk to a coordinator; ← to detach
```

- Coordinator sessions are named `<ticket> · <short title>` (`skills/linear-poll/scripts/names.nu`); lookups match the ticket as the first word, so `claude attach ENG-123` still works. `inbox board` / `/control` show each one's next step (`next:` in its state file, else derived from what it waits on); a coordinator waiting on me ends its turn with that same instruction, so the `claude agents` row shows it too.
- **Conductor mode** (`skills/conduct`, any repo, no ticket needed) is the default way to build: the main session holds the design, briefs one `implementer` per change in its own worktree (target size, proportional tests, checked facts, design; workers keep a `TodoWrite` list), reads the diff itself, sends a blocking finding back to the same worker (`Agent({ resume })` keeps its context), runs scoped checks, pushes, and I verify by running it (`try/` branch). I can take over a running worker with `/bg pop <id>` or `ctrl+o` in `/bg`. Targets: a PR of 600-800 non-test source lines, no hard stop; tests about 1:1 with source; one commit per worker; no docs-only commits; refactors delete more than they add; only BLOCKING findings cause work.
- Coordinators (`agents/ticket-coordinator.md`, model `opus`) run `/ticket-workflow` in the **lean lane** (default, config `lane`): they conduct the ticket with `skills/conduct`. The **full lane** (opt-in, `lane: full` or the ticket label `full-pipeline`) runs the saved workflows `workflows/plan.js` and `workflows/subtask.js` (`repo-scout`, `spec-challenger`; `slice-planner` ⇄ `design-challenger`; `implementer` ⇄ `code-challenger` → `verifier` → `security-reviewer` + `smoke-tester`).
- Specs are written into the Linear task (`## Spec`); clarification questions are Linear comments prefixed `🤖 agent-workflow`.
- Every worker gets a brief (task, goal, guardrails, done-when) and refuses to work without one.
- Slices become Linear sub-issues, each with its own PR, picked up by priority; dependent ones are stacked via `gh stack` (`skills/stack-pr`); feature flags per the repo's `AGENTS.md`.
- Human gates: I approve the slice plan (`plan_approval`), I validate each draft PR (validation note on the Linear sub-issue, from `skills/ticket-workflow/pr-body.md`; the PR body itself is 2-3 sentences for the reviewer) by marking it ready, then a coworker is requested and approves. Agents never mark ready or approve.
- Gates before a draft reaches me: lean lane: the coordinator read the diff and ran the scoped checks, `security-reviewer` once on slices that touch auth, crypto, permissions, deps, inputs, infra or user data. Full lane: `verifier`, `security-reviewer`, `smoke-tester` and a code review of every commit. The poll relays PR events (CI, reviews, validation, merges); auto-merge only after the coworker's approval via branch protection; sub-issues go to Done on merge.
- `workflows/test/` tests the saved workflows offline (`node --test`), run by `selftest.nu`.
- CI (`.github/workflows/ci.yml`): `selftest.nu` on Ubuntu with the oldest supported nushell (`MIN_NU`, 0.114.0) and the latest, and on macOS. Nushell comes from the release tarball with a pinned SHA-256; bump the matrix and `MIN_NU` together. In Actions, `run-tests.nu` and `selftest.nu` annotate each failure at its line and write results tables to the job summary (`nu/gha.nu`).
- Poll: `skills/linear-poll/scripts/watch.nu` polls Linear (GraphQL; a personal API key read with `op read` at `linear_api_key_ref`, default `op://Private/Linear API Key/credential`, stored there by `linear login`) and GitHub every minute in working hours, dispatches itself, and writes a line to `events.log` only when the dispatcher is needed; `follow.nu` delivers those under Monitor; rules in `rules.nu`, tested by `selftest.nu`.
- Cost: dispatcher is a dedicated session (each watcher event re-sends its context); the lean-lane coordinator runs on `opus` because it holds the design (full-lane mechanical stages stay on `sonnet`/`haiku`); verification scoped to affected packages, never whole suites; fixes carry blocking findings only (`max_fix_rounds: 1`); security only on risky slices; repo profiles cached per repo (`profile-key.nu`).
- Hooks log every subagent run to `~/.claude/agent-workflow/log.jsonl`; `/agent-workflow report` summarises it; `nu ~/.claude/skills/agent-workflow/scripts/tui.nu` is a live terminal dashboard over it. `nu ~/.claude/skills/agent-workflow/scripts/timing.nu [--since <date>] [--slowest <n>]` shows where the time goes by stage and kind of command (test, lint, typecheck, build, autofix, ...) from `timing.jsonl`, which the background-agents runner writes for every bash call of a subagent (children load no hooks). `selftest.nu` tests the scripts offline.
- Config: `skills/agent-workflow/config.local.yaml` (gitignored; template `config.example.yaml`), loaded and validated by `skills/linear-poll/scripts/config.nu` (`nu config.nu check`; `nu config.nu migrate` converts an old `config.local.md`). A new key goes in `SCHEMA` and in the example together (a test checks they match).
- Shared nushell modules live in `nu/` (e.g. `nu/gha.nu`: GitHub Actions annotations and job summaries). Nushell tests use the standard library's markers (`use std/testing *`: `@test`, `@ignore`, `@before-each`, `@before-all`, `@after-each`, `@after-all`) in `**/tests/*.nu`; test names are plain words. `nu ~/.claude/nu/run-tests.nu` runs them (std/testing ships the markers, not a runner).
- Shell commands for interactive nushell live in `nu/shell/` (e.g. `linear login | status | me | issues`; `inbox` / `inbox open`: sessions labelled needs input · needs plan validation · draft ready · waiting review, from the watcher's `waiting.json`; opens those on you in one tmux window split into a pane each, `--windows` for a window each, also as `/inbox`; `inbox board` feeds `/control`, the control-center mod in `skills/control-center`: a live Agents pane, tests by `claude plugin test skills/control-center`) and load at startup through `nu/shell/autoload.nu`, which the dotfiles installer links into nushell's autoload directory. Machine-specific modules: plain `*.nu` files in that directory (`$nu.user-autoload-dirs`), not in git.
