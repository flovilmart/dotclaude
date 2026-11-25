#!/usr/bin/env nu
# sessions.nu [ticket] [--json]
#
# Lists the coordinator sessions, optionally filtered to the sessions of one ticket id
# (named "<ticket> · <title>", or the bare ticket). Two harnesses:
#   claude  background sessions, from `claude agents --json --all`
#   pi      interactive coordinators that dispatch.nu --harness pi opens in a Rex tab or tmux window,
#           found in the process list as `pi --name "<ticket> · <title>" --append-system-prompt .../ticket-coordinator.md`.
#           pi does not say whether a session is working or idle, so a live one counts as `working`.
# Columns: name ticket id state status waitingFor pid sessionId cwd harness

use names.nu ticket-of

# The pi coordinators in `ps -ww -axo pid=,command=` output: rows {pid name}
export def parse-pi-ps [text: string] {
  $text
  | lines
  | parse --regex '^\s*(?<pid>\d+)\s+(?:\S*/node\s+)?(?:\S*/)?pi --name (?<name>.+?) --append-system-prompt \S*ticket-coordinator\.md'
  | each {|r| {pid: ($r.pid | into int), name: ($r.name | str trim)} }
}

def pi-cwd [pid: int] {
  let r = (do { ^lsof -a -p $pid -d cwd -Fn } | complete)
  if $r.exit_code != 0 { return "" }
  $r.stdout | lines | where {|l| $l starts-with "n" } | get 0? | default "" | str substring 1..
}

def pi-sessions [] {
  let r = (do { ^ps -ww -axo pid=,command= } | complete)
  if $r.exit_code != 0 { return [] }
  parse-pi-ps $r.stdout | each {|p|
    {
      name: $p.name
      ticket: (ticket-of $p.name)
      id: $"pi-($p.pid)"
      state: "working"
      status: "pi coordinator"
      waitingFor: ""
      pid: $p.pid
      sessionId: ""
      cwd: (pi-cwd $p.pid)
      harness: "pi"
    }
  }
}

def claude-sessions [] {
  let raw = (do { ^claude agents --json --all } | complete)
  if $raw.exit_code != 0 {
    error make { msg: $"claude agents failed: ($raw.stderr | str trim)" }
  }
  $raw.stdout
  | from json
  | default []
  | where {|s| ($s.kind? | default "") == "background" }
  | each {|s|
      {
        name: ($s.name? | default "")
        ticket: (ticket-of ($s.name? | default ""))
        id: ($s.id? | default "")
        state: ($s.state? | default "")
        status: ($s.status? | default "")
        waitingFor: ($s.waitingFor? | default "")
        pid: $s.pid?
        sessionId: ($s.sessionId? | default "")
        cwd: ($s.cwd? | default "")
        harness: "claude"
      }
    }
}

def main [ticket?: string, --json] {
  let rows = (claude-sessions | append (pi-sessions))
  let rows = if $ticket == null { $rows } else { $rows | where ticket == $ticket }
  if $json { $rows | to json } else { $rows }
}
