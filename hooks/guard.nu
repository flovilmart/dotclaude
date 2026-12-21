#!/usr/bin/env nu
# PreToolUse hook for Bash: blocks human-gate commands across shells, wrappers and chains.
# Exit 2 blocks (stderr shown to agent); exit 0 allows. Never crashes into fail-open.

const SHELLS = ["sh" "bash" "zsh" "dash" "ksh" "fish" "nu" "nushell"]
const KEYWORDS = ["if" "then" "elif" "else" "do" "while" "until" "!"]
const MAX_DEPTH = 8
const MESSAGES = {
  ready: "Agents never mark a PR ready: the owner does. To move a PR back to draft: nu ~/.claude/skills/stack-pr/scripts/to-draft.nu <n>"
  admin-merge: "Agents never merge with --admin."
  merge-now: "Agents only enable auto-merge: gh pr merge <n> --auto --squash"
  approve: "Agents never approve a PR."
  force-push: "Agents never force-push. Use --force-with-lease on feature branches."
  main-push: "Agents never push directly to main or master."
  gh-api-write: "gh api is read-only for agents."
}

def at [xs: list<string>, i: int] {
  if $i < ($xs | length) { $xs | get $i } else { "" }
}

# Scan balanced (...) starting right after opening '(', respecting quotes and escapes.
def scan-parens [chars: list<string>, start: int] {
  let n = ($chars | length)
  mut i = $start; mut depth = 1; mut out = ""
  while $i < $n {
    let c = ($chars | get $i)
    if $c == "'" {
      $out = $out + $c; $i = $i + 1
      while $i < $n and ($chars | get $i) != "'" { $out = $out + ($chars | get $i); $i = $i + 1 }
      if $i >= $n { error make { msg: "unbalanced single quote" } }
      $out = $out + "'"; $i = $i + 1
    } else if $c == '"' {
      $out = $out + $c; $i = $i + 1
      while $i < $n and ($chars | get $i) != '"' {
        let dc = ($chars | get $i)
        if $dc == '\' and ($i + 1) < $n { $out = $out + $dc + ($chars | get ($i + 1)); $i = $i + 2 } else { $out = $out + $dc; $i = $i + 1 }
      }
      if $i >= $n { error make { msg: "unbalanced double quote" } }
      $out = $out + '"'; $i = $i + 1
    } else if $c == '\' and ($i + 1) < $n {
      $out = $out + $c + ($chars | get ($i + 1)); $i = $i + 2
    } else if $c == "(" {
      $depth = $depth + 1; $out = $out + $c; $i = $i + 1
    } else if $c == ")" {
      $depth = $depth - 1
      if $depth == 0 { return { body: $out, next: ($i + 1) } }
      $out = $out + $c; $i = $i + 1
    } else {
      $out = $out + $c; $i = $i + 1
    }
  }
  error make { msg: "unbalanced $(" }
}

