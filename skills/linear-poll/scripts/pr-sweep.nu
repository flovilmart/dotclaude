#!/usr/bin/env nu
# pr-sweep.nu <repo-path> [--limit 50] [--parse-branch <name>]   (--limit is for the merged list; open PRs: up to 100)
#
# One JSON row per pull request of the connected GitHub user in <repo-path>:
# every open PR, plus the most recent merged PRs (no date window). The ticket id
# is derived from the branch name (first "KEY-123" token, upper-cased), which is
# how the poll routes events to the coordinator session named after the ticket.
#
# Row: {number url title branch base ticket state draft ci review requested
#       mergeable autoMerge updatedAt mergedAt}
#   state:   open | merged
#   ci:      pass | fail | pending | none
#   review:  APPROVED | CHANGES_REQUESTED | REVIEW_REQUIRED | ""
#   requested: logins (or team slugs) whose review is requested; empty on a
#            non-draft PR = the owner just marked it ready, ask the coworker
#
# --parse-branch <name> only prints the ticket id for that branch name (used by selftest).

def ci-state [rollup] {
  let checks = ($rollup | default [])
  if ($checks | is-empty) { return "none" }
  let states = (
    $checks
    | each {|c| ($c.conclusion? | default ($c.state? | default "")) | str uppercase }
  )
  if ($states | any {|s| $s in ["FAILURE" "ERROR" "TIMED_OUT" "CANCELLED" "ACTION_REQUIRED" "STARTUP_FAILURE"] }) {
    "fail"
  } else if ($states | any {|s| $s in ["PENDING" "IN_PROGRESS" "QUEUED" "EXPECTED" "WAITING" ""] }) {
    "pending"
  } else {
    "pass"
  }
}

def ticket-of [branch: string] {
  let m = ($branch | parse --regex '(?i)(?P<t>[a-z][a-z0-9]*-[0-9]+)')
  if ($m | is-empty) { "" } else { $m.0.t | str uppercase }
}

def to-row [pr, state: string] {
  {
    number: $pr.number
    url: $pr.url
    title: ($pr.title? | default "")
    branch: ($pr.headRefName? | default "")
    base: ($pr.baseRefName? | default "")
    ticket: (ticket-of ($pr.headRefName? | default ""))
    state: $state
    draft: ($pr.isDraft? | default false)
    ci: (ci-state ($pr.statusCheckRollup? | default []))
    review: ($pr.reviewDecision? | default "")
    requested: ($pr.reviewRequests? | default [] | each {|r| $r.login? | default ($r.slug? | default ($r.name? | default "")) } | where {|x| $x != "" })
    mergeable: ($pr.mergeable? | default "")
    autoMerge: (($pr.autoMergeRequest? | default null) != null)
    updatedAt: ($pr.updatedAt? | default "")
    mergedAt: ($pr.mergedAt? | default "")
  }
}

def main [repo_path?: string, --limit: int = 50, --parse-branch: string = ""] {
  if $parse_branch != "" {
    print (ticket-of $parse_branch)
    return
  }
  if $repo_path == null {
    error make { msg: "usage: pr-sweep.nu <repo-path> [--limit 50]" }
  }
  cd $repo_path
  let fields = "number,url,title,headRefName,baseRefName,isDraft,updatedAt,mergedAt,reviewDecision,reviewRequests,mergeable,statusCheckRollup,autoMergeRequest"

  let open = (
    do { ^gh pr list --author "@me" --state open --limit 100 --json $fields } | complete
  )
  if $open.exit_code != 0 {
    error make { msg: $"gh pr list --state open failed: ($open.stderr | str trim)" }
  }
  let open_rows = ($open.stdout | from json | default [] | each {|pr| to-row $pr "open" })

  let merged = (
    do { ^gh pr list --author "@me" --state merged --limit $limit --json $fields } | complete
  )
  if $merged.exit_code != 0 {
    error make { msg: $"gh pr list --state merged failed: ($merged.stderr | str trim)" }
  }
  let merged_rows = ($merged.stdout | from json | default [] | each {|pr| to-row $pr "merged" })

  print ($open_rows | append $merged_rows | to json --raw)
}
