# rules.nu — the poll's rules as pure functions: no network, no Linear, no claude.
#
# watch.nu gathers the inputs, calls `comment-targets` to know which issues need
# their comments fetched, then `reconcile`, and executes the actions it returns.
# selftest.nu feeds it fixtures.
#
# Inputs
#   cfg       config record (config.nu), with `viewer: {id name? email?}` set by watch.nu
#   now       datetime of this cycle
#   issues    DESIRED state (Linear) — my open issues: {id identifier title branchName priority createdAt
#             updatedAt state labels project parent cycle: {isActive isNext} | null hasSpec
#             comments: [{body createdAt editedAt? author?}] | null}   comments only for comment-targets
#   sessions  ACTUAL state — rows from sessions.nu: {name pid state ...}; a session belongs to the ticket its name starts with
#   prs       DESIRED state (GitHub) — rows from pr-sweep.nu, or null when not swept / sweep failed
#   memo      what earlier cycles already did:
#             {nudged: {ID: question createdAt}, prs: {url: {conds updatedAt}},
#              specGated: [ID], redispatch: {ID: count}, cooldown: {ID: datetime string},
#              failures: {"<type> <ticket>": count}}
#             cooldown is set by watch.nu after it dispatches or restarts a ticket:
#             no action for that ticket until then, so a slow start isn't retried every cycle
#
# Actions, one record each, `type` first (optional `pre` applied before execute, `memo` after):
#   dispatch    ticket title repo branch                new ticket, within capacity
#   queued      ticket                                  new ticket, over capacity
#   wake        ticket title repo branch msg            deliver msg: running → send, exited → resume, none → dispatch
#   redispatch  ticket title issueId repo branch n max  coordinator gone mid-ticket (pre: redispatch count)
#   stall       ticket issueId max                      gone max times: label + comment, tell the human
#   spec-gate   ticket repo                             early spec gate for next cycle (needs the model)

use config.nu resolve-repo
use names.nu ticket-of

# What a ticket can wait on, most urgent first (the first three are on the owner, the last on a coworker)
export const WAITS = ["needs input" "needs plan validation" "draft ready" "waiting review"]

def has-label [issue, label] { $label != null and ($label in $issue.labels) }
# Tickets with no repository work (e.g. Vanta laptop updates) carry one of these labels
def skipped [cfg, issue] { $cfg.skip_labels? | default [] | any {|l| has-label $issue $l } }
def session-of [sessions: list, ticket] { $sessions | where {|s| (ticket-of $s.name) == $ticket } | get 0? }
def ts [v] { $v | into datetime }
def comments-of [issue] { $issue.comments? | default [] | sort-by {|c| ts $c.createdAt } }
# The coordinator edits its plan comment for each revision: a round starts at the last edit
def posted-at [comment] { $comment.editedAt? | default $comment.createdAt }
def repo-of [cfg, issue] { resolve-repo $cfg.repos $issue.project? ($issue.labels? | default []) }

# True only for a marker comment authored by the viewer (fails closed without author/viewer id).
def own? [cfg, c] {
  let vid = ($cfg.viewer?.id? | default "")
  let aid = ($c.author?.id? | default "")
  ($c.body | str starts-with $cfg.comment_marker) and $vid != "" and $aid == $vid
}

# True when the comment's author is the viewer or matches an answer_authors entry (fails closed).
def allowed? [cfg, c] {
  let a = ($c.author? | default null)
  if $a == null { return false }
  let vid = ($cfg.viewer?.id? | default "")
  if $vid != "" and ($a.id? | default "") == $vid { return true }
  let extra = ($cfg.answer_authors? | default [] | each {|x| $x | into string | str trim | str lowercase } | where {|x| $x != "" })
  if ($extra | is-empty) { return false }
  let keys = ([$a.id? $a.email? $a.name?] | where {|v| $v != null and $v != "" } | each {|v| $v | into string | str trim | str lowercase })
  $keys | any {|k| $k in $extra }
}

def waits [cfg] {
  [
    {label: $cfg.needs_spec_label?, question: "Clarifications needed", spec: true,
     msg: "Answers posted on {ID}: re-run the spec gate and continue /ticket-workflow"}
    {label: $cfg.needs_plan_label?, question: "Plan for approval", spec: false,
     msg: "Reply on the plan for {ID}: approve or revise, and continue /ticket-workflow"}
  ] | where {|w| $w.label != null }
}

def stale-candidate [cfg, issue, sessions: list] {
  ($issue.state == $cfg.in_progress_state
    and ($issue.cycle?.isActive? | default false)
    and not (has-label $issue $cfg.needs_spec_label?)
    and not (has-label $issue $cfg.needs_plan_label?)
    and not (has-label $issue $cfg.stalled_label?)
    and not (skipped $cfg $issue)
    and (session-of $sessions $issue.identifier) == null
    # A sub-issue is worked by its parent's coordinator; redispatching it forks the stack.
    and ($issue.parent? == null or (session-of $sessions $issue.parent) == null))
}

