#!/usr/bin/env bash

# Ctrl-C when the machines need long to stop, or do not stop at all.
#
# This shows a weak point and fails only if it gets much worse: the client
# takes down one connection after the other and waits for each, so the times
# add up. It is only so for `localhost`, where the client starts the daemon
# itself. A real ssh is killed at once.

source common.sh
source worst-ctrlc-common.sh

makeMachine machine-fast

# Its daemon needs a second to stop, for example to delete a big build
# directory.
cat > "$TEST_ROOT/bin/machine-slow-stop" <<EOF
#!$SHELL
trap : TERM
nix-daemon "\$@"
sleep 1
EOF
chmod +x "$TEST_ROOT/bin/machine-slow-stop"

cat > "$TEST_ROOT/frozen.nix" <<'NIX'
{ configNix, sync }:
with import configNix;
let
  build =
    name: buildCommand:
    mkDerivation {
      inherit buildCommand;
      name = "worst-ctrlc-${name}";
      WORST_CTRLC_BUILDER = sync;
    };
  long =
    name:
    build name ''
      touch ${sync}/${name}-started
      sleep 100
      echo ${name} > $out
    '';
  quick = name: build name "echo ${name} > $out";
in
map long [
  "slow-1"
  "slow-2"
  "slow-3"
  "slow-4"
  "frozen-1"
  "frozen-2"
  "frozen-3"
]
++ map quick [
  "quick-0"
  "quick-1"
  "quick-2"
]
NIX

instantiate "$TEST_ROOT/frozen.nix"

builders=$(machine machine-fast 1)
warmUp quick-0

allStarted() { # NAME...
    local name
    for name in "$@"; do
        [[ -e $sync/$name-started ]] || return 1
    done
}

# Four machines that need a second to stop.
slowToStop() {
    mark=slow-to-stop
    names=(slow-1 slow-2 slow-3 slow-4)
    builders=$(machine machine-slow-stop 4)
    drvsOf "${names[@]}"
    startClient nix-store --realise "${drvs[@]}" "${options[@]}" --builders "$builders"
    waitFor 60 allStarted "${names[@]}" || wrong "the builds did not start"
    ctrlC || wrong "the client ended before the Ctrl-C"
    waitForClient 40
    checkInterrupted
    checkLeftovers
    builders=$(machine machine-fast 1)
    nextBuild quick-1
    result "$mark: 4 builds, each daemon needs 1000ms to stop: $after $next"
    if (( endedAfter > 3000 )); then
        result "WEAK POINT: the client waits for one daemon after the other, ${endedAfter}ms for 4 builds where about 1000ms would do"
    fi
}

# Three machines that do not answer at all, and a user who presses again.
notAnswering() {
    local pid frozen=()
    names=(frozen-1 frozen-2 frozen-3)
    builders=$(machine machine-fast 3)
    drvsOf "${names[@]}"
    startClient nix-store --realise "${drvs[@]}" "${options[@]}" --builders "$builders"
    waitFor 60 allStarted "${names[@]}" || wrong "the builds did not start"

    findProcesses
    for pid in "${daemons[@]}"; do
        # Not the hooks of the old code.
        if command grep -qs -- --stdio "/proc/$pid/cmdline"; then
            kill -STOP "$pid" || true
            frozen+=("$pid")
        fi
    done
    (( ${#frozen[@]} == 3 )) || wrong "expected 3 daemons, found ${#frozen[@]}"

    ctrlC || wrong "the client ended before the Ctrl-C"
    waitForClient 75 2000 4000
    checkInterrupted
    findProcesses
    findLocks
    result "$mark: 3 builds, Ctrl-C pressed 3 times: client-ended-after=${endedAfter}ms status=$exitStatus" \
        "left-then: daemons=${#daemons[@]} builders=${#helpers[@]} locks=${#locks[@]}"
    for pid in "${daemons[@]}" "${helpers[@]}"; do
        result "$mark: left behind: $(describeProcess "$pid")"
    done
    if (( endedAfter > 8000 )); then
        result "WEAK POINT: 10 seconds for each frozen daemon, one after the other, and pressing Ctrl-C again does not help"
    fi

    # The old code leaves them, and nothing would ever wake them up.
    killMarked
    checkLeftovers
    builders=$(machine machine-fast 1)
    nextBuild quick-2
    result "$mark: after killing what was left: $after $next"
}

slowToStop
mark=frozen
if roundFits 110; then
    notAnswering
fi

mark=end
finish
