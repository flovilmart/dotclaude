# Tests for events.nu: size-based log rotation and byte-offset cursor reads.
use std/testing *
use std/assert
use ../events.nu *

@before-each
def setup [] { {dir: (mktemp -d --tmpdir | str trim)} }

@after-each
def teardown [] { rm -rf $in.dir }

@test
def "append-line rotates past max-bytes moving old file and bumping generation" [] {
  let p = $"($in.dir)/events.log"
  append-line $p "12345" --max-bytes 10
  append-line $p "67890" --max-bytes 10
  assert equal ($"($p).1" | path exists) false
  append-line $p "after" --max-bytes 10
  assert equal (open --raw $"($p).1") "12345\n67890\n"
  assert equal (open --raw $p) "after\n"
  assert equal (open --raw $"($p).gen" | str trim) "2"
  append-line $p "more-bytes!" --max-bytes 10
  append-line $p "third" --max-bytes 10
  assert equal (open --raw $"($p).1") "after\nmore-bytes!\n"
  assert equal (open --raw $p) "third\n"
  assert equal (open --raw $"($p).gen" | str trim) "3"
}

@test
def "read-new returns new lines once and keeps the same cursor when nothing grew" [] {
  let d = $in.dir
  let p = $"($d)/events.log"
  append-line $p "one"
  append-line $p "two"
  let r1 = (read-new $d)
  assert equal $r1 {lines: ["one", "two"], cursor: "1 8"}
  $r1.cursor | save --force $"($d)/events.cursor"
  assert equal (read-new $d) {lines: [], cursor: "1 8"}
  append-line $p "three"
  assert equal (read-new $d) {lines: ["three"], cursor: "1 14"}
}

@test
def "a rotation between reads delivers old tail then new file without loss or duplicates" [] {
  let d = $in.dir
  let p = $"($d)/events.log"
  append-line $p "first" --max-bytes 10
  let r1 = (read-new $d)
  assert equal $r1 {lines: ["first"], cursor: "1 6"}
  $r1.cursor | save --force $"($d)/events.cursor"
  append-line $p "second" --max-bytes 10
  append-line $p "third" --max-bytes 10
  append-line $p "fourth" --max-bytes 10
  let r2 = (read-new $d)
  assert equal $r2 {lines: ["second", "third", "fourth"], cursor: "2 13"}
  $r2.cursor | save --force $"($d)/events.cursor"
  assert equal (read-new $d) {lines: [], cursor: "2 13"}
  # A gap larger than one generation starts at the beginning of the current file.
  append-line $p "gen3-a" --max-bytes 10
  append-line $p "gen3-b" --max-bytes 10
  append-line $p "gen4-a" --max-bytes 10
  assert equal (read-new $d) {lines: ["gen4-a"], cursor: "4 7"}
}

@test
def "an old line count cursor migrates and returns only later lines" [] {
  let d = $in.dir
  let p = $"($d)/events.log"
  "🤖 alpha\nbeta\ngamma\n" | save --force $p
  "2" | save --force $"($d)/events.cursor"
  let r1 = (read-new $d)
  assert equal $r1 {lines: ["gamma"], cursor: "1 22"}
  $r1.cursor | save --force $"($d)/events.cursor"
  assert equal (read-new $d) {lines: [], cursor: "1 22"}
}

@test
def "a partial last line without a newline waits until complete" [] {
  let d = $in.dir
  let p = $"($d)/events.log"
  "complete\npart" | save --force $p
  let r1 = (read-new $d)
  assert equal $r1 {lines: ["complete"], cursor: "1 9"}
  $r1.cursor | save --force $"($d)/events.cursor"
  assert equal (read-new $d) {lines: [], cursor: "1 9"}
  "ial\n" | save --append $p
  assert equal (read-new $d) {lines: ["partial"], cursor: "1 17"}
}
