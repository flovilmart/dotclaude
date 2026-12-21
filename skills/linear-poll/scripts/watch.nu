#!/usr/bin/env nu
# watch.nu [--once] [--dry-run] [--check] [--config <path>] [--fixtures <file>] [--state-dir <dir>]
#
# The Linear poll without the model. Every watch_interval seconds (default 60),
# during watch_hours on watch_days: one Linear query for my open issues (plus
# one for the comments the rules need), PRs every second cycle, then the rules
# in rules.nu reconcile, and this script acts:
#   - dispatches new tickets and restarts stopped coordinators itself
#     (dispatch.nu, resume.nu), redispatches or stalls dead ones (Linear comment, label)
#   - prints one line per event that needs the model or the human, and appends it to
#     <state-dir>/events.log. In monitor mode the watcher runs on its own (a tmux window)
#     and follow.nu, under the Monitor tool, turns each new line of events.log into a
#     notification in the dispatcher; quiet cycles cost nothing:
#       send <session>: <message>    relay to that running coordinator with SendMessage (its name starts with the ticket)
#       spec-gate <ticket> <repo>    run the early spec gate for a next-cycle ticket
#       tell: <message>              tell the human
#       info: <message>              something the watcher did (dispatch, restart, redispatch)
#
# --once        one cycle, then exit (cron mode, or by hand)
# --dry-run     print the actions as `would ...` lines; execute nothing, save no state
# --check       check the API key and the queries, print what they return, exit
# --fixtures    read {issues, comments, sessions, prs} from a file instead of Linear, claude and gh (selftest)
#
# State: <state-dir>/watch-state.json (what was already reported), events.log, watch.log, watch.pid,
# and waiting.json: what each ticket waits on (rules.nu ticket-waits), for `inbox` and the dashboard.
# Linear auth (linear.nu): the API key, read once at start with `op read <linear_api_key_ref>`.

use config.nu *
use rules.nu *
use linear.nu
use events.nu *
use lock.nu [with-lock lock-owner]

const COOLDOWN = 10min

def range-has [spec, v: int] {
  if $spec == null or $spec == "*" { return true }
  $spec | into string | split row "," | any {|part|
    let b = ($part | split row "-" | each {|x| $x | str trim | into int })
    if ($b | length) == 1 { $v == $b.0 } else { $v >= $b.0 and $v <= $b.1 }
  }
}

def in-hours [cfg, now: datetime] {
  ((range-has ($cfg.watch_hours? | default "*") ($now | format date "%H" | into int))
    and (range-has ($cfg.watch_days? | default "*") ($now | format date "%u" | into int)))
}

def log-line [dir: string, msg: string] {
  append-line $"($dir)/watch.log" $"((date now) | format date '%Y-%m-%dT%H:%M:%S%z') ($msg)" --max-bytes 1048576
}

# An event for the dispatcher: stdout, events.log (follow.nu delivers it) and watch.log
def emit [dir: string, line: string] {
  print $line
  append-line $"($dir)/events.log" $line --max-bytes 524288
  log-line $dir $line
}

def load-state [dir: string] {
  let p = $"($dir)/watch-state.json"
  if ($p | path exists) { try { open $p } catch { {} } } else { {} }
}

def save-json [dir: string, name: string, value] {
  let p = $"($dir)/($name)"
  $value | to json | save --force $"($p).tmp"
  mv --force $"($p).tmp" $p
}

def save-state [dir: string, state] { save-json $dir watch-state.json ($state | reject --optional lastPrSweep) }

