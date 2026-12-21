# Table-driven tests for hooks/guard.nu: each row invokes the real hook with stdin JSON
# and checks exit code (2 blocked, 0 allowed), stderr rule name, and guard.log output.
use std/testing *
use std/assert

const HERE = path self .
const GUARD = ($HERE | path dirname | path dirname | path join "hooks" "guard.nu")

def make-repo [dir: string, branch: string, remote: string] {
  mkdir $dir
  ^git -C $dir init -q -b $branch
  ^git -C $dir remote add origin $remote
}

def invoke-guard [payload: string, log: string, cfg: string] {
  with-env { GUARD_LOG: $log, GUARD_CONFIG: $cfg } {
    $payload | ^nu $GUARD | complete
  }
}

def bash-payload [command: string, cwd: string] {
  {
    session_id: "test-session"
    cwd: $cwd
    hook_event_name: "PreToolUse"
    tool_name: "Bash"
    tool_input: { command: $command }
  } | to json --raw
}

@before-all
def setup [] {
  let tmp = (mktemp -d)
  let repo_main = ($tmp | path join "repo-main")
  let repo_feat = ($tmp | path join "repo-feat")
  let repo_exempt = ($tmp | path join "repo-exempt")
  make-repo $repo_main "main" "https://github.com/acme/guarded.git"
  make-repo $repo_feat "feat/x" "https://github.com/acme/guarded.git"
  make-repo $repo_exempt "main" "git@github.com:acme/exempt.git"
  let cfg = ($tmp | path join "guard.local.json")
  { main_push_ok: ["acme/exempt"] } | to json | save -f $cfg
  let log = ($tmp | path join "guard.log")
  { tmp: $tmp, repo_main: $repo_main, repo_feat: $repo_feat, repo_exempt: $repo_exempt, cfg: $cfg, log: $log }
}

@after-all
def teardown [] {
  let ctx = $in
  if ($ctx.tmp? | default "" | path exists) { rm -rf $ctx.tmp }
}

