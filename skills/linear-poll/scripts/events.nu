# events.nu — bounded append-only logs with size rotation and byte-offset cursor reads.

def file-size [path: string] {
  if ($path | path exists) { ls -a $path | get 0.size | into int } else { 0 }
}

def read-gen [path: string] {
  let g = $"($path).gen"
  if ($g | path exists) { try { open --raw $g | str trim | into int } catch { 1 } } else { 1 }
}

# Byte offset just after `count` lines in `path` (for one-time migration of the old line-count cursor).
def offset-after-lines [path: string, count: int] {
  if $count <= 0 or not ($path | path exists) { return 0 }
  ^head -n $count -- $path | into binary | bytes length
}

# Read complete newline-terminated lines from `path` starting at byte `offset`.
def read-complete [path: string, offset: int] {
  if (file-size $path) <= $offset { return {lines: [], consumed: 0} }
  let raw = (^tail -c $"+($offset + 1)" -- $path | into binary)
  let last_nl = ($raw | bytes index-of -e 0x[0a])
  if $last_nl < 0 { return {lines: [], consumed: 0} }
  {lines: ($raw | bytes at ..$last_nl | decode utf-8 | lines), consumed: ($last_nl + 1)}
}

def parse-cursor [cursor_file: string, events: string, gen: int] {
  if not ($cursor_file | path exists) { return {gen: $gen, offset: 0} }
  let raw = (open --raw $cursor_file | str trim)
  if $raw == "" { return {gen: $gen, offset: 0} }
  let parts = ($raw | split row -r '\s+')
  if ($parts | length) == 1 {
    {gen: $gen, offset: (offset-after-lines $events ($parts.0 | into int))}
  } else {
    {gen: ($parts.0 | into int), offset: ($parts.1 | into int)}
  }
}

# Append `line` to `path`, rotating `path` -> `path.1` and bumping `path.gen` first if larger than `max-bytes`.
export def append-line [path: string, line: string, --max-bytes: int = 524288] {
  if (file-size $path) > $max_bytes {
    mv --force $path $"($path).1"
    ((read-gen $path) + 1) | into string | save --force $"($path).gen.tmp"
    mv --force $"($path).gen.tmp" $"($path).gen"
  }
  $"($line)\n" | save --append $path
}

export def end-cursor [dir: string] {
  let events = $"($dir)/events.log"
  $"((read-gen $events)) ((file-size $events))"
}

# Return complete lines written to `<dir>/events.log` since `<dir>/events.cursor` and the new cursor.
export def read-new [dir: string] {
  let events = $"($dir)/events.log"
  let gen = (read-gen $events)
  let c = (parse-cursor $"($dir)/events.cursor" $events $gen)
  if $gen == $c.gen {
    if not ($events | path exists) { return {lines: [], cursor: $"($c.gen) ($c.offset)"} }
    let size = (file-size $events)
    if $size == $c.offset { return {lines: [], cursor: $"($gen) ($c.offset)"} }
    let start = if $size < $c.offset { 0 } else { $c.offset }
    let r = (read-complete $events $start)
    return {lines: $r.lines, cursor: $"($gen) ($start + $r.consumed)"}
  }
  if $gen == ($c.gen + 1) {
    let old = (read-complete $"($events).1" $c.offset)
    let cur = (read-complete $events 0)
    return {lines: ($old.lines | append $cur.lines), cursor: $"($gen) ($cur.consumed)"}
  }
  let cur = (read-complete $events 0)
  {lines: $cur.lines, cursor: $"($gen) ($cur.consumed)"}
}