def gather [cfg, key, fixtures, with_prs: bool, dir: string] {
  if $fixtures != null {
    let f = (open $fixtures)
    let prs = if not $with_prs { null } else if ($f.prs_fail? | default false) {
      log-line $dir "pr-sweep failed: fixtures prs_fail"
      null
    } else { $f.prs }
    return {issues: $f.issues, sessions: $f.sessions, prs: $prs}
  }
  let scripts = ($env.CURRENT_FILE | path dirname)
  let issues = (linear my-issues $key $cfg.team_key)
  let sessions = (^nu $"($scripts)/sessions.nu" --json | from json)
  let prs = if not $with_prs { null } else {
    mut rows = []
    mut failed = false
    for repo in ($cfg.repos | get repo | uniq) {
      let res = (do { ^nu $"($scripts)/pr-sweep.nu" $repo } | complete)
      if $res.exit_code != 0 {
        log-line $dir $"pr-sweep failed \(($repo)\): ($res.stderr | str trim)"
        $failed = true
        break
      }
      let parsed = (try { {ok: ($res.stdout | from json)} } catch {|e| {err: $e.msg} })
      if "err" in $parsed {
        log-line $dir $"pr-sweep failed \(($repo)\): ($parsed.err)"
        $failed = true
        break
      }
      $rows = ($rows | append $parsed.ok)
    }
    if $failed { null } else { $rows }
  }
  {issues: $issues, sessions: $sessions, prs: $prs}
}

def comments [cfg, key, fixtures, issues: list, targets: list] {
  if $fixtures != null { return ((open $fixtures).comments? | default {}) }
  linear comments-for $key ($issues | where {|i| $i.identifier in $targets } | get id)
}

def dispatch [cfg, a] {
  let dir = ($env.CURRENT_FILE | path dirname)
  mut args = [$a.repo $a.ticket $a.branch "--title" ($a.title? | default "") "--dispatcher" ($cfg.dispatcher_name? | default "dispatcher") "--permission-mode" ($cfg.permission_mode? | default "auto")]
  if ($cfg.model? | default "") != "" { $args = ($args | append ["--model" $cfg.model]) }
  let out = (^nu $"($dir)/dispatch.nu" ...$args | from json)
  if $out.mode == "exists" {
    $"info: ($a.ticket) already has a coordinator \(($out.name)\), not dispatched"
  } else if $out.mode == "tmux" {
    $"tell: ($a.ticket) dispatched in a tmux window: accept the workspace trust dialog there once \(($out.worktree | path basename)\)"
  } else {
    $"info: dispatched ($a.ticket) \(($out.worktree | path basename), bg ($out.session)\)"
  }
}

def linear-comment [key: string, fixtures, issue_id: string, body: string] {
  if $fixtures != null {
    if ((open $fixtures).linear_fail? | default false) { error make { msg: "fixtures linear_fail" } }
    return
  }
  linear comment $key $issue_id $body
}

def linear-add-label [key: string, fixtures, issue_id: string, team_key: string, label: string] {
  if $fixtures != null {
    if ((open $fixtures).linear_fail? | default false) { error make { msg: "fixtures linear_fail" } }
    return
  }
  linear add-label $key $issue_id $team_key $label
}

