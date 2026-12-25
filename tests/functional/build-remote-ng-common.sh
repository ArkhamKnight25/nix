# shellcheck shell=bash

# Shared by the `build-remote-ng-*.sh` tests, which build on `ssh-ng://`
# machines, and by some of `build-hook-*.sh`. `ssh-ng://localhost` does not use
# ssh: it starts the program of the machine, usually `nix-daemon`, as a child.
# That builds in the test's store.
#
# The client has a store of its own by default. So the worker always runs in the
# client, even when the test uses a daemon. `-j0` keeps it from building itself.

TODO_NixOS
requireDaemonNewerThan "2.37.0pre20261225"

store="$TEST_ROOT/client"

# Marker files that builds, machines and the test leave for each other.
sync="$TEST_ROOT/sync"
# In the `PATH`, for `makeMachine`.
bin="$TEST_ROOT/bin"
outPaths="$TEST_ROOT/out-paths"
log=/dev/null
runs=0
client=
clients=()

mkdir "$sync" "$bin"
export PATH="$bin:$PATH"

cleanUp() {
    local status=$? pid report
    set +ex
    for pid in "${!clients[@]}"; do
        kill -KILL -- "-$pid" 2> /dev/null
    done
    # Lets go of all that still waits.
    touch "$sync/release"
    if [[ $status -ne 0 && $status -ne 77 ]]; then
        echo "--- end of the client's log ---" >&2
        tail -c 100000 "$log" >&2
        # The sanitizers write their reports to files, those of all tests to the
        # same directory.
        for report in "$_NIX_TEST_BUILD_DIR"/asan-log.*; do
            if command grep -q -e "ERROR: " -e "runtime error: " "$report" 2> /dev/null; then
                echo "--- $report ---" >&2
                head -c 30000 "$report" >&2
            fi
        done
    fi
    killDaemon
}
trap cleanUp EXIT

cat > "$TEST_ROOT/lib.nix" <<'NIX'
rec {
  inherit (import ./config.nix) mkDerivation;

  sync = toString ./sync;

  # Shell code that waits for a file, and fails the build if it does not come.
  waitFor = file: ''
    i=0
    while [ ! -e ${file} ]; do
      i=$((i + 1))
      if [ $i -ge 1500 ]; then echo "waited in vain for ${file}"; exit 1; fi
      sleep 0.1
    done
  '';

  # Shell code that goes on when this many builds have got here.
  meet = n: ''
    echo > ${sync}/met-$name
    i=0
    while true; do
      set -- ${sync}/met-*
      if [ $# -ge ${toString n} ]; then break; fi
      i=$((i + 1))
      if [ $i -ge 1500 ]; then echo "only $# builds got here"; exit 1; fi
      sleep 0.1
    done
  '';
}
NIX

# Put a program in the `PATH`, for `remote-program`. The first argument is its
# name, the second one the settings of the machine. Its code comes from stdin.
makeMachine() {
    {
        cat <<SH
#!/bin/sh
sync="$sync"
echo \$\$ >> "$sync/pids-$1"
export NIX_REMOTE= NIX_CONFIG="${2-}"
SH
        cat <<'SH'
# Not forever, as nobody may be left to stop us.
waitFor() {
    i=0
    while [ ! -e "$sync/$1" ] && [ "$i" -lt 1500 ]; do
        i=$((i + 1))
        sleep 0.1
    done
}
SH
        cat
    } > "$bin/$1"
    chmod +x "$bin/$1"
}

# Start `nix-build` on `$TEST_ROOT/test.nix` in a process group of its own, like
# a shell with job control, so that it can get a Ctrl-C.
startClient() {
    runs=$((runs + 1))
    log="$TEST_ROOT/log-$runs"
    : > "$log"
    set -m
    timeout -k 60 200 nix-build "$TEST_ROOT/test.nix" --no-out-link -vvv \
        --store "$store" -j0 --option build-poll-interval 1 "$@" < /dev/null > "$outPaths" 2> "$log" &
    client=$!
    set +m
    clients[client]=1
}

# Wait for the client, which must end with the given exit status.
finishClient() {
    local status=0
    wait "$client" || status=$?
    unset "clients[$client]"
    client=
    [[ $status -eq $1 ]] || fail "expected exit status $1, got $status"
    grepQuietInverse "Nix crashed" "$log"
}

runClient() {
    local expected=$1
    shift
    startClient "$@"
    finishClient "$expected"
}

clientStopped() {
    ! kill -0 "$client" 2> /dev/null
}

# What a terminal does on Ctrl-C.
interruptClient() {
    kill -INT -- "-$client"
    waitUntil clientStopped
    finishClient 1
    grepQuiet "interrupted by the user" "$log"
    # A build that was stopped has not failed, and its machine is not down.
    grepQuietInverse "Cannot build '" "$log"
    grepQuietInverse "cannot build on '" "$log"
}

# Wait up to two minutes until a command succeeds.
waitUntil() {
    local -
    set +x
    for _ in $(seq 600); do
        if "$@"; then return 0; fi
        # Nothing more will happen without the client.
        if [[ -n $client ]] && clientStopped; then break; fi
        sleep 0.2
    done
    "$@" || fail "waited in vain for: $*"
}

# Whether the client has logged at least so many lines that match.
logged() {
    [[ $(grep -c "$2" "$log") -ge $1 ]]
}

# Whether there are at least so many marker files with this prefix.
marked() {
    local files=("$sync/$2"*)
    [[ -e ${files[0]} && ${#files[@]} -ge $1 ]]
}

# In a function, since `set -e` ignores a plain `! marked`.
notMarked() {
    ! marked "$@"
}

# Whether none of the processes with an ID in the file is left.
gone() {
    local pid
    while read -r pid; do
        ! kill -0 "$pid" 2> /dev/null || return 1
    done < "$1"
}

# The client must have printed so many outputs, and have them in its store.
checkOutputs() {
    [[ $(wc -l < "$outPaths") -eq $1 ]] || fail "expected $1 outputs, got: $(< "$outPaths")"
    xargs nix path-info --store "$store" < "$outPaths"
}

noHelper() {
    grepQuietInverse "starting build hook" "$log"
}