def gate-candidate [cfg, issue, state] {
  (($cfg.pre_spec_next_cycle? | default false)
    and ($issue.cycle?.isNext? | default false)
    and $issue.state == $cfg.todo_state
    and not $issue.hasSpec
    and not (has-label $issue $cfg.needs_spec_label?)
    and not ($issue.identifier in ($state.specGated? | default [])))
}

# Issues whose comments decide needs: waiting on a human answer, stale, or early-gate candidates.
export def comment-targets [cfg, issues: list, sessions: list, state] {
  $issues
  | where {|i|
      ((waits $cfg | any {|w| has-label $i $w.label })
        or (stale-candidate $cfg $i $sessions)
        or (gate-candidate $cfg $i $state))
    }
  | get identifier
}

# PR conditions worth a coordinator's turn, from one pr-sweep row
export def pr-conds [row] {
  let open = $row.state == "open"
  let requested = ($row.requested? | default [])
  [
    [cond, on];
    [ci-fail ($open and $row.ci == "fail")]
    [changes-requested ($open and $row.review == "CHANGES_REQUESTED")]
    [out-of-draft ($open and not $row.draft and ($requested | is-empty) and $row.review not-in [APPROVED CHANGES_REQUESTED])]
    [approved-green ($open and $row.review == "APPROVED" and $row.ci == "pass" and not $row.draft and not $row.autoMerge)]
    [merged ($row.state == "merged")]
  ] | where on | get cond
}

def pr-message [row, cond: string] {
  match $cond {
    "ci-fail" => $"PR #($row.number) \(($row.branch)\): CI failing"
    "changes-requested" => $"PR #($row.number): changes requested"
    "out-of-draft" => $"PR #($row.number): out of draft, nobody requested \(validated by the owner, or a comment-only review\)"
    "approved-green" => $"PR #($row.number): approved and green, enable auto-merge if config allows"
    "merged" => $"PR #($row.number) \(($row.branch)\): merged at ($row.mergedAt), sync the stack and close its sub-issue"
    "activity" => $"PR #($row.number): new activity, check comments"
  }
}

# Messages for one PR given what was last seen: only conditions that newly hold,
# or "new activity" when it changed without a new condition. First sight: conditions only.
export def pr-events [row, prev] {
  let conds = (pr-conds $row)
  let fresh = if $prev == null { $conds } else { $conds | where {|c| $c not-in $prev.conds } }
  let activity = ($prev != null and ($fresh | is-empty) and $row.state == "open" and $row.updatedAt != $prev.updatedAt)
  let msgs = ($fresh | each {|c| pr-message $row $c } | append (if $activity { [(pr-message $row "activity")] } else { [] }))
  {msgs: $msgs, seen: {conds: $conds, updatedAt: $row.updatedAt}}
}

# Merge a map patch into base; null values delete keys so pruning is a normal patch.
def merge-map [base: record, over: record] {
  $base | merge $over | transpose k v | where {|e| $e.v != null } | reduce --fold {} {|e, acc| $acc | upsert $e.k $e.v }
}

# Deep-merge a memo patch into memo (maps merge with null deletion; specGated appends uniquely).
export def apply-memo [memo: record, patch] {
  if $patch == null { return $memo }
  let merged = ([nudged prs redispatch cooldown failures] | reduce --fold $memo {|k, acc|
    let p = ($patch | get --optional $k)
    if $p == null { $acc } else { $acc | upsert $k (merge-map ($acc | get --optional $k | default {}) $p) }
  })
  let gated = ($patch | get --optional specGated)
  if $gated == null { $merged } else {
    $merged | upsert specGated (($merged.specGated? | default []) | append $gated | uniq)
  }
}