# Run one action; returns {lines, cool} where cool marks the ticket for cooldown
def execute [cfg, key, fixtures, a] {
  let dir = ($env.CURRENT_FILE | path dirname)
  let marker = $cfg.comment_marker
  match $a.type {
    "queued" => { {lines: [], cool: false} }
    "spec-gate" => { {lines: [$"spec-gate ($a.ticket) ($a.repo)"], cool: false} }
    "dispatch" => { {lines: [(dispatch $cfg $a)], cool: true} }
    "wake" => {
      let out = (^nu $"($dir)/resume.nu" $a.ticket $a.msg | str trim)
      if ($out | str starts-with "running") {
        # "running <id> <name>": relay to the session's full name, which SendMessage needs
        let parsed = ($out | parse "running {id} {name}" | get 0? | default {id: "", name: $a.ticket})
        if ($parsed.id | str starts-with "pi-") {
          # a pi coordinator has no inbox: the human tells it in its own tab
          {lines: [$"tell: ($a.ticket) news for its pi coordinator, tell it in its tab: ($a.msg)"], cool: false}
        } else {
          {lines: [$"send ($parsed.name): ($a.msg)"], cool: false}
        }
      } else if ($out | str starts-with "resumed") {
        {lines: [$"info: restarted ($a.ticket) with: ($a.msg)"], cool: true}
      } else if $a.repo != null and $a.branch != null {
        {lines: [(dispatch $cfg $a)], cool: true}
      } else {
        {lines: [$"tell: ($a.ticket) has news but no coordinator: ($a.msg)"], cool: true}
      }
    }
    "redispatch" => {
      let line = (dispatch $cfg $a)
      let base = [($line | str replace "dispatched" $"redispatched \(($a.n)/($a.max)\)")]
      let err = (try {
        linear-comment $key $fixtures $a.issueId $"($marker) · ($a.ticket) · redispatched \(($a.n)/($a.max)\)"
        null
      } catch {|e| $e.msg })
      let lines = if $err == null { $base } else { $base | append $"tell: redispatch ($a.ticket) comment failed: ($err)" }
      {lines: $lines, cool: true}
    }
    "stall" => {
      let label_err = (try {
        linear-add-label $key $fixtures $a.issueId $cfg.team_key $cfg.stalled_label
        null
      } catch {|e| $e.msg })
      let comment_err = (try {
        linear-comment $key $fixtures $a.issueId $"($marker) · ($a.ticket) · stalled: coordinator died ($a.max) times; needs a human \(claude logs ($a.ticket)\)"
        null
      } catch {|e| $e.msg })
      let lines = (
        (if $label_err == null { [] } else { [$"tell: stall ($a.ticket) label failed: ($label_err)"] })
        | append (if $comment_err == null { [] } else { [$"tell: stall ($a.ticket) comment failed: ($comment_err)"] })
        | append [$"tell: ($a.ticket) stalled: its coordinator died ($a.max) times \(claude logs ($a.ticket)\)"]
      )
      {lines: $lines, cool: true}
    }
  }
}

def cycle [cfg, key: string, fixtures, dry: bool, dir: string, state, with_prs: bool] {
  let now = (date now)
  let data = (gather $cfg $key $fixtures $with_prs $dir)
  let targets = (comment-targets $cfg $data.issues $data.sessions $state)
  let by_issue = (comments $cfg $key $fixtures $data.issues $targets)
  let issues = ($data.issues | each {|i|
    if $i.identifier in $targets { $i | upsert comments ($by_issue | get --optional $i.identifier | default []) } else { $i }
  })
  let r = (reconcile $cfg $now $issues $data.sessions $data.prs $state)
  # PRs are swept every second cycle; in between or after a failed sweep, keep the last open PRs
  let open_prs = (if $data.prs != null { $data.prs | where state == "open" } else { $state.openPrs? | default [] })

  if $dry {
    $r.actions | each {|a| print $"would ($a | to nuon)" } | ignore
    return $state
  }

  let until = (($now + $COOLDOWN) | format date "%Y-%m-%dT%H:%M:%S%z")
  mut memo = $state
  mut cooled = []
  for a in $r.actions {
    if ($a.pre? != null) {
      $memo = (apply-memo $memo $a.pre)
      save-state $dir $memo
    }
    let fk = $"($a.type) ($a.ticket)"
    let res = (try { {ok: (execute $cfg $key $fixtures $a)} } catch {|e| {err: $e.msg} })
    if "ok" in $res {
      for line in $res.ok.lines { emit $dir $line }
      if $res.ok.lines == [] { log-line $dir $"($a.type) ($a.ticket)" }
      if ($a.memo? != null) { $memo = (apply-memo $memo $a.memo) }
      if $fk in ($memo.failures? | default {}) {
        $memo = (apply-memo $memo {failures: ({} | upsert $fk null)})
      }
      if $res.ok.cool {
        $cooled = ($cooled | append $a.ticket)
        $memo = (apply-memo $memo {cooldown: ({} | upsert $a.ticket $until)})
      }
      # saved now, not at the end of the cycle: a crash must not repeat a delivered action
      save-state $dir $memo
    } else {
      let count = (($memo.failures? | default {} | get --optional $fk | default 0) + 1)
      $memo = (apply-memo $memo {failures: ({} | upsert $fk $count)})
      let line = $"tell: ($a.type) ($a.ticket) failed: ($res.err)"
      if $count == 1 or ($count mod 10) == 0 { emit $dir $line } else { log-line $dir $line }
    }
  }
  $memo = (apply-memo $memo $r.settled)
  if not ($cooled | is-empty) {
    let cool_patch = ($cooled | reduce --fold {} {|t, acc| $acc | upsert $t $until })
    $memo = (apply-memo $memo {cooldown: $cool_patch})
  }
  save-json $dir waiting.json {at: ($now | format date "%Y-%m-%dT%H:%M:%S%z"), tickets: (ticket-waits $cfg $issues $open_prs)}
  $memo
  | upsert openPrs $open_prs
  | upsert cooldown ($memo.cooldown? | default {})
  | upsert lastRun ($now | format date "%Y-%m-%dT%H:%M:%S%z")
  | reject --optional lastPrSweep
}

