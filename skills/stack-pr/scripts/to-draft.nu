#!/usr/bin/env nu
# to-draft.nu <pr> [--repo <owner/name>]
#
# Convert a pull request back to a draft, so the owner validates it again.
#
# This is the only way an agent changes the ready state of a PR. A direct `gh pr ready`
# is denied (settings.json deny rules and the pi permission policy), because marking a PR
# ready is the owner's sign-off. This script has `--undo` built in, so it can only move a
# PR from ready to draft.
#
# <pr> is a PR number or a GitHub PR URL.

# Arguments for `gh`, after the checks. Errors on anything that is not a PR number or URL.
export def gh-args [pr: string, repo: string = ""] {
  if $pr !~ '^([0-9]+|https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+)$' {
    error make { msg: $"to-draft: '($pr)' is not a PR number or a GitHub PR URL" }
  }
  if $repo != "" and $repo !~ '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' {
    error make { msg: $"to-draft: '($repo)' is not an owner/name repository" }
  }
  ["pr" "ready" $pr "--undo"] ++ (if $repo == "" { [] } else { ["--repo" $repo] })
}

def main [pr: string, --repo: string = ""] {
  let args = (gh-args $pr $repo)
  ^gh ...$args
}
