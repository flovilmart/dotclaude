# Tests for rules.nu: the poll's decisions, from fixtures.
use std/testing *
use std/assert
use ../config.nu *
use ../rules.nu *

const HERE = path self .
def me [] { {id: "me", name: "Owner", email: "me@example.com"} }
def cfg [] { load-config ($HERE | path join ../../../agent-workflow/config.example.yaml) | upsert viewer (me) }
def now [] { "2026-10-17T12:00:00Z" | into datetime }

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

def types [actions: list] { $actions | each {|a| $"($a.type) ($a.ticket)" } }
def live [ticket: string] { [{name: $ticket, pid: 1, state: "idle"}] }
# Apply settled and every action's pre/memo patches as if all actions succeeded.
def applied [memo: record, res: record] {
  let after = ($res.actions | reduce --fold $memo {|a, acc| apply-memo (apply-memo $acc $a.pre?) $a.memo? })
  apply-memo $after $res.settled
}

def plan-question [] { {body: "🤖 agent-workflow · DEMO-6 · Plan for approval\n...", createdAt: "2026-10-02T00:00:00.000Z", author: (me)} }
def waiting-plan [comments: list] { issue DEMO-6 {state: "In Progress", labels: [needs-plan-approval], comments: $comments} }
def approve [] { {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: (me)} }

@test
def "new tickets go by priority within capacity and none-priority last" [] {
  let r = (reconcile (cfg) (now) [
    (issue DEMO-1 {priority: 3}) (issue DEMO-2 {priority: 1}) (issue DEMO-3 {priority: 0})
  ] [{name: "DEMO-9", pid: 9, state: "working"}] [] {})
  assert equal (types $r.actions) ["dispatch DEMO-2" "dispatch DEMO-1" "queued DEMO-3"]
}

@test
def "a coordinator named with its ticket and title counts for that ticket and a new one gets the title" [] {
  let titled = [{name: "DEMO-1 · Fix the login", pid: 1, state: "idle"}]
  let r = (reconcile (cfg) (now) [(issue DEMO-1) (issue DEMO-2 {title: "Ship it"})] $titled [] {})
  assert equal ($r.actions | select type ticket title) [{type: dispatch, ticket: "DEMO-2", title: "Ship it"}]
}

@test
def "sub-issues of a coordinator and needs-spec or next-cycle tickets are not dispatched" [] {
  let r = (reconcile (cfg) (now) [
    (issue DEMO-5 {parent: "DEMO-9"}) (issue DEMO-6 {labels: [needs-spec]}) (issue DEMO-7 {cycle: {isActive: false, isNext: true}})
  ] (live DEMO-9) [] {})
  assert equal $r.actions []
}

@test
def "a stopped coordinator of a Todo ticket is restarted" [] {
  let r = (reconcile (cfg) (now) [(issue DEMO-4)] [{name: "DEMO-4", pid: null, state: "done"}] [] {})
  assert equal ($r.actions.0 | select type msg) {type: wake, msg: "/ticket-workflow DEMO-4 dispatcher"}
}

@test
def "a ticket with a skip label is never dispatched or restarted or redispatched" [] {
  let scfg = ((cfg) | upsert skip_labels [Vanta])
  let todo = (issue DEMO-20 {labels: [Vanta]})
  assert equal (reconcile $scfg (now) [$todo] [] [] {} | get actions) []
  assert equal (reconcile $scfg (now) [$todo] [{name: "DEMO-20", pid: null, state: "done"}] [] {} | get actions) []
  let gone = (issue DEMO-21 {state: "In Progress", labels: [Vanta], comments: []})
  assert equal (comment-targets $scfg [$gone] [] {}) []
  assert equal (reconcile $scfg (now) [$gone] [] [] {} | get actions) []
  assert equal (reconcile (cfg) (now) [$todo] [] [] {} | get actions | types $in) ["dispatch DEMO-20"]
}

