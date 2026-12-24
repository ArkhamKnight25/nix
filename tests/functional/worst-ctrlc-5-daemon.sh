#!/usr/bin/env bash

# Ctrl-C when the client talks to a `nix daemon`, as on NixOS. The remote
# builds run in the daemon's worker for this client, which does not get the
# signal. It must notice that the client is gone.

source common.sh
source worst-ctrlc-common.sh

makeMachine machine-fast
makeMachine machine-slow-login "sleep 30"

# `$cstore` is the store of the daemon here.
sock="$TEST_ROOT/dSocket2"
daemonLog="$logs/daemon"

cat > "$TEST_ROOT/daemon.nix" <<'NIX'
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
      sleep 60
      echo ${name} > $out
    '';
in
rec {
  # In this order the builds take turns between two equal machines.
  mix = map long [
    "mix-1"
    "mix-2"
    "mix-3"
    "mix-4"
    "mix-5"
    "mix-6"
  ];
  locked = map long [
    "locked-1"
    "locked-2"
  ];
  quick-0 = build "quick-0" "echo quick-0 > $out";
  quick-1 = build "quick-1" "echo quick-1 > $out";
  quick-2 = build "quick-2" "echo quick-2 > $out";
  all = mix ++ locked ++ [
    quick-0
    quick-1
    quick-2
  ];
}
NIX

instantiate "$TEST_ROOT/daemon.nix" -A all

# `WORST_CTRLC` goes from here to the daemon's workers and to the machines that
# they start.
WORST_CTRLC="$TEST_ROOT" NIX_REMOTE='' nix --extra-experimental-features nix-command daemon \
    --store "local?root=$cstore" --socket-path "$sock" < /dev/null 2> "$daemonLog" &
acceptor=$!
log=$daemonLog
for _ in $(seq 100); do
    [[ -S $sock ]] && break
    kill -0 "$acceptor" 2> /dev/null || fail "the daemon died"
    sleep 0.1
done
[[ -S $sock ]] || fail "the daemon did not start"

viaDaemon=(--argstr configNix "$config_nix" --argstr sync "$sync" --store "unix://$sock" -j0
    --option build-poll-interval 1 -vvv)

# Like `nextBuild`, but through the daemon. Not `nix-build`, which wants to read
# the `.drv` file from the client's store directory when it is done.
nextBuildViaDaemon() { # NAME
    local status=0 began
    clock
    began=$now
    atMost 60
    WORST_CTRLC="$TEST_ROOT" timeout -k 5 "$limit" nix build -f "$TEST_ROOT/daemon.nix" "$1" "${viaDaemon[@]}" \
        --builders "$builders" --no-link < /dev/null > "$log.next.out" 2> "$log.next" || status=$?
    clock
    next="next-build=ok($(( now - began ))ms)"
    if (( status != 0 )); then
        next="next-build=FAILED($status)"
        wrong "the next build failed with $status: $(tail -n 1 "$log.next" | cut -c 1-200)"
    fi
    # Until the daemon's worker is gone too, it protects the output from being
    # deleted.
    for _ in $(seq 100); do
        findProcesses
        (( ${#daemons[@]} > 0 )) || break
        sleep 0.1
    done
    checkOutputs "$1"
    (( valid == 1 )) || wrong "the next build left no valid output"
}

mark=warm-up
log="$logs/$mark"
: > "$log"
builders=$(machine machine-fast 2)
nextBuildViaDaemon quick-0
if (( wrongs > 0 )); then
    wrongLogs=("$log.next" "$daemonLog")
    fail "a normal build through the daemon does not work"
fi
findCode "$log.next"

# Ctrl-C now, and look at everything. Sets `outcome`.
press() { # NAME OF THE NEXT BUILD
    ctrlC || wrong "the client ended before the Ctrl-C"
    waitForClient 15
    releaseLock
    checkInterrupted
    checkLeftovers
    builders=$(machine machine-fast 2)
    nextBuildViaDaemon "$1"
    outcome="$after $next"
}

### Two builds run, one logs in, one waits for its turn, two wait for a slot.

mark=daemon-mix
builders="$(machine machine-slow-login 2) ; $(machine machine-fast 2)"
startClient nix-build "$TEST_ROOT/daemon.nix" -A mix "${viaDaemon[@]}" --builders "$builders" --no-out-link

mixIsReady() {
    local file n=0
    for file in "$sync"/mix-*-started; do
        [[ ! -e $file ]] || n=$(( n + 1 ))
    done
    (( n == 2 )) && logHas "^connecting to 'ssh-ng://localhost?remote-program=machine-slow-login"
}
if ! waitFor 20 mixIsReady; then
    if [[ $code == hook ]]; then
        result "$mark: the old code logs in for one build after the other, so it hangs in the first login"
    else
        wrong "two builds should run while another one logs in"
    fi
fi
sleepMs 500
press quick-1
result "$mark: accepted=$(seen "building '.*' on '") logging-in=$(seen "connecting to '") $outcome"

### Both builds wait for the upload lock, which another program holds.

bothWait() {
    local n
    n=$(command grep -c "waiting for the upload lock to '" "$log") || true
    (( n >= 2 ))
}

mark=daemon-upload-lock
if roundFits 80; then
    holdLock "$(lockFile machine-fast).upload-lock"
    startClient nix-build "$TEST_ROOT/daemon.nix" -A locked "${viaDaemon[@]}" --builders "$builders" --no-out-link
    waitFor 30 bothWait || wrong "the builds do not wait for the upload lock"
    sleepMs 300
    press quick-2
    result "$mark: waiting=$(seen "waiting for the upload lock to '") $outcome"
fi

if crash=$(command grep -m 1 -e "Nix crashed" -e "Assertion .* failed" -e "unexpected unrecoverable" "$daemonLog"); then
    wrong "a worker of the daemon crashed: $crash"
    wrongLogs+=("$daemonLog")
fi

mark=end
finish
