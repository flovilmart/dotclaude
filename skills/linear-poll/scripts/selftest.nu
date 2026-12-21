#!/usr/bin/env nu
# selftest.nu — offline checks for the linear-poll scripts.
#
# Builds a throwaway repo with a local "origin", then exercises
# ensure-worktree.nu (create, reuse, free-after-merge, worktree path as input,
# .worktreeinclude copy, ticket holds), profile-key.nu, pr-sweep.nu's branch → ticket parsing,
# watch.nu and follow.nu end to end with a fake claude; then the @test files (nu/run-tests.nu:
# the test runner, the poll rules, config, Linear key handling, shell commands) and the saved workflows' tests,
# then runs the saved workflows' regression tests (workflows/test) when node is installed.
# No network, no Linear, no claude. Prints ok/FAIL per check; exit code 1 on failure.
#
# Fails first when nu is older than MIN_NU: nushell still renames flags and
# commands between releases, and these scripts are tested on MIN_NU and later.

const MIN_NU = [0 114 0]   # str lowercase/uppercase (0.114); tui.nu needs input listen --timeout (0.111); CI tests this and the latest release

# true when the running nu is at least `min` ([major minor patch])
def nu-at-least [min: list<int>] {
  let v = (version)
  let cur = [$v.major $v.minor $v.patch]
  let diff = ($cur | zip $min | each {|p| $p.0 - $p.1 } | where {|d| $d != 0 } | first 1)
  ($diff | is-empty) or ($diff.0 > 0)
}


use ../../../nu/gha.nu

# A group of checks: printed as a heading, counted in the job summary
def --env section [name: string] {
  print $name
  $env.SELFTEST_SECTION = $name
  $env.SELFTEST_COUNTS = ($env.SELFTEST_COUNTS? | default [] | append {section: $name, checks: 0})
}

# Stops the selftest. In GitHub Actions: an annotation and a line in the job summary
def fail [label: string, detail: string] {
  print $"  FAIL ($label): ($detail)"
  let where = ($env.SELFTEST_SECTION? | default "selftest")
  if (gha enabled) {
    print (gha annotation error $detail --title $"selftest: ($where): ($label)")
    gha summary $"### selftest failed\n\n**($where)**: (gha cell $label): (gha cell $detail)\n"
  }
  error make { msg: $"selftest failed: ($label)" }
}

def --env assert-eq [actual, expected, label: string] {
  if $actual != $expected { fail $label $"expected '($expected)', got '($actual)'" }
  print $"  ok   ($label)"
  $env.SELFTEST_COUNTS = ($env.SELFTEST_COUNTS? | default [] | each {|c|
    if $c.section == $env.SELFTEST_SECTION? { $c | update checks ($c.checks + 1) } else { $c }
  })
}

# An issue as linear.nu returns it, with overrides
def issue [id: string, extra: record = {}] {
  {
    id: $"uuid-($id)", identifier: $id, title: "t", branchName: $"f/($id | str lowercase)", priority: 2
    createdAt: "2026-10-01T00:00:00.000Z", updatedAt: "2026-10-01T00:00:00.000Z", state: "Todo"
    labels: [], project: null, parent: null, cycle: {isActive: true, isNext: false}, hasSpec: false, comments: null
  } | merge $extra
}

def pr [n: int, ticket: string, extra: record = {}] {
  {
    number: $n, url: $"https://gh/pr/($n)", branch: $"f/($ticket | str lowercase)-s1", ticket: $ticket, state: "open"
    draft: false, ci: "pass", review: "REVIEW_REQUIRED", requested: ["bob"], autoMerge: false, updatedAt: "t1", mergedAt: ""
  } | merge $extra
}


def git-commit [repo: string, msg: string] {
  ^git -C $repo -c user.name=selftest -c user.email=selftest@example.com commit --quiet --allow-empty -m $msg
}