# Scan `...` starting right after opening backtick.
def scan-backtick [chars: list<string>, start: int, in_dquote: bool] {
  let n = ($chars | length)
  mut i = $start; mut out = ""
  while $i < $n {
    let c = ($chars | get $i)
    if $c == '\' and ($i + 1) < $n {
      let nc = ($chars | get ($i + 1))
      $out = $out + (if $nc in ["`" '\' "$"] or ($in_dquote and $nc == '"') { $nc } else { $c + $nc })
      $i = $i + 2
    } else if $c == "`" {
      return { body: $out, next: ($i + 1) }
    } else {
      $out = $out + $c; $i = $i + 1
    }
  }
  error make { msg: "unbalanced backtick" }
}

# Split shell/nu source into simple command arg lists and embedded substitution bodies.
def tokenize [src: string] {
  let chars = ($src | split chars)
  let n = ($chars | length)
  mut cmds = []; mut cur = []; mut word = ""; mut in_word = false; mut subs = []; mut i = 0
  while $i < $n {
    let c = ($chars | get $i)
    let nx = (at $chars ($i + 1))
    if $c == "#" and (not $in_word) {
      while $i < $n and ($chars | get $i) != "\n" { $i = $i + 1 }
    } else if $c in [" " "\t" "\r"] {
      if $in_word { $cur = ($cur | append $word); $word = ""; $in_word = false }
      $i = $i + 1
    } else if $c in ["\n" ";" "(" ")" "{" "}"] or $c == "|" or ($c == "&" and $nx != ">") {
      if $in_word { $cur = ($cur | append $word); $word = ""; $in_word = false }
      if ($cur | is-not-empty) { $cmds = ($cmds | append [$cur]); $cur = [] }
      let step = if ($c == "|" and $nx in ["|" "&"]) or ($c == "&" and $nx == "&") { 2 } else { 1 }
      $i = $i + $step
    } else if (($c == ">" or $c == "<") and $nx == "&") or ($c == "&" and $nx == ">") {
      $word = $word + $c + $nx; $in_word = true; $i = $i + 2
    } else if $c == "$" and $nx == "(" {
      let r = (scan-parens $chars ($i + 2))
      $subs = ($subs | append $r.body); $in_word = true; $i = $r.next
    } else if $c == "`" {
      let r = (scan-backtick $chars ($i + 1) false)
      $subs = ($subs | append $r.body); $word = $word + $r.body; $in_word = true; $i = $r.next
    } else if $c == "'" {
      let interp = ($word | str ends-with "$")
      $in_word = true; $i = $i + 1
      while $i < $n and ($chars | get $i) != "'" {
        let sc = ($chars | get $i)
        if $interp and $sc == '\' and ($i + 1) < $n { $word = $word + ($chars | get ($i + 1)); $i = $i + 2 } else if $interp and $sc == "(" {
          let r = (scan-parens $chars ($i + 1)); $subs = ($subs | append $r.body); $i = $r.next
        } else { $word = $word + $sc; $i = $i + 1 }
      }
      if $i >= $n { error make { msg: "unbalanced single quote" } }
      $i = $i + 1
    } else if $c == '"' {
      let interp = ($word | str ends-with "$")
      $in_word = true; $i = $i + 1
      while $i < $n and ($chars | get $i) != '"' {
        let dc = ($chars | get $i); let dn = (at $chars ($i + 1))
        if $dc == '\' {
          if ($i + 1) >= $n { error make { msg: "unbalanced double quote" } }
          $word = $word + (if $dn in ['"' '\' "$" "`"] { $dn } else { $dc + $dn }); $i = $i + 2
        } else if $dc == "$" and $dn == "(" {
          let r = (scan-parens $chars ($i + 2)); $subs = ($subs | append $r.body); $i = $r.next
        } else if $dc == "`" {
          let r = (scan-backtick $chars ($i + 1) true); $subs = ($subs | append $r.body); $i = $r.next
        } else if $interp and $dc == "(" {
          let r = (scan-parens $chars ($i + 1)); $subs = ($subs | append $r.body); $i = $r.next
        } else { $word = $word + $dc; $i = $i + 1 }
      }
      if $i >= $n { error make { msg: "unbalanced double quote" } }
      $i = $i + 1
    } else if $c == '\' {
      if $nx == "\n" { $i = $i + 2 } else if ($i + 1) < $n { $word = $word + $nx; $in_word = true; $i = $i + 2 } else { $word = $word + $c; $in_word = true; $i = $i + 1 }
    } else {
      $word = $word + $c; $in_word = true; $i = $i + 1
    }
  }
  if $in_word { $cur = ($cur | append $word) }
  if ($cur | is-not-empty) { $cmds = ($cmds | append [$cur]) }
  { cmds: $cmds, subs: $subs }
}

# Remove shell redirection tokens (e.g. 2>&1, > file) so argv parsing sees real args.
def strip-redirs [tokens: list<string>] {
  mut out = []; mut i = 0; let n = ($tokens | length)
  while $i < $n {
    let t = ($tokens | get $i)
    if $t =~ '^(?:\d*[<>]{1,3}|&>>?)$' { $i = $i + 2 } else if $t =~ '^(?:\d*[<>]&?\d+|\d*[<>]\S+|&>\S+)$' { $i = $i + 1 } else { $out = ($out | append $t); $i = $i + 1 }
  }
  $out
}