@test
def "a ticket in cooldown gets no action until the cooldown ends" [] {
  let m0 = {cooldown: {"DEMO-1": "2026-10-17T12:05:00Z"}}
  let cooling = (reconcile (cfg) (now) [(issue DEMO-1)] [] [] $m0)
  assert equal $cooling.actions []
  let m1 = (applied $m0 $cooling)
  let later = (reconcile (cfg) ((now) + 10min) [(issue DEMO-1)] [] [] $m1)
  assert equal (types $later.actions) ["dispatch DEMO-1"]
  assert equal (applied $m1 $later | get cooldown) {}
}

@test
def "comments are fetched only where the rules need them" [] {
  assert equal (comment-targets (cfg) [(waiting-plan []) (issue DEMO-1)] (live DEMO-6) {}) ["DEMO-6"]
}

@test
def "an unanswered plan wakes nobody" [] {
  assert equal (reconcile (cfg) (now) [(waiting-plan [(plan-question)])] (live DEMO-6) [] {} | get actions) []
}

@test
def "an answered plan wakes its coordinator once" [] {
  let first = (reconcile (cfg) (now) [(waiting-plan [(plan-question) (approve)])] (live DEMO-6) [] {})
  assert equal $first.actions.0.msg "Reply on the plan for DEMO-6: approve or revise, and continue /ticket-workflow"
  assert equal (reconcile (cfg) (now) [(waiting-plan [(plan-question) (approve)])] (live DEMO-6) [] (applied {} $first) | get actions) []
}

@test
def "a plan revised in place waits for a reply newer than the edit" [] {
  let feedback = {body: "merge s2 and s3", createdAt: "2026-10-02T01:00:00.000Z", author: (me)}
  let first = (reconcile (cfg) (now) [(waiting-plan [(plan-question) $feedback])] (live DEMO-6) [] {})
  assert equal (types $first.actions) ["wake DEMO-6"]
  let m1 = (applied {} $first)
  let revised = ((plan-question) | insert editedAt "2026-10-02T02:00:00.000Z")
  let quiet = (reconcile (cfg) (now) [(waiting-plan [$revised $feedback])] (live DEMO-6) [] $m1)
  assert equal $quiet.actions []
  let reply = {body: "approve", createdAt: "2026-10-02T03:00:00.000Z", author: (me)}
  let second = (reconcile (cfg) (now) [(waiting-plan [$revised $feedback $reply])] (live DEMO-6) [] (applied $m1 $quiet))
  assert equal (types $second.actions) ["wake DEMO-6"]
}

@test
def "a spec section edited after the questions counts as an answer" [] {
  let q = {body: "🤖 agent-workflow · DEMO-8 · Clarifications needed\n1. ?", createdAt: "2026-10-02T00:00:00.000Z", author: (me)}
  let edited = (issue DEMO-8 {state: "In Progress", labels: [needs-spec], hasSpec: true, updatedAt: "2026-10-03T00:00:00.000Z", comments: [$q]})
  assert equal (reconcile (cfg) (now) [$edited] (live DEMO-8) [] {} | get actions | types $in) ["wake DEMO-8"]
}

@test
def "PR events go only to tickets with a coordinator" [] {
  let r = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 7 DEMO-6 {ci: "fail"}) (pr 8 "") (pr 9 DEMO-99 {ci: "fail"})] {})
  assert equal ($r.actions | select type ticket msg) [{type: wake, ticket: "DEMO-6", msg: "PR #7 (f/demo-6-s1): CI failing"}]
}

@test
def "a PR condition is reported once and later changes are activity" [] {
  let first = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 7 DEMO-6 {ci: "fail"})] {})
  let again = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 7 DEMO-6 {ci: "fail", updatedAt: "t2"})] (applied {} $first))
  assert equal $again.actions.0.msg "PR #7: new activity, check comments"
}

@test
def "owner validation is reported" [] {
  let r = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 7 DEMO-6 {requested: []})] {})
  assert equal $r.actions.0.msg "PR #7: out of draft, nobody requested (validated by the owner, or a comment-only review)"
}

@test
def "PR events wait unseen while the ticket cools down" [] {
  let r = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 7 DEMO-6 {state: "merged", mergedAt: "m"})] {cooldown: {"DEMO-6": "2026-10-17T12:05:00Z"}})
  assert equal $r.actions []
  assert equal ($r.settled.prs? | default {}) {}
}