# Reconcile DESIRED state (issues, prs) against ACTUAL state (sessions) and memo (already done).
# Returns {actions, settled}; each action carries optional pre/memo patches applied by watch.nu.
export def reconcile [cfg, now: datetime, issues: list, sessions: list, prs, memo] {
  let memo = {
    nudged: ($memo.nudged? | default {})
    prs: ($memo.prs? | default {})
    specGated: ($memo.specGated? | default [])
    cooldown: ($memo.cooldown? | default {})
    redispatch: ($memo.redispatch? | default {})
  }
  let marker = $cfg.comment_marker
  let dispatcher = ($cfg.dispatcher_name? | default "dispatcher")
  let cooling = ($memo.cooldown | transpose ticket until | where {|c| (ts $c.until) > $now } | get ticket)
  let expired_cool = (
    $memo.cooldown | transpose ticket until
    | where {|c| (ts $c.until) <= $now }
    | reduce --fold {} {|c, acc| $acc | upsert $c.ticket null }
  )

  # 1. New tickets in the current cycle, by priority (Linear 0 = none, sorts last), then age
  let todo = (
    $issues
    | where {|i| $i.state == $cfg.todo_state and ($i.cycle?.isActive? | default false) and not (has-label $i $cfg.needs_spec_label?) and not (skipped $cfg $i) }
    | where {|i| $i.parent? == null or (session-of $sessions $i.parent) == null }
    | where {|i| $i.identifier not-in $cooling }
    | insert rank {|i| if ($i.priority? | default 0) == 0 { 5 } else { $i.priority } }
    | sort-by rank createdAt
  )
  let busy = ($sessions | where {|s| $s.pid != null and $s.state in [working blocked] } | length)
  let capacity = ([(($cfg.max_parallel? | default 3) - $busy) 0] | math max)
  let fresh = ($todo | where {|i| (session-of $sessions $i.identifier) == null })
  let exited = ($todo | where {|i| let s = (session-of $sessions $i.identifier); $s != null and $s.pid == null })
  let new_actions = (
    ($fresh | first $capacity | each {|i| {type: dispatch, ticket: $i.identifier, title: $i.title, repo: (repo-of $cfg $i), branch: $i.branchName} })
    | append ($fresh | skip $capacity | each {|i| {type: queued, ticket: $i.identifier} })
    | append ($exited | each {|i| {type: wake, ticket: $i.identifier, title: $i.title, repo: (repo-of $cfg $i), branch: $i.branchName, msg: $"/ticket-workflow ($i.identifier) ($dispatcher)"} })
  )

  # 2. Human answers to clarifications or to a plan, each question nudged once
  let answered_actions = (
    $issues | each {|i|
      let w = (waits $cfg | where {|w| has-label $i $w.label } | get 0?)
      if $w == null or $i.comments? == null or $i.identifier in $cooling { return [] }
      let cs = (comments-of $i)
      let q = ($cs | where {|c| (own? $cfg $c) and ($c.body | str contains $w.question) } | last 1 | get 0?)
      if $q == null { return [] }
      let round = (posted-at $q)
      let replied = ($cs | any {|c| (ts $c.createdAt) > (ts $round) and (allowed? $cfg $c) and not ($c.body | str starts-with $marker) })
      let spec_edited = ($w.spec and $i.hasSpec and (ts $i.updatedAt) > (ts $round))
      let already = (($memo.nudged | get --optional $i.identifier) == $round)
      if not ($replied or $spec_edited) or $already { return [] }
      [{
        type: wake, ticket: $i.identifier, title: $i.title, repo: (repo-of $cfg $i), branch: $i.branchName,
        msg: ($w.msg | str replace '{ID}' $i.identifier),
        memo: {nudged: ({} | upsert $i.identifier $round)}
      }]
    } | flatten
  )

  # 3. PR events for tickets that have a coordinator session, one message per ticket.
  #    A ticket in cooldown keeps its PRs unseen; prs == null skips events and pruning.
  let open_tickets = (
    $issues
    | each {|i| if $i.parent? != null { [$i.identifier $i.parent] } else { [$i.identifier] } }
    | flatten
    | uniq
  )
  let pr_rows = ($prs | default [])
  let with_session = ($pr_rows | where {|r| $r.ticket != "" and $r.ticket not-in $cooling and (session-of $sessions $r.ticket) != null })
  let pr_pass = (
    $with_session | reduce --fold {msgs: {}, seen_by_ticket: {}, settled_prs: {}} {|r, acc|
      let prev = ($memo.prs | get --optional $r.url)
      let ev = (pr-events $r $prev)
      let msgs = if $r.state == "merged" and $r.ticket not-in $open_tickets { [] } else { $ev.msgs }
      if ($msgs | is-empty) {
        let settled_prs = if $ev.seen != $prev { $acc.settled_prs | upsert $r.url $ev.seen } else { $acc.settled_prs }
        $acc | upsert settled_prs $settled_prs
      } else {
        let prior_msgs = ($acc.msgs | get --optional $r.ticket | default [])
        let prior_seen = ($acc.seen_by_ticket | get --optional $r.ticket | default {})
        {
          msgs: ($acc.msgs | upsert $r.ticket ($prior_msgs | append $msgs))
          seen_by_ticket: ($acc.seen_by_ticket | upsert $r.ticket ($prior_seen | upsert $r.url $ev.seen))
          settled_prs: $acc.settled_prs
        }
      }
    }
  )
  let pruned_prs = if $prs == null { {} } else {
    let swept_urls = ($prs | each {|r| $r.url })
    $memo.prs | columns | where {|u| $u not-in $swept_urls } | reduce --fold {} {|u, acc| $acc | upsert $u null }
  }
  let settled_prs = ($pr_pass.settled_prs | merge $pruned_prs)
  let pr_actions = (
    $pr_pass.msgs | transpose ticket msgs | each {|t|
      let issue = ($issues | where {|i| $i.identifier == $t.ticket } | get 0?)
      {
        type: wake, ticket: $t.ticket, title: ($issue.title? | default ""),
        repo: (if $issue == null { null } else { repo-of $cfg $issue }),
        branch: ($issue.branchName? | default null),
        msg: ($t.msgs | str join "; "),
        memo: {prs: ($pr_pass.seen_by_ticket | get $t.ticket)}
      }
    }
  )

  # 4. Coordinators gone mid-ticket: redispatch up to max_redispatch, then stall
  let max = ($cfg.max_redispatch? | default 3)
  let stale_actions = (
    $issues
    | where {|i| (stale-candidate $cfg $i $sessions) and $i.comments? != null and $i.identifier not-in $cooling }
    | each {|i|
        let n_comments = (comments-of $i | where {|c| (own? $cfg $c) and ($c.body | str starts-with $"($marker) · ($i.identifier) · redispatched") } | length)
        let n_local = ($memo.redispatch | get --optional $i.identifier | default 0)
        let n = ([$n_comments $n_local] | math max)
        if $n < $max {
          {
            type: redispatch, ticket: $i.identifier, title: $i.title, issueId: $i.id,
            repo: (repo-of $cfg $i), branch: $i.branchName, n: ($n + 1), max: $max,
            pre: {redispatch: ({} | upsert $i.identifier ($n + 1))}
          }
        } else {
          {type: stall, ticket: $i.identifier, issueId: $i.id, max: $max}
        }
      }
  )

  # 5. Early spec gate for next cycle's tickets, at most two per cycle, once each
  let gate = (
    $issues
    | where {|i| (gate-candidate $cfg $i $memo) and $i.comments? != null }
    | where {|i| not (comments-of $i | any {|c| (own? $cfg $c) and ($c.body | str starts-with $"($marker) · ($i.identifier) · Clarifications needed") }) }
    | first 2
  )
  let gate_actions = ($gate | each {|i|
    {type: spec-gate, ticket: $i.identifier, repo: (repo-of $cfg $i), memo: {specGated: [$i.identifier]}}
  })

  mut settled = {}
  if not ($settled_prs | is-empty) { $settled = ($settled | upsert prs $settled_prs) }
  if not ($expired_cool | is-empty) { $settled = ($settled | upsert cooldown $expired_cool) }

  {
    actions: ($new_actions | append $answered_actions | append $pr_actions | append $stale_actions | append $gate_actions)
    settled: $settled
  }
}

