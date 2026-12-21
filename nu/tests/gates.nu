# Tests for the human gates in settings.json: agents never mark a PR ready, never approve,
# never merge past branch protection, never force-push, never write through `gh api`.
# The deny rules are matched the way Claude Code matches a Bash rule: `*` matches any characters,
# and a trailing " *" makes the arguments optional. Each command below is one command unit
# (Claude Code splits a chain and matches each unit alone).
use std/testing *
use std/assert

const HERE = path self .

def settings [] { open ($HERE | path dirname | path dirname | path join "settings.json") }

# The patterns of the Bash rules in a list of rules
def bash-patterns [rules: list<string>] {
  $rules | where {|r| $r =~ '^Bash\(.*\)$' } | each {|r| $r | str replace -r '^Bash\((.*)\)$' '$1' }
}

def pattern-matches [pattern: string, command: string] {
  mut re = ($pattern | split row "*" | each {|p| $p | str escape-regex } | str join ".*")
  if ($re | str ends-with " .*") {
    $re = ($re | str substring 0..<(($re | str length) - 3)) + "( .*)?"
  }
  $command =~ $"\(?s)^($re)$"
}

def denied [command: string] {
  let deny = (bash-patterns (settings).permissions.deny)
  $deny | any {|p| pattern-matches $p $command }
}

@test
def "the matcher follows the rules of the Claude Code docs" [] {
  assert (pattern-matches "git status *" "git status")
  assert (pattern-matches "git status *" "git status -s")
  assert not (pattern-matches "git status *" "git statusx")
  assert (pattern-matches "gh *pr ready*" "gh -R a/b pr ready 3")
  assert not (pattern-matches "gh *pr ready*" "gh pr view 3")
}

@test
def "a PR is never marked ready by an agent" [] {
  for c in [
    "gh pr ready 12" "gh pr ready" "gh pr ready 12 --undo" "gh -R acme/app pr ready 12"
    "gh pr ready https://github.com/acme/app/pull/12"
  ] { assert (denied $c) $"not denied: ($c)" }
  assert not ((settings).permissions.allow | any {|r| $r | str contains "pr ready" })
}

@test
def "a PR is never approved by an agent" [] {
  for c in [
    "gh pr review 12 --approve" "gh pr review --approve" "gh pr review 12 --approve -b ok"
    "gh pr review 12 -a" "gh pr review -a 12" "gh pr review -a" "gh -R acme/app pr review 12 --approve"
  ] { assert (denied $c) $"not denied: ($c)" }
  for c in ["gh pr review 12 --comment -b hi" "gh pr review 12 --request-changes -b no"] {
    assert not (denied $c) $"denied: ($c)"
  }
}

@test
def "a PR never merges past branch protection" [] {
  for c in [
    "gh pr merge 12 --admin" "gh pr merge --admin 12" "gh pr merge 12 --squash --admin"
    "gh pr merge 12 --admin --auto --squash" "gh -R acme/app pr merge 12 --admin"
  ] { assert (denied $c) $"not denied: ($c)" }
  for c in ["gh pr merge 12 --auto --squash" "gh pr merge 12 --squash" "gh pr merge 12 --auto --merge"] {
    assert not (denied $c) $"denied: ($c)"
  }
  assert ((settings).permissions.allow | any {|r| $r == "Bash(gh pr merge:*)" }) "auto-merge needs gh pr merge to stay allowed"
}

@test
def "a force push is denied and a lease push is not" [] {
  for c in [
    "git push --force" "git push --force origin x" "git push origin x --force" "git push origin --force x"
    "git push -f origin x" "git push origin x -f" "git push -f" "git push origin +x"
    "git -C ../wt push --force origin x"
  ] { assert (denied $c) $"not denied: ($c)" }
  for c in [
    "git push" "git push origin feat/x" "git push -u origin feat/x" "git push origin feat/fix-flag"
    "git push --force-with-lease origin feat/x" "git push --force-with-lease=feat/x origin feat/x"
  ] { assert not (denied $c) $"denied: ($c)" }
}

@test
def "gh api reads and never writes" [] {
  for c in [
    "gh api -X PUT repos/a/b/pulls/1/merge" "gh api repos/a/b/pulls/1/merge -X PUT" "gh api repos/a/b -XDELETE"
    "gh api --method POST repos/a/b/issues" "gh api repos/a/b/issues -f title=x" "gh api -f title=x repos/a/b/issues"
    "gh api repos/a/b/issues -F n=1" "gh api -F n=1 repos/a/b/issues" "gh api repos/a/b/issues --field n=1"
    "gh api repos/a/b/issues --raw-field n=1" "gh api repos/a/b --input body.json" "gh api graphql -f query=x"
  ] { assert (denied $c) $"not denied: ($c)" }
  for c in ["gh api repos/a/b/pulls/1/comments" "gh api repos/a/b/pulls/1/comments --paginate"] {
    assert not (denied $c) $"denied: ($c)"
  }
}

@test
def "the sanctioned way back to draft is not denied" [] {
  assert not (denied "nu ~/.claude/skills/stack-pr/scripts/to-draft.nu 12")
  assert not (denied "nu /Users/me/.claude/skills/stack-pr/scripts/to-draft.nu 12 --repo acme/app")
}
