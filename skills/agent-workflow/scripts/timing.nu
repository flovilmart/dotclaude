#!/usr/bin/env nu
# timing.nu [--since <datetime>] [--log <path>] [--agent-log <path>] [--slowest <n>]
#
# Where the agents' time goes, by stage and by kind of command. Reads ~/.claude/agent-workflow/timing.jsonl:
# one line per finished bash call of a subagent, written by the background-agents runner
# (pi/background-agents/timing-log.ts; children load no hooks, so the runner times the call itself).
#
# Prints three tables:
#   1. per stage and kind of command: calls, median and p90 seconds, total minutes, share of all command time
#   2. per stage: agent wall minutes (SubagentStart/Stop in log.jsonl) against command minutes
#   3. with --slowest <n>: the n slowest commands
#
# A stage comes from the agent type and label (stage-of). A kind comes from the command (kind-of).

const CANONICAL = [autofix format lint typecheck build test knip db install docker]
# Programs that only read or navigate: their time is not a check
const SKIP = [cd rg grep cat ls sed head tail find echo wc jq pwd date mkdir sleep true which test "[" awk sort uniq tr xargs open stat file diff]

const KIND_PATTERNS = [
  [autofix '--fix\b|\brun fix\b']
  [format 'oxfmt|prettier|\bformat\b|\bfmt\b']
  [lint 'oxlint|eslint|\blint\b']
  [typecheck 'typecheck|type-check|\btsc\b']
  [build '\bbuild\b']
  [test '\btests?\b|node-test|\bjest\b|\bvitest\b|\bplaywright\b']
  [knip '\bknip\b']
  [db 'db:check|db:migrate|db:generate|drizzle']
  [install 'pnpm (i|install)\b|npm (i|install)\b|yarn install']
  [docker '\bdocker\b|testcontainers']
]

# The words of a command segment that name what it does: the program and its arguments, without file paths
# (a test file called lint.test.ts is a test, not a lint)
def significant-words [segment: string] {
  let words = ($segment | split row ' ' | where {|w| $w != "" })
  let head = ($words | first | default "" | path basename)
  let rest = (
    $words | skip 1
    | where {|w| not ($w | str contains '/') and ($w !~ '\.(m?[jt]sx?|json|md|ya?ml)$') }
  )
  [$head] | append $rest | str join ' ' | str lowercase
}

def kinds-in [words: string] {
  $KIND_PATTERNS | where {|p| $words =~ $p.1 } | each {|p| $p.0 }
}

# The kind of a shell command: "test", "lint+typecheck", "git", "read" (only looks around), or "other".
export def kind-of [command: string]: nothing -> string {
  let segments = (
    $command
    | split row --regex '\s*(?:&&|\|\||;)\s*'
    | each {|s| $s | split row '|' | first | default "" | str trim }
    | where {|s| $s != "" }
    | each {|s|
        let words = ($s | split row ' ' | where {|w| $w !~ '^[A-Za-z_][A-Za-z0-9_]*=' })
        let program = ($words | first | default "" | path basename)
        let sig = (significant-words ($words | str join ' '))
        if $program in [git gh] {
          {skipped: true, kinds: [git]}
        } else if $program in $SKIP {
          {skipped: true, kinds: []}
        } else {
          {skipped: false, kinds: (kinds-in $sig)}
        }
      }
  )
  let kinds = ($segments | get kinds | flatten | uniq)
  let found = ($kinds | where {|k| $k != "git" })
  # a fix command runs the linter or formatter in write mode: one kind, not two
  let checks = (
    (if "autofix" in $found { $found | where {|k| $k not-in ["lint" "format"] } } else { $found })
    | sort-by {|k| $CANONICAL | enumerate | where item == $k | get index.0? | default 99 }
  )
  if ($checks | is-not-empty) { return ($checks | str join "+") }
  if ($kinds | is-not-empty) { return "git" }
  if ($segments | any {|s| not $s.skipped }) { return "other" }
  "read"
}

# The workflow stage an agent run belongs to.
export def stage-of [agent_type: string, label: string]: nothing -> string {
  match $agent_type {
    "verifier" => "verify"
    "code-challenger" => "review"
    "smoke-tester" => "smoke"
    "security-reviewer" => "security"
    "implementer" => (if ($label | str starts-with "fix") { "fix" } else { "implement" })
    "" => "other"
    _ => $agent_type
  }
}

def p90 [values: list] {
  let sorted = ($values | sort)
  let i = ((($sorted | length) * 9 / 10) | math ceil | into int) - 1
  $sorted | get ([$i 0] | math max)
}

