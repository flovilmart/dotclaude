#!/usr/bin/env nu
# dispatch.nu <repo-path> <ticket-id> <branch> [--title <linear title>] [--dispatcher <session-name>]
#             [--permission-mode auto] [--model <alias>] [--skill ticket-workflow]
#             [--harness auto|claude|pi] [--instruction <text>]
#
# --instruction is appended to the first prompt, after the skill invocation, as an
# instruction from the owner for this run.
#
# --harness picks the agent CLI for the coordinator. `auto` (default; env AW_HARNESS
# overrides) follows the caller: inside pi (PI_CODING_AGENT set) -> pi, else claude.
# pi has no background mode: the coordinator runs as `pi` in a new Rex tab
# (REX_SESSION) or a detached tmux window, mode = "rex" | "tmux".
#
# 1. Allocates a sibling worktree for <ticket-id> on <branch> and marks it as held
#    by the ticket (ensure-worktree.nu --ticket).
# 2. Starts a background coordinator session there:
#      claude --bg --name "<ticket-id> · <short title>" --agent ticket-coordinator "/ticket-workflow <ticket-id> <dispatcher>"
#    (names.nu session-name; the bare ticket id without --title)
# 3. Prints one JSON object: {ticket, name, worktree, branch, mode, session}
#
# If the worktree directory has never been trusted, `claude --bg` refuses to
# start ("Workspace not trusted"). In that case, when running inside tmux, a
# window is opened instead with the same session started interactively so the
# user can accept the trust dialog once (mode = "tmux"). Later dispatches to
# that worktree go straight to the background.

use names.nu session-name
use quote.nu shell-quote
use lock.nu with-lock

def resolve-harness [requested: string] {
  let h = if $requested == "auto" { $env.AW_HARNESS? | default "auto" } else { $requested }
  if $h == "auto" {
    if "PI_CODING_AGENT" in $env { "pi" } else { "claude" }
  } else if $h in ["claude" "pi"] {
    $h
  } else {
    error make { msg: $"unknown harness '($h)' (auto, claude or pi)" }
  }
}

def with-instruction [prompt: string, instruction: string] {
  if ($instruction | str trim) == "" { $prompt } else { $"($prompt)\n\nInstruction from the owner for this run:\n($instruction | str trim)" }
}

# pi has no --bg: open an interactive pi session in a Rex tab or a tmux window.
def dispatch-pi [wt: string, ticket: string, branch: string, name: string, skill: string, dispatcher: string, model: string, instruction: string] {
  let agent_file = ($env.HOME | path join ".pi/agent/agents/ticket-coordinator.md")
  let prompt = (with-instruction ($"/skill:($skill) ($ticket) ($dispatcher)" | str trim) $instruction)
  mut args = ["pi" "--name" $name "--append-system-prompt" $agent_file]
  if $model != "" { $args = ($args | append ["--model" $model]) }
  $args = ($args | append [$prompt])
  let quoted = ($args | each {|a| shell-quote $a } | str join " ")

  let rex = ($env.REX_BIN_DIR? | default "" | path join "rex")
  let mode = if ("REX_SESSION" in $env) and ($rex | path exists) {
    ^$rex window new -s $env.REX_SESSION $ticket -- sh -c $"cd (shell-quote $wt) && ($quoted)" out+err> /dev/null
    "rex"
  } else if ("TMUX" in $env) {
    ^tmux new-window -d -n $ticket -c $wt $quoted
    "tmux"
  } else {
    error make { msg: "pi dispatch needs Rex (REX_SESSION) or tmux to host the coordinator session" }
  }
  print ({
    ticket: $ticket
    name: $name
    worktree: $wt
    branch: $branch
    mode: $mode
    session: ""
    harness: "pi"
    note: "pi coordinator runs in its own tab/window; it delegates through the background-agents extension (Agent run_in_background, Workflow), so it stays free between steps"
  } | to json --raw)
}

def main [
  repo_path: string
  ticket: string
  branch: string
  --title: string = ""
  --dispatcher: string = ""
  --permission-mode: string = "auto"
  --model: string = ""
  --skill: string = "ticket-workflow"
  --harness: string = "auto"
  --instruction: string = ""
] {
  let harness = (resolve-harness $harness)
  if "CLAUDECODE" in $env { hide-env CLAUDECODE }
  let skill_dir = ($env.CURRENT_FILE | path dirname)
  let lock_dir = (if ($env.AW_LOCK_DIR? | default "") != "" { $env.AW_LOCK_DIR } else { "~/.claude/agent-workflow/locks" } | path expand)

  with-lock $lock_dir $"dispatch-($ticket)" {||
    let live = (
      try {
        let r = (do { ^nu $"($skill_dir)/sessions.nu" $ticket --json } | complete)
        if $r.exit_code == 0 { $r.stdout | from json | where {|s| $s.pid? != null } } else { [] }
      } catch { [] }
    )
    if ($live | length) > 0 {
      let s = ($live | first)
      print ({
        ticket: $ticket
        mode: "exists"
        session: ($s.id? | default "")
        name: ($s.name? | default $ticket)
      } | to json --raw)
      return
    }

    let wt = (^nu $"($skill_dir)/ensure-worktree.nu" $repo_path $branch --ticket $ticket | str trim)
    if $wt == "" {
      error make { msg: "ensure-worktree.nu returned no path" }
    }

    let name = (session-name $ticket $title)
    if $harness == "pi" {
      dispatch-pi $wt $ticket $branch $name $skill $dispatcher $model $instruction
      return
    }
    let prompt = (with-instruction ($"/($skill) ($ticket) ($dispatcher)" | str trim) $instruction)
    mut args = ["--name" $name "--agent" "ticket-coordinator" "--permission-mode" $permission_mode]
    if $model != "" { $args = ($args | append ["--model" $model]) }

    cd $wt
    let bg_args = (["--bg"] | append $args | append [$prompt])
    # Redirect to files rather than pipes so a detached session can never hold
    # the dispatcher's stdout/stderr open.
    let tmp_out = (^mktemp | str trim)
    let tmp_err = (^mktemp | str trim)
    let exit_code = (try { ^claude ...$bg_args out> $tmp_out err> $tmp_err; 0 } catch { 1 })
    let stdout = (open --raw $tmp_out | into string)
    let stderr = (open --raw $tmp_err | into string)
    ^rm -f $tmp_out $tmp_err

    if $exit_code == 0 {
      # output looks like: "backgrounded · 7c5dcf5d · ENG-123 · Fix login redirect"
      let line = ($stdout | lines | where {|l| $l | str contains "backgrounded" } | append [""] | first)
      let id = ($line | split row "·" | each {|p| $p | str trim } | append ["" ""] | get 1)
      print ({
        ticket: $ticket
        name: $name
        worktree: $wt
        branch: $branch
        mode: "bg"
        session: $id
      } | to json --raw)
      return
    }

    let err = ($stderr + $stdout)
    let untrusted = ($err | str lowercase | str contains "not trusted")
    if $untrusted and ("TMUX" in $env) {
      let quoted = (["claude"] | append $args | append [$prompt] | each {|a| shell-quote $a } | str join " ")
      ^tmux new-window -n $ticket -c $wt $quoted
      print ({
        ticket: $ticket
        name: $name
        worktree: $wt
        branch: $branch
        mode: "tmux"
        session: ""
        note: "worktree not trusted yet: accept the trust dialog in the new tmux window; the session then continues there (press ← or /background to detach it)"
      } | to json --raw)
      return
    }

    error make { msg: $"claude --bg failed in ($wt): ($err | str trim)" }
  }
}
