# Tests for to-draft.nu: it moves a PR from ready to draft and does nothing else.
# No GitHub: a fake `gh` on PATH logs its arguments.
use std/testing *
use std/assert
use ../to-draft.nu

const HERE = path self .

# Run to-draft.nu with a fake `gh`; returns the exit code and the calls the fake saw
def run-script [...args: string] {
  let bin = (mktemp -d --tmpdir | str trim)
  let log = (mktemp --tmpdir | str trim)
  "#!/bin/sh\necho \"$*\" >> \"$FAKE_GH_LOG\"\n" | save $"($bin)/gh"
  chmod +x $"($bin)/gh"
  let script = ($HERE | path dirname | path join "to-draft.nu")
  let r = (with-env {PATH: ($env.PATH | prepend $bin), FAKE_GH_LOG: $log} { ^nu $script ...$args | complete })
  {code: $r.exit_code, stderr: $r.stderr, calls: (open --raw $log | lines)}
}

@test
def "a PR number goes to gh pr ready with the undo flag" [] {
  assert equal (to-draft gh-args "12") ["pr" "ready" "12" "--undo"]
}

@test
def "a PR URL and a repository pass the checks" [] {
  let url = "https://github.com/acme/app/pull/7"
  assert equal (to-draft gh-args $url "acme/app") ["pr" "ready" $url "--undo" "--repo" "acme/app"]
}

@test
def "anything else than a number or a PR URL is refused" [] {
  for bad in ["" "12 --repo x" "12;rm" "--help" "feat/branch" "https://example.com/pull/1" "$(id)"] {
    let msg = (try { to-draft gh-args $bad; "accepted" } catch {|e| $e.msg })
    assert ($msg | str contains "is not a PR number") $"accepted: ($bad)"
  }
}

@test
def "a repository must be owner and name" [] {
  let msg = (try { to-draft gh-args "12" "acme"; "accepted" } catch {|e| $e.msg })
  assert ($msg | str contains "not an owner/name repository")
}

@test
def "the script calls gh once with the undo flag" [] {
  let r = (run-script "12")
  assert equal $r.code 0
  assert equal $r.calls ["pr ready 12 --undo"]
}

@test
def "a refused argument never reaches gh" [] {
  let r = (run-script "12; gh pr merge 12 --admin")
  assert not equal $r.code 0
  assert equal $r.calls []
}
