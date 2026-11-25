# Tests for sessions.nu: finding pi coordinators in the process list.
use std/testing *
use std/assert
use ../sessions.nu parse-pi-ps

@test
def "a pi coordinator is found by its name and its agent file" [] {
  let ps = "  501 pi --name PROD-5530 · Separate Google and Microsoft calendar… --append-system-prompt /Users/me/.pi/agent/agents/ticket-coordinator.md /skill:ticket-workflow PROD-5530"
  assert equal (parse-pi-ps $ps) [{pid: 501, name: "PROD-5530 · Separate Google and Microsoft calendar…"}]
}

@test
def "a pi started through node or with a model flag is found too" [] {
  let ps = [
    "12 /opt/homebrew/bin/node /opt/homebrew/bin/pi --name PROD-1 · Fix it --append-system-prompt /x/ticket-coordinator.md /skill:ticket-workflow PROD-1"
    "13 /usr/local/bin/pi --name PROD-2 --append-system-prompt /x/ticket-coordinator.md --model m /skill:ticket-workflow PROD-2"
  ] | str join "\n"
  assert equal (parse-pi-ps $ps | get name) ["PROD-1 · Fix it" "PROD-2"]
}

@test
def "other pi sessions and other processes are not coordinators" [] {
  let ps = [
    "20 pi --name my-session"
    "21 pi --mode json -p task"
    "22 sh -c 'cd /x && pi' '--name' 'PROD-3' '--append-system-prompt' '/x/ticket-coordinator.md'"
    "23 vim ticket-coordinator.md"
  ] | str join "\n"
  assert equal (parse-pi-ps $ps) []
}