# Per stage and kind: calls, median and p90 seconds, total minutes, share of all command time.
export def by-stage-kind [rows: list]: nothing -> table {
  let total = ($rows | get ms | math sum)
  $rows
  | group-by --to-table {|r| $"($r.stage)|($r.kind)" }
  | each {|g|
      let ms = ($g.items | get ms)
      {
        stage: $g.items.0.stage
        kind: $g.items.0.kind
        calls: ($ms | length)
        median_s: (($ms | math median) / 1000 | math round --precision 1)
        p90_s: ((p90 $ms) / 1000 | math round --precision 1)
        total_min: (($ms | math sum) / 60000 | math round --precision 1)
        share: $"(($ms | math sum) / $total * 100 | math round)%"
      }
    }
  | sort-by total_min --reverse
}

# Per stage: agent wall minutes against command minutes. `runs` are {agent_id, stage, wall_min} records.
export def by-stage-wall [rows: list, runs: list]: nothing -> table {
  let command_ms = ($rows | group-by agent_id | transpose agent_id items | each {|g| {agent_id: $g.agent_id, command_min: (($g.items | get ms | math sum) / 60000)} })
  $runs
  | join $command_ms agent_id
  | group-by --to-table stage
  | each {|g|
      let wall = ($g.items | get wall_min | math sum)
      let cmd = ($g.items | get command_min | math sum)
      {
        stage: $g.stage
        agents: ($g.items | length)
        wall_min: ($wall | math round --precision 1)
        command_min: ($cmd | math round --precision 1)
        command_share: $"($cmd / $wall * 100 | math round)%"
      }
    }
  | sort-by wall_min --reverse
}

def read-lines [path: string] {
  open --raw $path
  | lines
  | where {|l| $l | str trim | str starts-with "{" }
  | each {|l| try { $l | from json } catch { null } }
  | compact
  | where {|r| ($r | describe) =~ '^record' }
}

# Agent runs with their wall minutes, from the SubagentStart / SubagentStop lines of log.jsonl.
def agent-runs [path: string, stage_by_id: record] {
  if not ($path | path exists) { return [] }
  let events = (read-lines $path | where {|e| ($e.event?.agent_id? | default "") != "" })
  let starts = ($events | where {|e| $e.event.hook_event_name == "SubagentStart" })
  $events
  | where {|e| $e.event.hook_event_name == "SubagentStop" }
  | each {|s|
      let id = $s.event.agent_id
      let start = ($starts | where {|x| $x.event.agent_id == $id } | get 0?)
      if $start == null or ($stage_by_id | get -o $id) == null { null } else {
        {agent_id: $id, stage: ($stage_by_id | get $id), wall_min: ((($s.ts | into datetime) - ($start.ts | into datetime)) / 1min)}
      }
    }
  | compact
}

def main [--since: string = "", --log: string = "", --agent-log: string = "", --slowest: int = 0] {
  let path = if $log != "" { $log } else { $env.PI_BG_TIMING_LOG? | default $"($env.HOME)/.claude/agent-workflow/timing.jsonl" }
  if not ($path | path exists) {
    print $"no timing at ($path) yet \(the background-agents runner writes it as agents run bash\)"
    return
  }
  let rows = (
    read-lines $path
    | where {|r| ($since == "") or (($r.ts | into datetime) > ($since | into datetime)) }
    | each {|r|
        $r
        | insert stage (stage-of ($r.agent_type? | default "") ($r.label? | default ""))
        | insert kind (kind-of ($r.command? | default ""))
      }
  )
  if ($rows | is-empty) {
    print "no bash calls in range"
    return
  }
  print $"(($rows | length)) bash calls, (($rows | get ms | math sum) / 60000 | math round --precision 1) min of command time"

  print "\nBy stage and kind of command"
  print (by-stage-kind $rows)

  let agent_log = if $agent_log != "" { $agent_log } else { $"($env.HOME)/.claude/agent-workflow/log.jsonl" }
  let stage_by_id = ($rows | group-by agent_id | items {|id, items| {k: $id, v: $items.0.stage} } | reduce --fold {} {|it, acc| $acc | insert $it.k $it.v })
  let runs = (agent-runs $agent_log $stage_by_id)
  if ($runs | is-not-empty) {
    print "\nAgent wall time against command time, by stage"
    print (by-stage-wall $rows $runs)
  }

  if $slowest > 0 {
    print $"\nThe ($slowest) slowest commands"
    print (
      $rows | sort-by ms --reverse | first $slowest
      | each {|r| {stage: $r.stage, label: ($r.label? | default ""), kind: $r.kind, seconds: ($r.ms / 1000 | math round --precision 1), command: ($r.command | str substring 0..<90)} }
    )
  }
}
