# Tests for timing.nu: kind of command, stage of agent, and the two tables.
use std/testing *
use std/assert
use ../timing.nu *

@test
def "a check command has the kind of the check" [] {
  assert equal (kind-of "pnpm turbo run lint --filter=tato-meeting-monitor") "lint"
  assert equal (kind-of "npx oxfmt --check packages/tato-app") "format"
  assert equal (kind-of "pnpm tato-domain test -- src/rad/tests/lib/a.test.ts") "test"
  assert equal (kind-of "pnpm turbo run typecheck -- --checkers 1") "typecheck"
  assert equal (kind-of "pnpm tato-domain build") "build"
  assert equal (kind-of "pnpm knip") "knip"
  assert equal (kind-of "pnpm --filter tato-data db:check:ci") "db"
}

@test
def "several checks in one command join in a fixed order" [] {
  assert equal (kind-of "pnpm turbo run typecheck lint --filter=...[origin/main]") "lint+typecheck"
  assert equal (kind-of "cd /w && pnpm lint && pnpm tato-app test") "lint+test"
}

@test
def "a fix command is an autofix" [] {
  assert equal (kind-of "env -C ../.. oxlint packages/tato-app --fix") "autofix"
  assert equal (kind-of "pnpm turbo run fix") "autofix"
}

@test
def "a file name does not decide the kind" [] {
  assert equal (kind-of "pnpm tato-app test -- tests/lint.test.ts") "test"
  assert equal (kind-of "node --import tsx --test packages/x/tests/format.test.ts") "test"
}

@test
def "what comes after a pipe is not counted" [] {
  assert equal (kind-of "pnpm turbo run lint 2>&1 | tail -50") "lint"
  assert equal (kind-of "pnpm turbo run lint | rg test") "lint"
}

@test
def "git and reading commands are not checks" [] {
  assert equal (kind-of "git diff --name-only origin/main...HEAD -- tests/") "git"
  assert equal (kind-of "git status && git log --oneline -3") "git"
  assert equal (kind-of "rg -n lint packages/tato-app") "read"
  assert equal (kind-of "cd /w && ls tests && cat package.json") "read"
  assert equal (kind-of "curl -s localhost:3000/health") "other"
}

@test
def "an env assignment before the program is ignored" [] {
  assert equal (kind-of "CI=1 pnpm tato-app test") "test"
}

@test
def "an agent type and label give the stage" [] {
  assert equal (stage-of "verifier" "verify r1") "verify"
  assert equal (stage-of "code-challenger" "review r2") "review"
  assert equal (stage-of "implementer" "implement prod-1-s1-x") "implement"
  assert equal (stage-of "implementer" "fix review r1") "fix"
  assert equal (stage-of "smoke-tester" "smoke r1") "smoke"
  assert equal (stage-of "" "") "other"
  assert equal (stage-of "repo-scout" "scout") "repo-scout"
}

def row [stage: string, kind: string, ms: int, id: string = "a1"] {
  {stage: $stage, kind: $kind, ms: $ms, agent_id: $id, command: "x"}
}

@test
def "calls of one stage and kind are summed and the biggest comes first" [] {
  let t = (by-stage-kind [
    (row verify test 60000)
    (row verify test 120000)
    (row verify test 180000)
    (row verify lint 6000)
    (row implement test 12000)
  ])
  assert equal ($t | first | select stage kind calls median_s total_min) {stage: verify, kind: test, calls: 3, median_s: 120.0, total_min: 6.0}
  assert equal ($t | length) 3
  assert equal ($t | where stage == verify and kind == lint | first | get share) "2%"
}

@test
def "the p90 of 10 calls is the 9th" [] {
  let rows = (1..10 | each {|i| row verify test ($i * 1000) })
  assert equal (by-stage-kind $rows | first | get p90_s) 9.0
}

@test
def "wall time and command time are compared per stage" [] {
  let rows = [(row verify test 300000 a1) (row verify lint 60000 a1) (row implement test 120000 a2)]
  let runs = [
    {agent_id: a1, stage: verify, wall_min: 10.0}
    {agent_id: a2, stage: implement, wall_min: 20.0}
    {agent_id: a3, stage: smoke, wall_min: 5.0}
  ]
  let t = (by-stage-wall $rows $runs)
  assert equal ($t | length) 2
  assert equal ($t | first | select stage agents wall_min command_min command_share) {stage: implement, agents: 1, wall_min: 20.0, command_min: 2.0, command_share: "10%"}
  assert equal ($t | last | get command_share) "60%"
}
