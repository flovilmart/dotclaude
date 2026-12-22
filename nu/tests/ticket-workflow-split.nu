# ticket-workflow keeps full-lane steps in full-lane.md so lean-lane coordinators do not load them.
use std/testing *
use std/assert

const HERE = path self .
const FULL_LANE_ONLY = [plan.js subtask.js "Workflow({" spec-challenger slice-planner design-challenger]

def repo-root [] { $HERE | path join ../.. | path expand }
def skill-dir [] { repo-root | path join skills ticket-workflow }
def read-doc [name: string] { open --raw (skill-dir | path join $name) }

def strip-lanes-and-pointers [text: string] {
  mut in_lanes = false
  mut kept = []
  for row in ($text | lines | enumerate) {
    let line = $row.item
    if ($line =~ '^## Lanes\s*$') {
      $in_lanes = true
      continue
    }
    if $in_lanes and ($line =~ '^## ') {
      $in_lanes = false
    }
    if $in_lanes or ($line | str contains "full-lane.md") {
      continue
    }
    $kept = ($kept | append $row)
  }
  $kept
}

@test
def "full-lane doc exists and SKILL points to it" [] {
  assert ((skill-dir | path join full-lane.md) | path exists) "skills/ticket-workflow/full-lane.md missing"
  assert ((read-doc "SKILL.md") | str contains "skills/ticket-workflow/full-lane.md") "SKILL.md does not mention skills/ticket-workflow/full-lane.md"
}

@test
def "SKILL keeps full-lane details out of shared sections" [] {
  let kept = (strip-lanes-and-pointers (read-doc "SKILL.md"))
  let hits = ($kept | each {|r|
    $FULL_LANE_ONLY
    | where {|tok| $r.item | str contains $tok }
    | each {|tok| $"SKILL.md:($r.index + 1) contains `($tok)`: ($r.item | str trim)" }
  } | flatten)
  assert equal $hits [] $"full-lane terms found in SKILL.md:\n($hits | str join (char nl))"
}

@test
def "full-lane doc holds the saved workflow steps" [] {
  let text = (read-doc "full-lane.md")
  assert ($text | str contains "plan.js") "full-lane.md missing plan.js"
  assert ($text | str contains "subtask.js") "full-lane.md missing subtask.js"
}

@test
def "every ticket-workflow markdown path mentioned in SKILL exists" [] {
  let refs = ((read-doc "SKILL.md") | parse -r 'skills/ticket-workflow/(?<file>[A-Za-z0-9._-]+\.md)' | get file | uniq)
  assert (($refs | length) > 0) "expected SKILL.md to reference at least one skills/ticket-workflow/*.md file"
  let missing = ($refs | where {|f| not ((skill-dir | path join $f) | path exists) })
  assert equal $missing [] $"missing referenced files: ($missing | str join ', ')"
}