def norm-prog [raw: string] { $raw | str replace -r '^\^' '' | split row "/" | last }

# Skip leading wrapper flags (and optional VAR=val tokens) to reach the wrapped command.
def skip-flags [args: list<string>, val_flags: list<string>, skip_vars: bool] {
  mut i = 0; let n = ($args | length)
  while $i < $n {
    let a = ($args | get $i)
    if $a == "--" { return ($args | skip ($i + 1)) }
    if $skip_vars and ($a =~ '^[A-Za-z_][A-Za-z0-9_]*=') { $i = $i + 1; continue }
    if $a == "-" { $i = $i + 1; continue }
    if not ($a | str starts-with "-") { break }
    $i = $i + (if $a in $val_flags { 2 } else { 1 })
  }
  $args | skip $i
}

def resolve-dir [base: string, rel: string] {
  if ($rel | str starts-with "/") or ($rel | str starts-with "~") { $rel | path expand } else if $base != "" { $base | path join $rel } else { $rel }
}

def current-branch [dir: string] {
  if $dir == "" or (not ($dir | path exists)) { return "" }
  let r = (^git -C $dir branch --show-current | complete)
  if $r.exit_code == 0 { $r.stdout | str trim } else { "" }
}

def is-main-push-exempt [dir: string] {
  if $dir == "" or (not ($dir | path exists)) { return false }
  let cfg = ($env.GUARD_CONFIG? | default ("~/.claude/guard.local.json" | path expand))
  if not ($cfg | path exists) { return false }
  let ok = (try { (open --raw $cfg | from json).main_push_ok? | default [] } catch { [] })
  if ($ok | is-empty) { return false }
  let r = (^git -C $dir remote get-url origin | complete)
  if $r.exit_code != 0 { return false }
  let url = ($r.stdout | str trim | str replace -r '/+$' '' | str replace -r '\.git$' '')
  let slug = ($url | parse -r '[:/](?<slug>[^/:]+/[^/:]+)$' | get 0?.slug? | default "" | str lowercase)
  if $slug == "" { return false }
  ($ok | each {|x| $x | str lowercase }) | any {|x| $x == $slug }
}

def check-gh [args: list<string>] {
  let rest = (skip-flags $args ["-R" "--repo" "--hostname"] false)
  if ($rest | is-empty) { return null }
  if $rest.0 == "pr" {
    let sub_args = (skip-flags ($rest | skip 1) ["-R" "--repo"] false)
    let action = (at $sub_args 0); let tail = ($sub_args | skip 1)
    if $action == "ready" {
      if not ($tail | any {|t| $t in ["--undo" "--undo=true"] }) { return "ready" }
    } else if $action == "merge" {
      if ($tail | any {|t| $t in ["--admin" "--admin=true"] }) { return "admin-merge" }
      if not ($tail | any {|t| $t in ["--auto" "--auto=true" "--disable-auto" "--disable-auto=true"] }) { return "merge-now" }
    } else if $action == "review" {
      mut j = 0; let m = ($tail | length)
      while $j < $m {
        let a = ($tail | get $j)
        if $a == "--" { break }
        if $a in ["--approve" "--approve=true"] { return "approve" }
        if $a in ["-b" "--body" "-F" "--body-file" "-R" "--repo"] { $j = $j + 2; continue }
        if ($a | str starts-with "-") and (not ($a | str starts-with "--")) {
          for ch in ($a | str substring 1.. | split chars) {
            if $ch == "a" { return "approve" }
            if $ch in ["b" "F" "R"] { break }
          }
        }
        $j = $j + 1
      }
    }
  } else if $rest.0 == "api" {
    let tail = ($rest | skip 1); mut j = 0; let m = ($tail | length); mut dd = false
    while $j < $m {
      let a = ($tail | get $j)
      if not $dd and $a == "--" { $dd = true; $j = $j + 1; continue }
      if not $dd and ($a | str starts-with "--") {
        if $a == "--method" {
          if ((at $tail ($j + 1)) | str uppercase) != "GET" { return "gh-api-write" }
          $j = $j + 2; continue
        } else if ($a | str starts-with "--method=") {
          if ($a | str substring 9.. | str uppercase) != "GET" { return "gh-api-write" }
        } else if $a in ["--field" "--raw-field" "--input"] or ($a =~ '^--(field|raw-field|input)=') {
          return "gh-api-write"
        } else if $a in ["--header" "--jq" "--template" "--preview" "--hostname" "--cache"] {
          $j = $j + 2; continue
        }
      } else if not $dd and ($a | str starts-with "-") and ($a != "-") {
        let chars = ($a | str substring 1.. | split chars); let cn = ($chars | length)
        mut k = 0; mut skip_next = false
        while $k < $cn {
          let ch = ($chars | get $k)
          if $ch in ["f" "F"] { return "gh-api-write" }
          if $ch == "X" {
            let fused = ($chars | skip ($k + 1) | str join)
            let v = if $fused != "" { $fused } else { $skip_next = true; at $tail ($j + 1) }
            if ($v | str uppercase) != "GET" { return "gh-api-write" }
            break
          }
          if $ch in ["H" "q" "t" "p"] { if ($k + 1) == $cn { $skip_next = true }; break }
          $k = $k + 1
        }
        $j = $j + (if $skip_next { 2 } else { 1 }); continue
      } else if $a =~ '^/?graphql(\?.*)?$' {
        return "gh-api-write"
      }
      $j = $j + 1
    }
  }
  null
}