def check [cfg, key, dir: string] {
  print $"Linear: authenticated as (linear whoami $key | to nuon)"
  let issues = (linear my-issues $key $cfg.team_key)
  print $"Linear: ($issues | length) open issues assigned to you in ($cfg.team_key)"
  print ($issues | select identifier state labels priority cycle hasSpec | first 10 | table)
  let sample = ($issues | first 3 | get id)
  print $"Linear: comments query ok \((linear comments-for $key $sample | columns | length) issues\)"
  let dir_scripts = ($env.CURRENT_FILE | path dirname)
  print $"coordinator sessions: (^nu $"($dir_scripts)/sessions.nu" --json | from json | length) \(claude and pi\)"
  print $"state dir: ($dir)"
}

def main [
  --once                 # one cycle, then exit
  --dry-run              # print actions, execute nothing, save nothing
  --check                # verify the API key and queries, then exit
  --config: string = ""  # default ~/.claude/skills/agent-workflow/config.local.yaml
  --fixtures: string     # offline inputs (selftest)
  --state-dir: string = "~/.claude/agent-workflow"
] {
  if "CLAUDECODE" in $env { hide-env CLAUDECODE }
  let cfg = if $config == "" { load-config } else { load-config $config }
  let dir = ($state_dir | path expand)
  mkdir $dir
  let key = if $fixtures != null { "" } else { linear auth $cfg }
  if $check { check $cfg $key $dir; return }
  let viewer = if $fixtures != null {
    open $fixtures | get --optional viewer | default {id: "me"}
  } else {
    linear whoami $key
  }
  let cfg = ($cfg | upsert viewer $viewer)

  let run_loop = {||
    if not $dry_run { $nu.pid | into string | save --force $"($dir)/watch.pid" }
    let interval = (($cfg.watch_interval? | default 60) * 1sec)
    mut state = (load-state $dir)
    mut n = 0
    mut failures = 0
    loop {
      let now = (date now)
      if not $once and not (in-hours $cfg $now) { sleep 5min; continue }
      let with_prs = ($n mod 2 == 0)
      let res = (try { {ok: (cycle $cfg $key $fixtures $dry_run $dir $state $with_prs)} } catch {|e| {err: $e.msg} })
      if "ok" in $res {
        $state = $res.ok
        if not $dry_run { save-state $dir $state }
        $failures = 0
      } else {
        $failures += 1
        log-line $dir $"cycle failed: ($res.err)"
        if $failures == 5 or $once { emit $dir $"tell: watcher cycle failing \(($failures)x\): ($res.err)" }
      }
      $n += 1
      if $once { break }
      sleep $interval
    }
  }

  if $dry_run {
    do $run_loop
    return
  }

  # one watcher at a time: a second one (another Monitor, a cron tick) would act twice
  try {
    with-lock $dir watch $run_loop --wait 200ms --stale 10000day
  } catch {|e|
    if $e.msg == "lock watch is busy" {
      let other = (lock-owner $dir watch)
      emit $dir $"tell: another watcher is already running \(pid ($other)\); this one exits"
      return
    }
    error make { msg: $e.msg }
  }
}