# What each ticket waits on, from its Linear labels and open PRs; one row per ticket, the most urgent
# of WAITS. A sub-issue counts for its parent (the coordinator is named after the parent).
#   needs input            clarifications asked in a Linear comment (needs_spec_label)
#   needs plan validation  the slice plan is posted for approval (needs_plan_label)
#   draft ready            a draft PR waits for the owner's validation
#   waiting review         PRs out of draft, not approved yet: a coworker's turn
# Rows: {ticket waiting detail}; detail is the PR urls, or where to answer in Linear.
export def ticket-waits [cfg, issues: list, prs: list] {
  let open = ($prs | where {|r| $r.state == "open" and $r.ticket != "" })
  $issues
  | each {|i|
      let t = ($i.parent? | default $i.identifier)
      if (has-label $i $cfg.needs_spec_label?) {
        [{ticket: $t, waiting: "needs input", detail: $"clarifications on ($i.identifier) in Linear"}]
      } else if (has-label $i $cfg.needs_plan_label?) {
        [{ticket: $t, waiting: "needs plan validation", detail: $"plan on ($i.identifier) in Linear"}]
      } else { [] }
    }
  | flatten
  | append ($open | where draft | each {|r| {ticket: $r.ticket, waiting: "draft ready", detail: $r.url} })
  | append ($open | where {|r| not $r.draft and $r.review != "APPROVED" } | each {|r| {ticket: $r.ticket, waiting: "waiting review", detail: $r.url} })
  | group-by ticket
  | items {|ticket, rows|
      let top = ($rows | insert rank {|r| $WAITS | enumerate | where item == $r.waiting | get index.0 } | sort-by rank | get 0.waiting)
      {ticket: $ticket, waiting: $top, detail: ($rows | where waiting == $top | get detail | uniq | str join " ")}
    }
  | sort-by ticket
}