def check-git [args: list<string>, cwd: string] {
  mut i = 0; let n = ($args | length); mut dir = $cwd
  while $i < $n {
    let a = ($args | get $i)
    if $a == "-C" { $dir = (resolve-dir $dir (at $args ($i + 1))); $i = $i + 2 } else if ($a | str starts-with "-C") and ($a | str length) > 2 {
      $dir = (resolve-dir $dir ($a | str substring 2..)); $i = $i + 1
    } else if $a in ["-c" "--git-dir" "--work-tree" "--namespace" "--config-env"] { $i = $i + 2 } else if ($a | str starts-with "-") { $i = $i + 1 } else { break }
  }
  let rest = ($args | skip $i)
  if ($rest | is-empty) or $rest.0 != "push" { return null }
  let tail = ($rest | skip 1); mut force = false; mut all_f = false; mut tags_f = false; mut has_repo = false
  mut pos = []; mut dd = false; mut j = 0; let m = ($tail | length)
  while $j < $m {
    let a = ($tail | get $j)
    if not $dd and $a == "--" { $dd = true; $j = $j + 1; continue }
    if not $dd and ($a | str starts-with "--") {
      if $a in ["--force" "--force=true" "--mirror"] { $force = true } else if $a in ["--all" "--branches"] { $all_f = true } else if $a == "--tags" { $tags_f = true } else if $a == "--repo" { $has_repo = true; $j = $j + 2; continue } else if ($a | str starts-with "--repo=") { $has_repo = true } else if $a in ["--push-option" "--receive-pack" "--exec"] { $j = $j + 2; continue }
    } else if not $dd and ($a | str starts-with "-") and ($a != "-") {
      let chars = ($a | str substring 1.. | split chars); mut skip_next = false
      for ch in ($chars | enumerate) {
        if $ch.item == "f" { $force = true }
        if $ch.item == "o" { if ($ch.index + 1) == ($chars | length) { $skip_next = true }; break }
      }
      $j = $j + (if $skip_next { 2 } else { 1 }); continue
    } else { $pos = ($pos | append $a) }
    $j = $j + 1
  }
  if $force or ($pos | any {|p| $p | str starts-with "+" }) { return "force-push" }
  let refspecs = if $has_repo { $pos } else { $pos | skip 1 }
  mut targets_main = $all_f
  if not $targets_main {
    if ($refspecs | is-not-empty) {
      for r in $refspecs {
        let clean = ($r | str replace -r '^\+' '')
        let dst = if ($clean | str contains ":") { $clean | split row ":" | last } else { $clean }
        let br = ($dst | str replace -r '^refs/heads/' '')
        if $br in ["main" "master"] or ($br == "HEAD" and ((current-branch $dir) in ["main" "master"])) { $targets_main = true; break }
      }
    } else if (not $tags_f) and ((current-branch $dir) in ["main" "master"]) { $targets_main = true }
  }
  if $targets_main and (not (is-main-push-exempt $dir)) { return "main-push" }
  null
}

