# quote.nu — POSIX sh single-quote escaping for command strings passed to sh -c or tmux.

# Quote one argument for POSIX sh (wrap in '...', escaping each ' as '\'').
export def shell-quote [s: string] {
  $"'($s | str replace --all "'" "'\\''")'"
}