@test
def "a dead coordinator is redispatched by Linear comment count then stalls" [] {
  let gone = {|n| issue DEMO-10 {state: "In Progress", comments: (1..$n | each {|i| {body: $"🤖 agent-workflow · DEMO-10 · redispatched \(($i)/3\)", createdAt: "2026-10-02T00:00:00.000Z", author: (me)} })} }
  assert equal (reconcile (cfg) (now) [(do $gone 1)] [] [] {} | get actions.0 | select type n) {type: redispatch, n: 2}
  assert equal (reconcile (cfg) (now) [(do $gone 3)] [] [] {} | get actions.0.type) "stall"
}

@test
def "an in-progress sub-issue of a live coordinator is not redispatched" [] {
  let slice = (issue DEMO-14 {state: "In Progress", parent: "DEMO-9", comments: []})
  assert equal (comment-targets (cfg) [$slice] (live DEMO-9) {}) []
  assert equal (reconcile (cfg) (now) [$slice] (live DEMO-9) [] {} | get actions) []
  assert equal (reconcile (cfg) (now) [$slice] [] [] {} | get actions | types $in) ["redispatch DEMO-14"]
}

@test
def "the early spec gate runs at most two per cycle and each ticket once" [] {
  let gcfg = ((cfg) | upsert pre_spec_next_cycle true)
  let next = {|id| issue $id {cycle: {isActive: false, isNext: true}, comments: []} }
  let tickets = [(do $next DEMO-11) (do $next DEMO-12) (do $next DEMO-13)]
  let first = (reconcile $gcfg (now) $tickets [] [] {})
  assert equal (types $first.actions) ["spec-gate DEMO-11" "spec-gate DEMO-12"]
  assert equal (reconcile $gcfg (now) $tickets [] [] (applied {} $first) | get actions | types $in) ["spec-gate DEMO-13"]
}

@test
def "ticket waits name what each ticket is waiting on" [] {
  let issues = [
    (issue DEMO-1 {labels: [needs-spec]})
    (issue DEMO-2 {labels: [needs-plan-approval]})
    (issue DEMO-3)
    (issue DEMO-4)
    (issue DEMO-5)
  ]
  let prs = [
    (pr 3 DEMO-3 {draft: true})
    (pr 4 DEMO-4)
    (pr 5 DEMO-5 {review: "APPROVED"})
    (pr 6 DEMO-5 {state: "merged"})
  ]
  assert equal (ticket-waits (cfg) $issues $prs) [
    {ticket: DEMO-1, waiting: "needs input", detail: "clarifications on DEMO-1 in Linear"}
    {ticket: DEMO-2, waiting: "needs plan validation", detail: "plan on DEMO-2 in Linear"}
    {ticket: DEMO-3, waiting: "draft ready", detail: "https://gh/pr/3"}
    {ticket: DEMO-4, waiting: "waiting review", detail: "https://gh/pr/4"}
  ]
}

@test
def "ticket waits keep the most urgent and count sub-issues for their parent" [] {
  let issues = [(issue DEMO-1) (issue DEMO-9 {parent: DEMO-1, labels: [needs-spec]})]
  let prs = [(pr 1 DEMO-1) (pr 2 DEMO-1 {draft: true}) (pr 3 DEMO-1 {draft: true}) (pr 4 DEMO-2) (pr 5 DEMO-2 {draft: true})]
  assert equal (ticket-waits (cfg) $issues $prs) [
    {ticket: DEMO-1, waiting: "needs input", detail: "clarifications on DEMO-9 in Linear"}
    {ticket: DEMO-2, waiting: "draft ready", detail: "https://gh/pr/5"}
  ]
}