def check-command [tokens: list<string>, cwd: string, depth: int] {
  if $depth > $MAX_DEPTH { return null }
  mut rest = (strip-redirs $tokens)
  while ($rest | is-not-empty) and (($rest.0 in $KEYWORDS) or ($rest.0 =~ '^[A-Za-z_][A-Za-z0-9_]*=')) { $rest = ($rest | skip 1) }
  if ($rest | is-empty) { return null }
  let prog = (norm-prog $rest.0); let args = ($rest | skip 1)
  match $prog {
    "gh" => (check-gh $args)
    "git" => (check-git $args $cwd)
    "env" => {
      mut i = 0; let n = ($args | length)
      while $i < $n {
        let a = ($args | get $i)
        if $a == "--" { break }
        if $a in ["-S" "--split-string"] {
          let h = (check-text (at $args ($i + 1)) $cwd ($depth + 1)); if $h != null { return $h }
          $i = $i + 2; continue
        } else if ($a | str starts-with "--split-string=") {
          let h = (check-text ($a | str substring 15..) $cwd ($depth + 1)); if $h != null { return $h }
        } else if $a in ["-u" "--unset" "-C" "--chdir" "-P" "-a"] {
          $i = $i + 2; continue
        } else if (not ($a | str starts-with "-")) and (not ($a =~ '^[A-Za-z_][A-Za-z0-9_]*=')) { break }
        $i = $i + 1
      }
      check-command (skip-flags $args ["-u" "--unset" "-C" "--chdir" "-S" "--split-string" "-P" "-a"] true) $cwd ($depth + 1)
    }
    "command" => {
      if ($args | take while {|a| ($a | str starts-with "-") and $a != "--" } | any {|f| $f in ["-v" "-V"] }) { return null }
      check-command (skip-flags $args [] false) $cwd ($depth + 1)
    }
    "exec" => (check-command (skip-flags $args ["-a"] false) $cwd ($depth + 1))
    "time" => (check-command (skip-flags $args ["-o" "-f"] false) $cwd ($depth + 1))
    "nohup" => (check-command (skip-flags $args [] false) $cwd ($depth + 1))
    "run-external" => (check-command (skip-flags $args [] false) $cwd ($depth + 1))
    "nice" => (check-command (skip-flags $args ["-n" "--adjustment"] false) $cwd ($depth + 1))
    "sudo" => (check-command (skip-flags $args ["-u" "--user" "-g" "--group" "-C" "-D" "--chdir" "-h" "--host" "-p" "--prompt" "-r" "--role" "-t" "--type" "-T" "-U" "--other-user" "-R" "--chroot"] true) $cwd ($depth + 1))
    "timeout" => (check-command ((skip-flags $args ["-k" "--kill-after" "-s" "--signal"] false) | skip 1) $cwd ($depth + 1))
    "xargs" => (check-command (skip-flags $args ["-I" "-J" "-L" "-l" "-n" "-P" "-s" "-E" "-e" "-d" "-a" "-R" "-S" "--replace" "--max-lines" "--max-args" "--max-procs" "--max-chars" "--eof" "--delimiter" "--arg-file" "--process-slot-var"] false) $cwd ($depth + 1))
    "eval" => {
      let inner = (skip-flags $args [] false)
      if ($inner | is-empty) { null } else { check-text ($inner | str join " ") $cwd ($depth + 1) }
    }
    _ if $prog in $SHELLS => {
      mut i = 0; let n = ($args | length)
      while $i < $n {
        let a = ($args | get $i)
        if $a == "--" { break }
        if ($a | str starts-with "--commands=") { return (check-text ($a | str substring 11..) $cwd ($depth + 1)) }
        if $a == "--commands" or ($a =~ '^-[A-Za-z]*c$') { return (check-text (at $args ($i + 1)) $cwd ($depth + 1)) }
        if $prog in ["nu" "nushell"] and ($a | str starts-with "--execute=") { return (check-text ($a | str substring 10..) $cwd ($depth + 1)) }
        if $prog in ["nu" "nushell"] and $a in ["-e" "--execute"] { return (check-text (at $args ($i + 1)) $cwd ($depth + 1)) }
        $i = $i + 1
      }
      null
    }
    _ => null
  }
}