def main [] {
  let skill_dir = ($env.CURRENT_FILE | path dirname)
  let ensure = $"($skill_dir)/ensure-worktree.nu"
  let sweep = $"($skill_dir)/pr-sweep.nu"
  let tmp = (^mktemp -d | str trim | path expand)
  let src = $"($tmp)/src"
  let origin = $"($tmp)/origin.git"
  let main = $"($tmp)/demo"

  section "nu"
  let min = ($MIN_NU | str join '.')
  if not (nu-at-least $MIN_NU) {
    fail $"nu ($min) or later" $"nu (version | get version) is older than ($min): brew upgrade nushell"
  }
  assert-eq true true $"nu (version | get version) >= ($min)"

  section "setup"
  ^git init --quiet --initial-branch=main $src
  git-commit $src "init"
  ".env" | save $"($src)/.gitignore"
  ".env" | save $"($src)/.worktreeinclude"
  ^git -C $src add .gitignore .worktreeinclude
  git-commit $src "ignore and worktreeinclude"
  ^git clone --quiet --bare $src $origin
  ^git clone --quiet $origin $main
  "SECRET=1" | save $"($main)/.env"

  section "ensure-worktree.nu"
  let wt1 = (^nu $ensure $main feat/demo-1 | str trim)
  assert-eq $wt1 $"($tmp)/demo-wt1" "new branch gets demo-wt1"
  assert-eq (^git -C $wt1 branch --show-current | str trim) "feat/demo-1" "demo-wt1 is on feat/demo-1"
  assert-eq ($"($wt1)/.env" | path exists) true ".worktreeinclude copied .env into the new worktree"

  let again = (^nu $ensure $main feat/demo-1 | str trim)
  assert-eq $again $wt1 "same branch returns the same worktree"

  let wt2 = (^nu $ensure $main feat/demo-2 | str trim)
  assert-eq $wt2 $"($tmp)/demo-wt2" "second branch gets demo-wt2 while wt1 is busy"

  let from_wt = (^nu $ensure $wt2 feat/demo-2 | str trim)
  assert-eq $from_wt $wt2 "a worktree path works as repo_path"

  git-commit $wt1 "work on demo-1"
  ^git -C $wt1 push --quiet -u origin feat/demo-1
  ^git -C $main merge --quiet --ff-only feat/demo-1
  ^git -C $main push --quiet origin main
  let wt3 = (^nu $ensure $main feat/demo-3 | str trim)
  assert-eq $wt3 $wt1 "merged and clean worktree is reused"
  assert-eq (^git -C $wt1 branch --show-current | str trim) "feat/demo-3" "reused worktree switched to feat/demo-3"

  # wt1 (feat/demo-3) and wt2 (feat/demo-2) are fresh branches with no commits: never free
  let wt4 = (^nu $ensure $main feat/demo-4 | str trim)
  assert-eq $wt4 $"($tmp)/demo-wt3" "a fresh, never-pushed branch is not free"

  git-commit $wt1 "work on demo-3"
  ^git -C $wt1 push --quiet -u origin feat/demo-3
  ^git -C $main merge --quiet --ff-only feat/demo-3
  ^git -C $main push --quiet origin main
  "dirty" | save $"($wt1)/dirty.txt"
  let wt5 = (^nu $ensure $main feat/demo-5 | str trim)
  assert-eq $wt5 $"($tmp)/demo-wt4" "dirty worktree is not reused even when its branch is merged"
  ^rm -f $"($wt1)/dirty.txt"
  let wt6 = (^nu $ensure $main feat/demo-6 | str trim)
  assert-eq $wt6 $wt1 "cleaned worktree is reused again"

  # remote branch deleted after merge (GitHub "delete head branches"): free even without a merge commit
  git-commit $wt2 "work on demo-2"
  ^git -C $wt2 push --quiet -u origin feat/demo-2
  ^git -C $wt2 push --quiet origin --delete feat/demo-2
  let wt7 = (^nu $ensure $main feat/demo-7 | str trim)
  assert-eq $wt7 $wt2 "worktree whose remote branch was deleted is free"

  # a worktree held by a ticket is not free, even once its branch is merged
  let held = (^nu $ensure $main feat/demo-8 --ticket DEMO-8 | str trim)
  assert-eq (open --raw (^git -C $held rev-parse --absolute-git-dir | str trim | path join agent-ticket) | str trim) "DEMO-8" "--ticket marks the worktree as held"
  assert-eq (^git -C $held status --porcelain | str trim) "" "the hold leaves the tree clean"
  git-commit $held "work on demo-8"
  ^git -C $held push --quiet -u origin feat/demo-8
  ^git -C $main merge --quiet --ff-only feat/demo-8
  ^git -C $main push --quiet origin main
  let other = (^nu $ensure $main feat/demo-9 | str trim)
  assert-eq ($other != $held) true "a held worktree is not given to another branch after its branch merges"
  let back = (^nu $ensure $main feat/demo-8-s2 --ticket DEMO-8 | str trim)
  assert-eq $back $held "the holding ticket gets its worktree back"
  assert-eq (^git -C $held branch --show-current | str trim) "feat/demo-8" "getting it back does not switch its branch"
  ^rm -f (^git -C $held rev-parse --absolute-git-dir | str trim | path join agent-ticket)
  let released = (^nu $ensure $main feat/demo-10 | str trim)
  assert-eq $released $held "a released worktree is free again"

  # two concurrent ensure-worktree calls take two distinct worktrees
  let conc = (
    [{b: "feat/demo-c1", t: "DEMO-C1"}, {b: "feat/demo-c2", t: "DEMO-C2"}]
    | par-each {|x| {t: $x.t, b: $x.b, wt: (^nu $ensure $main $x.b --ticket $x.t | str trim)} }
  )
  let c1 = ($conc | where t == "DEMO-C1" | first)
  let c2 = ($conc | where t == "DEMO-C2" | first)
  assert-eq ($c1.wt != $c2.wt) true "concurrent ensure-worktree calls get different worktrees"
  assert-eq (^git -C $c1.wt branch --show-current | str trim) "feat/demo-c1" "first concurrent worktree is on its own branch"
  assert-eq (^git -C $c2.wt branch --show-current | str trim) "feat/demo-c2" "second concurrent worktree is on its own branch"
  let c1_again = (^nu $ensure $main feat/demo-c1-s2 --ticket DEMO-C1 | str trim)
  assert-eq $c1_again $c1.wt "a third call for the first ticket returns the first worktree again"

  section "profile-key.nu"
  let pkey = $"($skill_dir)/profile-key.nu"
  let cache = $"($tmp)/profiles"
  let k1 = (^nu $pkey $main --dir $cache | from json)
  assert-eq $k1.fresh false "no cached profile yet"
  mkdir $cache
  $"<!-- profile-key: ($k1.key) -->\nREPO PROFILE" | save $k1.path
  assert-eq (^nu $pkey $main --dir $cache | from json | get fresh) true "cached profile with the current key is fresh"
  assert-eq (^nu $pkey $held --dir $cache | from json | get key) $k1.key "same key from a worktree path"
  git-commit $main "unrelated commit"
  ^git -C $main push --quiet origin main
  assert-eq (^nu $pkey $main --dir $cache | from json | get fresh) true "an unrelated commit keeps the profile fresh"
  "# rules" | save $"($main)/AGENTS.md"
  ^git -C $main add AGENTS.md
  git-commit $main "add AGENTS.md"
  ^git -C $main push --quiet origin main
  let k2 = (^nu $pkey $main --dir $cache | from json)
  assert-eq ($k2.key != $k1.key) true "changing AGENTS.md on the default branch changes the key"
  assert-eq $k2.fresh false "and makes the cached profile stale"

  section "pr-sweep.nu"
  assert-eq (^nu $sweep --parse-branch "florent/eng-123-add-thing-s2-schema" | str trim) "ENG-123" "ticket parsed from Linear-style branch"
  assert-eq (^nu $sweep --parse-branch "main" | str trim) "" "no ticket in main"
  let gh_bin = $"($tmp)/gh-bin"
  mkdir $gh_bin
  let gh_open = $"($tmp)/gh-open.json"
  let gh_merged = $"($tmp)/gh-merged.json"
  [{
    number: 11, url: "https://gh/pr/11", title: "open", headRefName: "f/eng-11-s1", baseRefName: "main"
    isDraft: false, updatedAt: "2026-10-01T00:00:00Z", mergedAt: null, reviewDecision: ""
    reviewRequests: [], mergeable: "MERGEABLE", statusCheckRollup: [], autoMergeRequest: null
  }] | to json | save $gh_open
  [{
    number: 12, url: "https://gh/pr/12", title: "old merged", headRefName: "f/eng-12-s1", baseRefName: "main"
    isDraft: false, updatedAt: "2025-01-01T00:00:00Z", mergedAt: "2025-01-01T00:00:00Z", reviewDecision: "APPROVED"
    reviewRequests: [], mergeable: "", statusCheckRollup: [], autoMergeRequest: null
  }] | to json | save $gh_merged
  [
    "#!/bin/sh"
    'state=""'
    'while [ $# -gt 0 ]; do'
    '  if [ "$1" = "--state" ]; then state="$2"; shift 2; else shift; fi'
    'done'
    'if [ "$state" = "open" ]; then cat "$FAKE_GH_OPEN"'
    'elif [ "$state" = "merged" ]; then'
    '  if [ -n "$FAKE_GH_FAIL_MERGED" ]; then echo "merged boom" >&2; exit 1; fi'
    '  cat "$FAKE_GH_MERGED"'
    'fi'
  ] | str join "\n" | save $"($gh_bin)/gh"
  ^chmod +x $"($gh_bin)/gh"
  let gh_env = {PATH: ($env.PATH | prepend $gh_bin), FAKE_GH_OPEN: $gh_open, FAKE_GH_MERGED: $gh_merged}
  let swept = (with-env $gh_env { ^nu $sweep $main | from json })
  assert-eq ($swept | select number state ticket) [
    {number: 11, state: "open", ticket: "ENG-11"}
    {number: 12, state: "merged", ticket: "ENG-12"}
  ] "pr-sweep prints both open and year-old merged PRs"
  let fail_merged = (with-env ($gh_env | insert FAKE_GH_FAIL_MERGED "1") { do { ^nu $sweep $main } | complete })
  assert-eq ($fail_merged.exit_code != 0) true "pr-sweep exits non-zero when --state merged fails"

  section "watch.nu (fake claude, fixtures)"
  let q = {body: "🤖 agent-workflow · DEMO-6 · Plan for approval\n...", createdAt: "2026-10-02T00:00:00.000Z", author: {id: "me"}}
  let waiting = (issue DEMO-6 {state: "In Progress", labels: [needs-plan-approval]})
  let bin = $"($tmp)/bin"
  mkdir $bin
  let agents = $"($tmp)/agents.json"
  '[{"kind":"background","name":"DEMO-6","id":"s6","state":"idle","pid":66,"sessionId":"sess-6","cwd":"/tmp"}]' | save $agents
  [
    "#!/bin/sh"
    "case \"$1\" in"
    "  agents) cat \"$FAKE_AGENTS\" ;;"
    "  --bg) if [ -n \"$FAKE_FAIL_BG\" ]; then echo \"bg boom\" >&2; exit 1; fi; echo \"backgrounded · fake1234 · $3\" ;;"
    "  --resume) if [ -n \"$FAKE_FAIL_RESUME\" ]; then echo \"resume boom\" >&2; exit 1; fi; echo resumed ;;"
    "esac"
  ] | str join "\n" | save $"($bin)/claude"
  ^chmod +x $"($bin)/claude"
  let wcfg = $"($tmp)/config.local.yaml"
  open --raw $"($skill_dir)/../../agent-workflow/config.example.yaml" | from yaml
  | update repos [{match: "default", repo: $main}] | to yaml | save $wcfg
  {
    issues: [(issue DEMO-1) $waiting]
    comments: {"DEMO-6": [$q {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "me"}}]}
    sessions: [{name: "DEMO-6", pid: 66, state: "idle"}]
    prs: [(pr 7 DEMO-6 {draft: true})]
  } | to json | save $"($tmp)/fixtures.json"
  let watch = $"($skill_dir)/watch.nu"
  let wstate = $"($tmp)/wstate"
  let wlocks = $"($tmp)/locks"
  let run = {|| with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} { ^nu $watch --once --config $wcfg --fixtures $"($tmp)/fixtures.json" --state-dir $wstate | lines } }
  let out1 = (do $run)
  assert-eq ($out1 | length) 2 "first run: two events"
  assert-eq ($out1.0 | str starts-with "info: dispatched DEMO-1 (demo-wt") true "a new ticket is dispatched into a worktree"
  assert-eq $out1.1 "send DEMO-6: Reply on the plan for DEMO-6: approve or revise, and continue /ticket-workflow" "the answer is relayed to the running coordinator"
  let saved = (open $"($wstate)/watch-state.json")
  assert-eq ($saved.cooldown | columns) ["DEMO-1"] "the dispatched ticket is in cooldown"
  assert-eq (open $"($wstate)/waiting.json" | get tickets | select ticket waiting) [{ticket: DEMO-6, waiting: "needs plan validation"}] "waiting.json says what each ticket waits on"
  assert-eq (do $run) [] "second run: nothing new, nothing printed"
  assert-eq ($"($wstate)/watch.log" | path exists) true "actions are logged"
  assert-eq ($"($wstate)/watch.lock" | path exists) false "watch --once releases watch.lock on exit"

  let wstate2 = $"($tmp)/wstate-locked"
  mkdir $"($wstate2)/watch.lock"
  $nu.pid | into string | save --force $"($wstate2)/watch.lock/owner"
  let locked_out = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $"($tmp)/fixtures.json" --state-dir $wstate2 | lines
  })
  assert-eq $locked_out [$"tell: another watcher is already running \(pid ($nu.pid)\); this one exits"] "held watch.lock makes watch.nu --once report another watcher running"
  assert-eq ($"($wstate2)/watch-state.json" | path exists) false "held watch.lock prevents running a cycle"
  assert-eq ($"($wstate2)/watch.lock" | path exists) true "held watch.lock is left intact"

  # failing claude --bg on a new ticket: emits failure, sets no cooldown, next run dispatches
  let no_agents = $"($tmp)/no-agents.json"
  "[]" | save $no_agents
  let fix_fail = $"($tmp)/fix-fail-dispatch.json"
  {issues: [(issue DEMO-1)], comments: {}, sessions: [], prs: []} | to json | save $fix_fail
  let ws_fail = $"($tmp)/wstate-fail"
  let fail_out1 = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $no_agents, FAKE_FAIL_BG: "1", AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_fail --state-dir $ws_fail err> /dev/null | lines
  })
  assert-eq ($fail_out1.0 | str starts-with "tell: dispatch DEMO-1 failed:") true "failing claude --bg emits tell: dispatch DEMO-1 failed"
  assert-eq (open $"($ws_fail)/watch-state.json" | get cooldown | columns) [] "failed dispatch sets no cooldown"
  let fail_out2 = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $no_agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_fail --state-dir $ws_fail | lines
  })
  assert-eq ($fail_out2.0 | str starts-with "info: dispatched DEMO-1 (demo-wt") true "next run retries and dispatches DEMO-1"

  # failing wake leaves nudged unset and next run delivers it
  let exited_agents = $"($tmp)/exited-agents.json"
  '[{"kind":"background","name":"DEMO-6","id":"s6","state":"done","pid":null,"sessionId":"sess-6","cwd":"/tmp"}]' | save $exited_agents
  let fix_wake = $"($tmp)/fix-fail-wake.json"
  {
    issues: [$waiting]
    comments: {"DEMO-6": [$q {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "me"}}]}
    sessions: [{name: "DEMO-6", pid: null, state: "done"}]
    prs: []
  } | to json | save $fix_wake
  let ws_wake = $"($tmp)/wstate-wake"
  let wake_out1 = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $exited_agents, FAKE_FAIL_RESUME: "1", AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_wake --state-dir $ws_wake err> /dev/null | lines
  })
  assert-eq ($wake_out1.0 | str starts-with "tell: wake DEMO-6 failed:") true "failing wake emits tell: wake DEMO-6 failed"
  assert-eq (open $"($ws_wake)/watch-state.json" | get nudged? | default {}) {} "failed wake leaves nudged unset"
  let wake_out2 = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $exited_agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_wake --state-dir $ws_wake | lines
  })
  assert-eq ($wake_out2.0 | str starts-with "info: restarted DEMO-6 with: Reply on the plan for DEMO-6") true "next run delivers the failed wake"
  assert-eq (open $"($ws_wake)/watch-state.json" | get nudged.DEMO-6) "2026-10-02T00:00:00.000Z" "delivered wake records nudged"

  # linear_fail: true on In Progress ticket with no session: local redispatch 1,2,3 then stall
  let fix_rd = $"($tmp)/fix-redispatch.json"
  {
    issues: [(issue DEMO-10 {state: "In Progress"})]
    comments: {"DEMO-10": []}
    sessions: []
    prs: []
    linear_fail: true
  } | to json | save $fix_rd
  let ws_rd = $"($tmp)/wstate-redispatch"
  let run_rd = {|| with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $no_agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_rd --state-dir $ws_rd | lines
  } }
  let clear_cool = {|| let p = $"($ws_rd)/watch-state.json"; open $p | upsert cooldown {} | to json | save --force $p }
  let rd1 = (do $run_rd)
  assert-eq ($rd1 | any {|l| $l starts-with "info: redispatched (1/3) DEMO-10" }) true "redispatch 1 dispatches despite failing Linear comment"
  assert-eq ($rd1 | any {|l| $l starts-with "tell: redispatch DEMO-10 comment failed:" }) true "redispatch 1 reports failed comment as tell:"
  assert-eq (open $"($ws_rd)/watch-state.json" | get redispatch.DEMO-10) 1 "redispatch 1 recorded locally"
  do $clear_cool
  let rd2 = (do $run_rd)
  assert-eq (open $"($ws_rd)/watch-state.json" | get redispatch.DEMO-10) 2 "redispatch 2 recorded locally"
  do $clear_cool
  let rd3 = (do $run_rd)
  assert-eq (open $"($ws_rd)/watch-state.json" | get redispatch.DEMO-10) 3 "redispatch 3 recorded locally"
  do $clear_cool
  let rd4 = (do $run_rd)
  assert-eq ($rd4 | any {|l| $l starts-with "tell: DEMO-10 stalled: its coordinator died 3 times" }) true "fourth run emits stall tell:"
  assert-eq ($rd4 | any {|l| $l starts-with "tell: stall DEMO-10 label failed:" }) true "failed stall label call is reported as tell:"
  assert-eq (open $"($ws_rd)/watch-state.json" | get cooldown | columns) ["DEMO-10"] "stall counts as handled even when Linear calls fail"

  # prs_fail: true preserves previous openPrs; next run without prs_fail emits the merged wake and drops lastPrSweep
  let ws_prs = $"($tmp)/wstate-prs-fail"
  mkdir $ws_prs
  let prev_open = [(pr 7 DEMO-6 {draft: true})]
  {openPrs: $prev_open, lastPrSweep: "2026-01-01T00:00:00Z"} | to json | save $"($ws_prs)/watch-state.json"
  let fix_prs = $"($tmp)/fix-prs-fail.json"
  let merged_pr = (pr 8 DEMO-6 {state: "merged", mergedAt: "2026-10-02T00:00:00Z"})
  let open_demo6 = (issue DEMO-6 {state: "In Progress"})
  {issues: [$open_demo6], comments: {}, sessions: [{name: "DEMO-6", pid: 66, state: "idle"}], prs: [$merged_pr], prs_fail: true} | to json | save $fix_prs
  let run_prs = {|| with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_prs --state-dir $ws_prs | lines
  } }
  let prs_out1 = (do $run_prs)
  assert-eq ($prs_out1 | any {|l| $l | str contains "merged" }) false "failed PR sweep emits no merged line"
  assert-eq (open $"($ws_prs)/watch-state.json" | get openPrs) $prev_open "failed PR sweep preserves previous openPrs"
  {issues: [$open_demo6], comments: {}, sessions: [{name: "DEMO-6", pid: 66, state: "idle"}], prs: [$merged_pr]} | to json | save --force $fix_prs
  let prs_out2 = (do $run_prs)
  assert-eq ($prs_out2 | any {|l| ($l starts-with "send DEMO-6:") and ($l | str contains "merged") }) true "next run without prs_fail emits the merged wake"
  assert-eq ("lastPrSweep" in (open $"($ws_prs)/watch-state.json" | columns)) false "saved state has no lastPrSweep"

  # reply from a stranger gives no send line; the same reply from the viewer delivers send DEMO-6: ...
  let fix_auth = $"($tmp)/fix-author.json"
  let ws_auth = $"($tmp)/wstate-author"
  let run_auth = {|| with-env {PATH: ($env.PATH | prepend $bin), FAKE_AGENTS: $agents, AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks} {
    ^nu $watch --once --config $wcfg --fixtures $fix_auth --state-dir $ws_auth | lines
  } }
  {
    issues: [$waiting]
    comments: {"DEMO-6": [$q {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "stranger"}}]}
    sessions: [{name: "DEMO-6", pid: 66, state: "idle"}]
    prs: []
  } | to json | save $fix_auth
  assert-eq ((do $run_auth) | any {|l| $l starts-with "send " }) false "stranger approve reply emits no send line"
  {
    issues: [$waiting]
    comments: {"DEMO-6": [$q {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "me"}}]}
    sessions: [{name: "DEMO-6", pid: 66, state: "idle"}]
    prs: []
  } | to json | save --force $fix_auth
  assert-eq (do $run_auth) ["send DEMO-6: Reply on the plan for DEMO-6: approve or revise, and continue /ticket-workflow"] "viewer approve reply emits send DEMO-6"

  section "follow.nu"
  let follow = $"($skill_dir)/follow.nu"
  let deliver = {|| ^nu $follow --once --state-dir $wstate | lines }
  "999999" | save --force $"($wstate)/watch.pid"
  let f1 = (do $deliver)
  assert-eq ($f1 | first 2) $out1 "events the watcher wrote are delivered"
  assert-eq ($f1 | last | str starts-with "tell: the agent-workflow watcher is not running") true "a dead watcher is reported"
  $nu.pid | into string | save --force $"($wstate)/watch.pid"   # this process stands in for a live watcher
  assert-eq (do $deliver) [] "nothing is delivered twice"
  "send DEMO-6: later\n" | save --append $"($wstate)/events.log"
  assert-eq (do $deliver) ["send DEMO-6: later"] "new lines are delivered once, across runs"
  "info: old\n" | save --append $"($wstate)/events.log"
  ^nu $follow --reset --state-dir $wstate
  assert-eq (do $deliver) [] "--reset skips old history"

  section "dispatch.nu quoting"
  let dispatch = $"($skill_dir)/dispatch.nu"
  let qbin = $"($tmp)/qbin"
  let qdir = $"($tmp)/qrun"
  mkdir $qbin $qdir
  [
    "#!/bin/sh"
    'if [ "$1" = "--bg" ]; then echo "Workspace not trusted" >&2; exit 1; fi'
    'for a in "$@"; do printf "%s\n" "$a"; done >> "$FAKE_ARGV"'
  ] | str join "\n" | save $"($qbin)/claude"
  [
    "#!/bin/sh"
    'for a in "$@"; do printf "%s\n" "$a"; done >> "$FAKE_ARGV"'
  ] | str join "\n" | save $"($qbin)/pi"
  [
    "#!/bin/sh"
    'for last in "$@"; do :; done'
    'printf "%s\n" "$last" >> "$FAKE_TMUX"'
  ] | str join "\n" | save $"($qbin)/tmux"
  ^chmod +x $"($qbin)/claude" $"($qbin)/pi" $"($qbin)/tmux"
  # short-title caps at 40 chars, so use relative paths and run sh -c inside $qdir
  let evil = "x'; touch pwned1; $(touch pwned2); '"

  let c_tmux = $"($tmp)/claude-tmux.log"
  let c_argv = $"($tmp)/claude-argv.log"
  let c_env = {PATH: ($env.PATH | prepend $qbin), TMUX: "1", AW_HARNESS: "claude", AW_LOCK_DIR: $wlocks, FAKE_TMUX: $c_tmux, FAKE_ARGV: $c_argv}
  let c_res = (with-env $c_env { ^nu $dispatch $main DEMO-Q feat/demo-q --title $evil | from json })
  assert-eq $c_res.mode "tmux" "untrusted claude falls back to tmux"
  let c_cmd = (open --raw $c_tmux | lines | last)
  let c_sh = (with-env $c_env { do { cd $qdir; ^sh -c $c_cmd } | complete })
  assert-eq ($"($qdir)/pwned1" | path exists) false "claude tmux: single-quote breakout did not run"
  assert-eq ($"($qdir)/pwned2" | path exists) false "claude tmux: command substitution did not run"
  assert-eq $c_sh.exit_code 0 "claude tmux: sh -c exited cleanly"
  assert-eq (open --raw $c_argv | lines | any {|l| $l | str contains $evil }) true "claude tmux: title arrived intact in argv"

  let p_tmux = $"($tmp)/pi-tmux.log"
  let p_argv = $"($tmp)/pi-argv.log"
  let p_env = {PATH: ($env.PATH | prepend $qbin), TMUX: "1", AW_HARNESS: "pi", AW_LOCK_DIR: $wlocks, FAKE_TMUX: $p_tmux, FAKE_ARGV: $p_argv}
  let p_res = (do {
    if "REX_SESSION" in $env { hide-env REX_SESSION }
    with-env $p_env { ^nu $dispatch $main DEMO-P feat/demo-p --title $evil | from json }
  })
  assert-eq $p_res.mode "tmux" "pi without Rex uses tmux"
  let p_cmd = (open --raw $p_tmux | lines | last)
  let p_sh = (with-env $p_env { do { cd $qdir; ^sh -c $p_cmd } | complete })
  assert-eq ($"($qdir)/pwned1" | path exists) false "pi tmux: single-quote breakout did not run"
  assert-eq ($"($qdir)/pwned2" | path exists) false "pi tmux: command substitution did not run"
  assert-eq $p_sh.exit_code 0 "pi tmux: sh -c exited cleanly"
  assert-eq (open --raw $p_argv | lines | any {|l| $l | str contains $evil }) true "pi tmux: title arrived intact in argv"

  section "dispatch.nu locking"
  let lbin = $"($tmp)/lbin"
  let llocks = $"($tmp)/llocks"
  mkdir $lbin
  let bg_log = $"($tmp)/dispatch-bg.log"
  let live_agents = $"($tmp)/live-agents.json"
  let empty_agents = $"($tmp)/empty-agents.json"
  $'[{"kind":"background","name":"DEMO-L · Live","id":"live99","state":"working","pid":($nu.pid),"sessionId":"s-live","cwd":"/tmp"}]' | save $live_agents
  "[]" | save $empty_agents
  [
    "#!/bin/sh"
    'case "$1" in'
    '  agents) cat "$FAKE_AGENTS" ;;'
    '  --bg) echo "called" >> "$BG_LOG"; echo "backgrounded · new42 · $3" ;;'
    'esac'
  ] | str join "\n" | save $"($lbin)/claude"
  ^chmod +x $"($lbin)/claude"

  let l_exists = (with-env {PATH: ($env.PATH | prepend $lbin), AW_HARNESS: "claude", AW_LOCK_DIR: $llocks, FAKE_AGENTS: $live_agents, BG_LOG: $bg_log} {
    ^nu $dispatch $main DEMO-L feat/demo-l | from json
  })
  assert-eq $l_exists.mode "exists" "live session makes dispatch.nu return mode exists"
  assert-eq $l_exists.session "live99" "mode exists reports the existing session id"
  assert-eq ($bg_log | path exists) false "claude --bg is never called when a live session exists"

  let l_new = (with-env {PATH: ($env.PATH | prepend $lbin), AW_HARNESS: "claude", AW_LOCK_DIR: $llocks, FAKE_AGENTS: $empty_agents, BG_LOG: $bg_log} {
    ^nu $dispatch $main DEMO-L feat/demo-l | from json
  })
  assert-eq $l_new.mode "bg" "without a live session dispatch.nu dispatches as before"
  assert-eq $l_new.session "new42" "dispatched session id is returned"
  assert-eq ($bg_log | path exists) true "claude --bg was called"

  ^rm -rf $tmp

  section "nu tests (@test files in nu/tests and skills/*/scripts/tests, run-tests.nu)"
  let nu_tests = (^nu ($skill_dir | path join ../../../nu/run-tests.nu | path expand) | complete)
  let nu_summary = ($nu_tests.stdout | lines | where {|l| $l =~ '^nu tests:' } | str join)
  if $nu_tests.exit_code != 0 { print ($nu_tests.stdout | lines | where {|l| $l =~ 'FAIL' } | str join "\n") }
  # the runner's annotations (GitHub Actions) must reach this job's log; it wrote its own summary table
  $nu_tests.stdout | lines | where {|l| $l starts-with "::" } | each {|l| print $l } | ignore
  assert-eq $nu_tests.exit_code 0 $"test runner, poll rules, config, linear key, shell, syntax of every .nu file \(($nu_summary | str replace 'nu tests: ' '')\)"

  section "workflows (node --test)"
  let tests = ($skill_dir | path join ../../../workflows/test | path expand)
  if (which node | is-empty) {
    print "  skip node not installed"
  } else {
    let files = (glob $"($tests)/*.test.mjs")
    # TAP explicitly: newer node defaults to another format, and the pass count proves tests ran
    let out = (do { ^node --test --test-reporter=tap ...$files } | complete)
    let summary = ($out.stdout | lines | where {|l| $l =~ '^# (pass|fail) ' } | str replace '# ' '' | str join ", ")
    let passed = ($out.stdout | lines | where {|l| $l =~ '^# pass ' } | first 1 | each {|l| $l | str replace '# pass ' '' | into int } | get 0? | default 0)
    assert-eq $out.exit_code 0 $"plan.js and subtask.js regression tests \(($summary)\)"
    assert-eq ($passed > 0) true $"the workflow tests ran \(($passed) passed\)"
  }
  let counts = ($env.SELFTEST_COUNTS? | default [])
  gha summary ([
    $"### selftest: all ($counts | get checks | math sum) checks passed \(nu (version | get version), ($nu.os-info.name)\)"
    ""
    "| section | checks |"
    "|---------|-------:|"
    ...($counts | where checks > 0 | each {|c| $"| (gha cell $c.section) | ($c.checks) |" })
    ""
  ] | str join "\n")
  print "selftest: all passed"
}
