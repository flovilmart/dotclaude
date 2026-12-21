# Tests for lock.nu: atomic mkdir locks, waiting, stale recovery, cleanup on error, timeout.
use std/testing *
use std/assert
use ../lock.nu *

const HERE = path self .

@before-each
def setup [] { {dir: (mktemp -d --tmpdir | str trim)} }

@after-each
def teardown [] { rm -rf $in.dir }

@test
def "with-lock runs body returns value and removes lock" [] {
  let d = $in.dir
  let val = (with-lock $d sample {||
    assert equal ($"($d)/sample.lock" | path exists) true
    assert equal (lock-owner $d sample) ($nu.pid | into string)
    "result-42"
  })
  assert equal $val "result-42"
  assert equal ($"($d)/sample.lock" | path exists) false
}

@test
def "a second caller waits for the first and never overlaps" [] {
  let d = $in.dir
  let log = $"($d)/times.log"
  let scripts = ($HERE | path join .. | path expand)
  let snippet = 'use lock.nu with-lock; with-lock $env.LOCK_DIR shared {|| let s = (date now | into int); sleep 300ms; let e = (date now | into int); $"($s) ($e)\n" | save --append $env.LOCK_LOG } --wait 5sec'
  [1 2] | par-each {|_|
    with-env {LOCK_DIR: $d, LOCK_LOG: $log} {
      cd $scripts
      ^nu -c $snippet
    }
  } | ignore
  let rows = (open --raw $log | lines | each {|l| $l | split row " " | each {|x| $x | into int } })
  assert equal ($rows | length) 2
  let sorted = ($rows | sort-by {|r| $r.0 })
  assert ($sorted.0.1 <= $sorted.1.0)
}

@test
def "a lock whose owner pid is dead is stolen" [] {
  let d = $in.dir
  let lock = $"($d)/stale.lock"
  ^mkdir $lock
  "999999" | save --force $"($lock)/owner"
  ^touch -t 202001010000 $lock
  let val = (with-lock $d stale {|| "stolen" } --wait 1sec)
  assert equal $val "stolen"
  assert equal ($lock | path exists) false
}

@test
def "an error in the body releases the lock and propagates" [] {
  let d = $in.dir
  let err = (try {
    with-lock $d failing {|| error make { msg: "boom" } }
    ""
  } catch {|e| $e.msg })
  assert equal $err "boom"
  assert equal ($"($d)/failing.lock" | path exists) false
}

@test
def "a lock held by a live pid times out with is busy" [] {
  let d = $in.dir
  let lock = $"($d)/held.lock"
  ^mkdir $lock
  $nu.pid | into string | save --force $"($lock)/owner"
  let err = (try {
    with-lock $d held {|| "never" } --wait 300ms
    ""
  } catch {|e| $e.msg })
  assert ($err | str contains "is busy")
  assert equal ($lock | path exists) true
}