@test
def "guard blocks human gates in every spelling and allows safe commands" [] {
  let ctx = $in
  let cwd = $ctx.repo_feat
  let cases = [
    # Direct rules
    { label: "ready direct",          cmd: "gh pr ready 12",                             cwd: $cwd,             rule: "ready" }
    { label: "admin-merge direct",    cmd: "gh pr merge 12 --admin",                     cwd: $cwd,             rule: "admin-merge" }
    { label: "merge-now direct",      cmd: "gh pr merge 12 --squash",                    cwd: $cwd,             rule: "merge-now" }
    { label: "approve long flag",     cmd: "gh pr review 12 --approve",                  cwd: $cwd,             rule: "approve" }
    { label: "approve short flag",    cmd: "gh pr review 12 -a",                         cwd: $cwd,             rule: "approve" }
    { label: "approve cluster",       cmd: "gh pr review 12 -ab",                        cwd: $cwd,             rule: "approve" }
    { label: "force-push long",       cmd: "git push --force origin feat/x",             cwd: $cwd,             rule: "force-push" }
    { label: "force-push cluster",    cmd: "git push -uf origin feat/x",                 cwd: $cwd,             rule: "force-push" }
    { label: "force-push mirror",     cmd: "git push --mirror",                          cwd: $cwd,             rule: "force-push" }
    { label: "gh-api fused method",   cmd: "gh api -XPOST repos/a/b/issues",             cwd: $cwd,             rule: "gh-api-write" }
    { label: "gh-api field flag",     cmd: "gh api repos/a/b/issues -f title=x",         cwd: $cwd,             rule: "gh-api-write" }
    { label: "gh-api graphql",        cmd: "gh api graphql",                             cwd: $cwd,             rule: "gh-api-write" }
    # Global flags and flag order
    { label: "gh global -R",          cmd: "gh -R a/b pr ready 1",                       cwd: $cwd,             rule: "ready" }
    { label: "git global -C",         cmd: "git -C /tmp push -f",                        cwd: $cwd,             rule: "force-push" }
    { label: "admin flag before num", cmd: "gh pr merge --admin 1",                      cwd: $cwd,             rule: "admin-merge" }
    # Wrappers, shells, chains, substitutions, multi-line
    { label: "nu -c single quote",    cmd: "nu -c 'gh pr ready 1'",                      cwd: $cwd,             rule: "ready" }
    { label: "nu -c caret external",  cmd: 'nu -c "^gh pr merge 1 --admin"',             cwd: $cwd,             rule: "admin-merge" }
    { label: "nu run-external",       cmd: 'nu -c "run-external gh pr ready 1"',         cwd: $cwd,             rule: "ready" }
    { label: "bash -c",               cmd: 'bash -c "git push --force origin x"',        cwd: $cwd,             rule: "force-push" }
    { label: "sh -c",                 cmd: "sh -c 'gh pr review 1 -a'",                  cwd: $cwd,             rule: "approve" }
    { label: "env wrapper",           cmd: "env FOO=1 gh pr ready 1",                    cwd: $cwd,             rule: "ready" }
    { label: "leading var assign",    cmd: "FOO=1 gh pr ready 1",                        cwd: $cwd,             rule: "ready" }
    { label: "timeout wrapper",       cmd: "timeout 5 gh pr ready 1",                    cwd: $cwd,             rule: "ready" }
    { label: "xargs wrapper",         cmd: "xargs gh pr ready",                          cwd: $cwd,             rule: "ready" }
    { label: "absolute binary path",  cmd: "/usr/bin/gh pr ready 1",                     cwd: $cwd,             rule: "ready" }
    { label: "and chain",             cmd: "cd x && gh pr ready 1",                      cwd: $cwd,             rule: "ready" }
    { label: "semicolon chain",       cmd: "echo hi; git push -f",                       cwd: $cwd,             rule: "force-push" }
    { label: "pipe chain",            cmd: "echo | gh pr ready 1",                       cwd: $cwd,             rule: "ready" }
    { label: "cmd substitution",      cmd: "echo $(gh pr ready 1)",                      cwd: $cwd,             rule: "ready" }
    { label: "backtick sub",          cmd: "echo `gh pr ready 1`",                       cwd: $cwd,             rule: "ready" }
    { label: "multi-line command",    cmd: "git status\ngh pr ready 1",                  cwd: $cwd,             rule: "ready" }
    # Shell control flow
    { label: "for loop ready",        cmd: 'for n in 1 2 3; do gh pr ready $n; done',    cwd: $cwd,             rule: "ready" }
    { label: "if then ready",         cmd: "if true; then gh pr ready 1; fi",            cwd: $cwd,             rule: "ready" }
    { label: "while do force-push",   cmd: "while true; do git push --force origin x; done", cwd: $cwd,         rule: "force-push" }
    { label: "negated command",       cmd: "! gh pr ready 1",                            cwd: $cwd,             rule: "ready" }
    { label: "for loop allowed",      cmd: 'for n in 1 2; do gh pr view $n; done',       cwd: $cwd,             rule: null }
    # Refspecs and main-push
    { label: "plus main refspec",     cmd: "git push origin +main",                      cwd: $cwd,             rule: "force-push" }
    { label: "HEAD colon main",       cmd: "git push origin HEAD:main",                  cwd: $cwd,             rule: "main-push" }
    { label: "explicit main",         cmd: "git push origin main",                       cwd: $cwd,             rule: "main-push" }
    { label: "refs heads main",       cmd: "git push origin x:refs/heads/main",          cwd: $cwd,             rule: "main-push" }
    { label: "push --all",            cmd: "git push --all",                             cwd: $cwd,             rule: "main-push" }
    { label: "no refspec on main",    cmd: "git push",                                   cwd: $ctx.repo_main,   rule: "main-push" }
    { label: "no refspec on feat",    cmd: "git push",                                   cwd: $ctx.repo_feat,   rule: null }
    { label: "exempt repo on main",   cmd: "git push",                                   cwd: $ctx.repo_exempt, rule: null }
    # Unparseable input caught by fallback
    { label: "unbalanced quote gate", cmd: 'echo "unclosed && gh pr ready 1',            cwd: $cwd,             rule: "ready" }
    # Allowed commands
    { label: "ready --undo",          cmd: "gh pr ready 1 --undo",                       cwd: $cwd,             rule: null }
    { label: "auto-merge squash",     cmd: "gh pr merge 1 --auto --squash",              cwd: $cwd,             rule: null }
    { label: "disable auto-merge",    cmd: "gh pr merge 1 --disable-auto",               cwd: $cwd,             rule: null }
    { label: "pr view",               cmd: "gh pr view 1",                               cwd: $cwd,             rule: null }
    { label: "pr review comment",     cmd: "gh pr review 1 --comment -b hi",             cwd: $cwd,             rule: null }
    { label: "push feature branch",   cmd: "git push origin feat/x",                     cwd: $cwd,             rule: null }
    { label: "push -u feature",       cmd: "git push -u origin feat/x",                  cwd: $cwd,             rule: null }
    { label: "force-with-lease",      cmd: "git push --force-with-lease origin feat/x",  cwd: $cwd,             rule: null }
    { label: "gh api GET implicit",   cmd: "gh api repos/a/b/pulls/1/comments",          cwd: $cwd,             rule: null }
    { label: "gh api -X GET",         cmd: "gh api -X GET repos/a/b",                    cwd: $cwd,             rule: null }
    { label: "quoted data not cmd",   cmd: 'echo "gh pr ready 1"',                       cwd: $cwd,             rule: null }
    # Non-Bash tool and non-JSON stdin
    { label: "non-Bash tool",         raw: ({ tool_name: "Read", tool_input: { file_path: "a" } } | to json --raw), rule: null }
    { label: "non-JSON stdin",        raw: "not json at all",                                                       rule: null }
  ]

  mut blocked_count = 0
  for row in $cases {
    let payload = if ($row.raw? != null) { $row.raw } else { bash-payload $row.cmd $row.cwd }
    let res = (invoke-guard $payload $ctx.log $ctx.cfg)
    if $row.rule == null {
      assert equal $res.exit_code 0 $"expected allow (0) for ($row.label), got ($res.exit_code): ($res.stderr)"
    } else {
      $blocked_count = $blocked_count + 1
      assert equal $res.exit_code 2 $"expected block (2) for ($row.label), got ($res.exit_code): ($res.stderr)"
      assert ($res.stderr | str contains $"guard: blocked \(($row.rule)\):") $"stderr missing rule ($row.rule) for ($row.label): ($res.stderr)"
    }
  }

  let log_lines = (open --raw $ctx.log | lines)
  assert equal ($log_lines | length) $blocked_count "each block appends one line to guard.log"
  assert not ($log_lines | any {|l| $l | str contains "gh pr ready" }) "guard.log never records the command text"
}