def check-text [src: string, cwd: string, depth: int] {
  if $depth > $MAX_DEPTH { return (fallback-scan $src) }
  let parsed = (tokenize $src)
  for sub in $parsed.subs { let h = (check-text $sub $cwd ($depth + 1)); if $h != null { return $h } }
  for cmd in $parsed.cmds { let h = (check-command $cmd $cwd ($depth + 1)); if $h != null { return $h } }
  null
}

# Conservative regex scan used if tokenization fails (e.g. unbalanced quotes) or any error occurs.
def fallback-scan [raw: string] {
  if ($raw =~ '(?s)\bgh\b.*\bpr\b.*\bready\b') and (not ($raw =~ '--undo')) { return "ready" }
  if ($raw =~ '(?s)\bpr\s+merge\b.*--admin\b') or ($raw =~ '(?s)\bgh\b.*\bpr\b.*\bmerge\b.*--admin\b') { return "admin-merge" }
  if ($raw =~ '(?s)\bgh\b.*\bpr\b.*\bmerge\b') and (not ($raw =~ '(--auto|--disable-auto)')) { return "merge-now" }
  if ($raw =~ '(?s)\bpr\s+review\b.*(--approve\b|\s-[A-Za-z]*a(\s|$))') or ($raw =~ '(?s)\bgh\b.*\bpr\b.*\breview\b.*--approve\b') { return "approve" }
  if ($raw =~ '(?s)\bgit\b.*\bpush\b.*(--force([^-\w]|$)|\s-[A-Za-z]*f([^-\w]|$)|--mirror([^-\w]|$)|\s\+)') { return "force-push" }
  if ($raw =~ '(?is)\bgh\b.*\bapi\b.*(\bgraphql\b|-X\s*(POST|PUT|PATCH|DELETE)|--method[=\s]+(POST|PUT|PATCH|DELETE)|\s-[fF](\s|$)|\s--(raw-)?field\b|\s--input\b)') { return "gh-api-write" }
  null
}

def emit-block [rule: string, cwd: string] {
  try {
    let log_path = ($env.GUARD_LOG? | default ("~/.claude/agent-workflow/guard.log" | path expand))
    mkdir ($log_path | path dirname)
    let ts = (date now | date to-timezone utc | format date "%Y-%m-%dT%H:%M:%SZ")
    $"($ts)\t($rule)\t($cwd)\n" | save --append --raw $log_path
  }
  print -e $"guard: blocked \(($rule)\): ($MESSAGES | get $rule)"
  exit 2
}

def main [] {
  let stdin = $in
  let raw = if ($stdin != null) { try { $stdin | into string } catch { "" } } else { try { open --raw /dev/stdin | into string } catch { "" } }
  let event = (try { $raw | from json } catch { null })
  if not ($event | describe | str starts-with "record") { exit 0 }
  if ($event.tool_name? | default "") != "Bash" { exit 0 }
  let cmd = ($event.tool_input?.command? | default "")
  if ($cmd | describe) != "string" or ($cmd | str trim) == "" { exit 0 }
  let cwd = ($event.cwd? | default "")
  let rule = (try { check-text $cmd $cwd 0 } catch { try { fallback-scan $cmd } catch { null } })
  if $rule != null { emit-block $rule $cwd }
  exit 0
}
