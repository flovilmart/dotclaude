# lock.nu — atomic mkdir-based locks with stale-owner recovery.

const POLL = 100ms
const OWNER_GRACE = 2sec

def pid-alive [pid: string] {
  ($pid =~ '^\d+$') and ((do { ^ps -p $pid } | complete).exit_code == 0)
}

def read-owner [lock: string] {
  let f = $"($lock)/owner"
  if ($f | path exists) { try { open --raw $f | str trim } catch { "" } } else { "" }
}

def lock-age [lock: string] {
  let m = (try { ls -D -a $lock | get 0?.modified? } catch { null })
  if $m == null { null } else { (date now) - $m }
}

def is-stale [lock: string, stale: duration] {
  let age = (lock-age $lock)
  if $age == null { return false }
  if $age > $stale { return true }
  let owner = (read-owner $lock)
  # Wait OWNER_GRACE when owner is absent to avoid racing a creator between mkdir and mv.
  if $owner == "" { $age > $OWNER_GRACE } else { not (pid-alive $owner) }
}

def remove-lock [lock: string] {
  let doomed = $"($lock).rm.($nu.pid).((date now) | into int)"
  if (do { ^mv $lock $doomed } | complete).exit_code == 0 {
    try { rm -rf $doomed } catch { }
    true
  } else {
    false
  }
}

export def lock-owner [dir: string, name: string] {
  read-owner $"($dir | path expand)/($name).lock"
}

export def with-lock [
  dir: string
  name: string
  body: closure
  --wait: duration = 30sec
  --stale: duration = 10min
] {
  let base = ($dir | path expand)
  mkdir $base
  let lock = $"($base)/($name).lock"
  let deadline = ((date now) + $wait)
  let me = ($nu.pid | into string)
  loop {
    if (do { ^mkdir $lock } | complete).exit_code == 0 {
      $me | save --force $"($lock)/owner.tmp"
      mv --force $"($lock)/owner.tmp" $"($lock)/owner"
      break
    }
    if (is-stale $lock $stale) and (remove-lock $lock) {
      continue
    }
    if (date now) >= $deadline {
      error make { msg: $"lock ($name) is busy" }
    }
    sleep $POLL
  }
  try {
    do $body
  } finally {
    let cur = (read-owner $lock)
    if $cur == $me or $cur == "" { remove-lock $lock | ignore }
  }
}
