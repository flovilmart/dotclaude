# Tests for quote.nu: POSIX sh single-quote escaping.
use std/testing *
use std/assert
use ../quote.nu shell-quote

@test
def "shell-quote round trips hostile strings through sh" [] {
  let cases = [
    "plain"
    "it's"
    '$(touch x)'
    '`id`'
    "a;b"
    'a"b'
    'a\b'
    "two\nlines"
    ""
  ]
  for s in $cases {
    let r = (do { ^sh -c $"printf %s (shell-quote $s)" } | complete)
    assert equal $r.exit_code 0
    assert equal $r.stdout $s
  }
}