@test
def "apply-memo merges maps and appends to specGated uniquely" [] {
  let base = {
    nudged: {"DEMO-1": "t1"}
    prs: {"https://gh/pr/1": {conds: [ci-fail], updatedAt: "t1"}}
    redispatch: {"DEMO-2": 1}
    cooldown: {"DEMO-3": "2026-10-17T12:05:00Z", "DEMO-4": "2026-10-17T12:15:00Z"}
    specGated: ["DEMO-5"]
  }
  let patch = {
    nudged: {"DEMO-6": "t2"}
    prs: {"https://gh/pr/2": {conds: [], updatedAt: "t2"}}
    redispatch: {"DEMO-2": 2}
    cooldown: {"DEMO-3": null, "DEMO-7": "2026-10-17T12:20:00Z"}
    specGated: ["DEMO-5" "DEMO-8"]
  }
  assert equal (apply-memo $base $patch) {
    nudged: {"DEMO-1": "t1", "DEMO-6": "t2"}
    prs: {"https://gh/pr/1": {conds: [ci-fail], updatedAt: "t1"}, "https://gh/pr/2": {conds: [], updatedAt: "t2"}}
    redispatch: {"DEMO-2": 2}
    cooldown: {"DEMO-4": "2026-10-17T12:15:00Z", "DEMO-7": "2026-10-17T12:20:00Z"}
    specGated: ["DEMO-5" "DEMO-8"]
  }
}

@test
def "answered question carries nudged in action memo and retries until applied" [] {
  let issues = [(waiting-plan [(plan-question) (approve)])]
  let first = (reconcile (cfg) (now) $issues (live DEMO-6) [] {})
  assert equal $first.actions.0.memo {nudged: {"DEMO-6": "2026-10-02T00:00:00.000Z"}}
  assert equal ($first.settled.nudged? | default {}) {}
  let retry = (reconcile (cfg) (now) $issues (live DEMO-6) [] (apply-memo {} $first.settled))
  assert equal (types $retry.actions) ["wake DEMO-6"]
  let done = (reconcile (cfg) (now) $issues (live DEMO-6) [] (applied {} $first))
  assert equal $done.actions []
}

@test
def "PR wake carries its PRs in action memo while quiet PRs land in settled" [] {
  let prs = [(pr 7 DEMO-6 {ci: "fail"}) (pr 8 DEMO-6 {ci: "pass", draft: true})]
  let r = (reconcile (cfg) (now) [] (live DEMO-6) $prs {})
  assert equal ($r.actions | length) 1
  assert equal $r.actions.0.memo {prs: {"https://gh/pr/7": {conds: ["ci-fail"], updatedAt: "t1"}}}
  assert equal $r.settled {prs: {"https://gh/pr/8": {conds: [], updatedAt: "t1"}}}
}

@test
def "redispatch takes max of local count and Linear comments" [] {
  let gone = (issue DEMO-10 {state: "In Progress", comments: []})
  let r1 = (reconcile (cfg) (now) [$gone] [] [] {redispatch: {"DEMO-10": 2}})
  assert equal ($r1.actions.0 | select type n pre) {type: redispatch, n: 3, pre: {redispatch: {"DEMO-10": 3}}}
  let r2 = (reconcile (cfg) (now) [$gone] [] [] {redispatch: {"DEMO-10": 3}})
  assert equal $r2.actions.0.type "stall"
}

@test
def "a merged PR with an open sub-issue and live session yields a merged wake" [] {
  let sub = (issue DEMO-14 {state: "In Progress", parent: "DEMO-6"})
  let merged = (pr 7 DEMO-6 {state: "merged", mergedAt: "2026-10-02T00:00:00Z"})
  let r = (reconcile (cfg) (now) [$sub] (live DEMO-6) [$merged] {})
  assert equal ($r.actions | select type ticket msg) [{
    type: wake, ticket: "DEMO-6"
    msg: "PR #7 (f/demo-6-s1): merged at 2026-10-02T00:00:00Z, sync the stack and close its sub-issue"
  }]
}

@test
def "a merged PR with no open issue yields no action and settles in memo" [] {
  let merged = (pr 7 DEMO-6 {state: "merged", mergedAt: "2026-10-02T00:00:00Z"})
  let r = (reconcile (cfg) (now) [] (live DEMO-6) [$merged] {})
  assert equal $r.actions []
  assert equal $r.settled {prs: {"https://gh/pr/7": {conds: ["merged"], updatedAt: "t1"}}}
}

