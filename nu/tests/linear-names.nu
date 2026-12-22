# Skills, agents and docs must reference current Linear MCP tool names, never the removed
# snake_case ones or PR-gating tools in allowed-tools.
use std/testing *
use std/assert

const HERE = path self .
const OLD_NAMES = [save_issue get_issue save_comment list_comments list_issues list_teams list_cycles list_issue_statuses]
const KNOWN_TOOLS = [RetrieveEntities ListIssues SearchEntities UpdateIssue CreateIssue PostComment EditComment ListTeams ListCycles GetCurrentUser]
const FORBIDDEN_ALLOWED = [SubmitPullRequestReview UpdatePullRequest MergePullRequest]

def doc-files [] {
  let root = ($HERE | path join ../.. | path expand)
  [skills agents docs]
  | each {|d| glob $"($root)/($d)/**/*.md" }
  | flatten
  | where {|f|
      let rel = ($f | path relative-to $root)
      not ($rel | str starts-with "skills/.trash/") and not ($rel | str ends-with ".local.md") and not ($rel =~ '(^|/)tests/')
    }
  | each {|f| {path: ($f | path relative-to $root), text: (open --raw $f)} }
}

@test
def "no removed Linear tool names remain" [] {
  let pattern = '\b(' + ($OLD_NAMES | str join "|") + ')\b'
  let hits = (doc-files | each {|f|
    $f.text | lines | enumerate | where {|l| $l.item =~ $pattern }
    | each {|l| $"($f.path):($l.index + 1): ($l.item | str trim)" }
  } | flatten)
  assert equal $hits [] $"removed Linear tool names found:\n($hits | str join (char nl))"
}

@test
def "every Linear MCP tool reference is a known current tool" [] {
  let bad = (doc-files | each {|f|
    $f.text | parse -r 'mcp__plugin_linear_linear__(?<name>[A-Za-z0-9_]+)' | get name
    | where {|n| $n not-in $KNOWN_TOOLS } | each {|n| $"($f.path): ($n)" }
  } | flatten | uniq)
  assert equal $bad [] $"unknown Linear MCP tools:\n($bad | str join (char nl))"
}

@test
def "human-gate PR tools are never in allowed-tools" [] {
  let pattern = ($FORBIDDEN_ALLOWED | str join "|")
  let hits = (doc-files | each {|f|
    $f.text | lines | enumerate
    | where {|l| ($l.item =~ '^allowed-tools:') and ($l.item =~ $pattern) }
    | each {|l| $"($f.path):($l.index + 1): ($l.item | str trim)" }
  } | flatten)
  assert equal $hits [] $"forbidden Linear PR tools in allowed-tools:\n($hits | str join (char nl))"
}

# settings.json: the allow list names only current Linear tools, and the three tools that
# approve, mark ready or merge a PR through Linear are denied (they bypass the human gates).
def settings-rules [] {
  open ($HERE | path join ../../settings.json | path expand) | get permissions
}

@test
def "settings allow only current Linear tool names" [] {
  let bad = (settings-rules | get allow
    | where {|r| $r =~ '^mcp__plugin_linear_linear__' }
    | each {|r| $r | str replace 'mcp__plugin_linear_linear__' '' }
    | where {|n| $n not-in $KNOWN_TOOLS })
  assert equal $bad [] $"settings.json allows unknown Linear tools: ($bad | str join ', ')"
}

@test
def "settings deny the Linear tools that bypass the human gates" [] {
  let deny = (settings-rules | get deny)
  for t in $FORBIDDEN_ALLOWED {
    assert ($"mcp__plugin_linear_linear__($t)" in $deny) $"not denied: ($t)"
    assert not ($"mcp__plugin_linear_linear__($t)" in (settings-rules | get allow)) $"allowed: ($t)"
  }
}