@test
def "a null prs sweep skips PR actions and pruning while a list prunes missing urls" [] {
  let m0 = {prs: {"https://gh/pr/1": {conds: [], updatedAt: "t1"}, "https://gh/pr/2": {conds: [], updatedAt: "t1"}}}
  let skipped = (reconcile (cfg) (now) [] (live DEMO-6) null $m0)
  assert equal $skipped.actions []
  assert equal ($skipped.settled.prs? | default {}) {}
  let swept = (reconcile (cfg) (now) [] (live DEMO-6) [(pr 1 DEMO-6 {draft: true})] $m0)
  assert equal ($swept.settled.prs | get "https://gh/pr/2") null
  assert equal (applied $m0 $swept | get prs | columns) ["https://gh/pr/1"]
}

@test
def "a merged PR already recorded in memo yields no second wake" [] {
  let sub = (issue DEMO-14 {state: "In Progress", parent: "DEMO-6"})
  let merged = (pr 7 DEMO-6 {state: "merged", mergedAt: "2026-10-02T00:00:00Z"})
  let first = (reconcile (cfg) (now) [$sub] (live DEMO-6) [$merged] {})
  assert equal (types $first.actions) ["wake DEMO-6"]
  let second = (reconcile (cfg) (now) [$sub] (live DEMO-6) [$merged] (applied {} $first))
  assert equal $second.actions []
}

@test
def "answers wake only when authored by the viewer or an allowed answer author" [] {
  let stranger = {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "u-other", name: "Other", email: "other@example.com"}}
  assert equal (reconcile (cfg) (now) [(waiting-plan [(plan-question) $stranger])] (live DEMO-6) [] {} | get actions) []
  assert equal (reconcile (cfg) (now) [(waiting-plan [(plan-question) (approve)])] (live DEMO-6) [] {} | get actions | types $in) ["wake DEMO-6"]
  let acfg = ((cfg) | upsert answer_authors ["Alice@Example.com"])
  let alice = {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: {id: "u-alice", name: "Alice", email: "alice@example.com"}}
  assert equal (reconcile $acfg (now) [(waiting-plan [(plan-question) $alice])] (live DEMO-6) [] {} | get actions | types $in) ["wake DEMO-6"]
}

@test
def "a marker comment written by a stranger is ignored for questions redispatches and the early spec gate" [] {
  let other = {id: "u-other", name: "Other", email: "other@example.com"}
  let fake_q = ((plan-question) | upsert author $other)
  assert equal (reconcile (cfg) (now) [(waiting-plan [$fake_q (approve)])] (live DEMO-6) [] {} | get actions) []
  let fake_rd = {body: "🤖 agent-workflow · DEMO-10 · redispatched (1/3)", createdAt: "2026-10-02T00:00:00.000Z", author: $other}
  let gone = (issue DEMO-10 {state: "In Progress", comments: [$fake_rd $fake_rd $fake_rd]})
  assert equal (reconcile (cfg) (now) [$gone] [] [] {} | get actions.0 | select type n) {type: redispatch, n: 1}
  let gcfg = ((cfg) | upsert pre_spec_next_cycle true)
  let fake_gate = {body: "🤖 agent-workflow · DEMO-11 · Clarifications needed\n1. ?", createdAt: "2026-10-02T00:00:00.000Z", author: $other}
  let next = (issue DEMO-11 {cycle: {isActive: false, isNext: true}, comments: [$fake_gate]})
  assert equal (reconcile $gcfg (now) [$next] [] [] {} | get actions | types $in) ["spec-gate DEMO-11"]
}

@test
def "comments with no author information are ignored" [] {
  let anon_reply = {body: "approve", createdAt: "2026-10-02T01:00:00.000Z"}
  let null_reply = {body: "approve", createdAt: "2026-10-02T01:00:00.000Z", author: null}
  assert equal (reconcile (cfg) (now) [(waiting-plan [(plan-question) $anon_reply $null_reply])] (live DEMO-6) [] {} | get actions) []
  let anon_q = {body: "🤖 agent-workflow · DEMO-6 · Plan for approval\n...", createdAt: "2026-10-02T00:00:00.000Z", author: null}
  assert equal (reconcile (cfg) (now) [(waiting-plan [$anon_q (approve)])] (live DEMO-6) [] {} | get actions) []
}
