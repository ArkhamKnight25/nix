# shellcheck shell=bash
# shellcheck disable=SC2034 # the variables are for the tests that source this file

# Shared by the worst-locks-*.sh tests. Not a test of its own.
#
# The client is `nix-build` with a store of its own. The machine is `ssh-ng://localhost`: Nix starts
# `nix-daemon --stdio` for it, without ssh, and that uses the usual store of the test.
#
# The tests also run on the code before remote builds moved into the client. There a helper process does the work.

if declare -F requireDaemonIsThisVersion > /dev/null; then
    requireDaemonIsThisVersion
fi
[[ -r /proc/self/stat ]] || skipTest "there is no /proc"
[[ $(type -p flock) ]] || skipTest "flock not installed"

clientStore="$TEST_ROOT/client"
# The lock files of the client
load="$clientStore/nix/var/nix/current-load"
sync="$TEST_ROOT/sync"
log="$TEST_ROOT/log"
results="$TEST_ROOT/results"
mkdir -p "$load" "$sync"
: > "$log"
: > "$results"

# The time in milliseconds
now() {
    date +%s%3N
}

# Print something that the test saw. The lines are kept, and printed again at the end if the test fails.
result() {
    local -
    { set +x; } 2> /dev/null
    echo "RESULT $*" | tee -a "$results"
}

# As the usual `fail`, but the reason is also one of the results.
fail() {
    result "test failed: $*"
    exit 1
}

# waitFor SECONDS COMMAND...: run the command again and again until it succeeds. Fails when the time is over, or when
# the client has ended and the command still does not succeed.
waitFor() {
    local -
    { set +x; } 2> /dev/null
    local end=$((SECONDS + $1)) last=no
    shift
    while true; do
        if ((SECONDS >= end)) || { [[ -n $client ]] && ! runs "$client"; }; then
            last=yes
        fi
        if "$@" 2> /dev/null; then
            return 0
        fi
        [[ $last == no ]] || return 1
        sleep 0.1
    done
}

# How many lines of the client's log match
lines() {
    command grep -c -e "$1" "$log" || true
}

# atLeast NUMBER PATTERN: whether so many lines of the client's log match
atLeast() {
    [[ $(lines "$2") -ge $1 ]]
}

# anyFile PATTERN: whether a file with such a name exists. The bash of a Nix build has no `compgen` for this.
anyFile() {
    local file
    for file in $1; do
        [[ ! -e $file ]] || return 0
    done
    return 1
}

yesNo() {
    if "$@"; then echo yes; else echo no; fi
}

# Whether a process runs. One that has ended, but that nobody has waited for yet, does not.
runs() {
    local stat
    { stat=$(< "/proc/$1/stat"); } 2> /dev/null || return 1
    stat=${stat##*) }
    [[ ${stat%% *} != [ZX] ]]
}

# The processor time that a process has used, in milliseconds. The kernel counts in steps of 10 ms.
cpuTime() {
    local stat fields
    stat=$(< "/proc/$1/stat")
    read -r -a fields <<< "${stat##*) }"
    echo "$(((fields[11] + fields[12]) * 10))"
}

# The pids of the programs that this test started. They all have TEST_ROOT in their environment.
ourProcesses() {
    local files file pid
    mapfile -t files < <(command grep -lszFx -e "TEST_ROOT=$TEST_ROOT" /proc/[0-9]*/environ)
    for file in "${files[@]}"; do
        pid=${file#/proc/}
        pid=${pid%/environ}
        if [[ $pid != "$$" && $pid != "$BASHPID" ]] && runs "$pid"; then
            echo "$pid"
        fi
    done
}

# The pids of the daemons that play the machines
machineDaemons() {
    local -
    { set +x; } 2> /dev/null
    local pid words
    for pid in $(ourProcesses); do
        { mapfile -d '' -t words < "/proc/$pid/cmdline"; } 2> /dev/null || continue
        if [[ "${words[*]}" == *"nix-daemon --stdio"* ]]; then
            echo "$pid"
        fi
    done
}

noMachineDaemon() {
    [[ -z $(machineDaemons) ]]
}

client=
clientPid=
clientLimit=200
status=
holder=
helpers=()

# startClient COMMAND...: run a client in the background, for at most $clientLimit seconds. Its messages go to $log, or
# to $clientErr if that is set. `client` is its process group, `clientPid` is the program itself.
startClient() {
    rm -f "$TEST_ROOT/client.pid"
    # shellcheck disable=SC2016 # for the inner shell
    timeout -k 10 "$clientLimit" "$SHELL" -c 'echo $$ > "$0"; exec "$@"' "$TEST_ROOT/client.pid" "$@" \
        < "${clientIn:-/dev/null}" > "$TEST_ROOT/out" 2> "${clientErr:-$log}" &
    client=$!
    waitFor 30 test -s "$TEST_ROOT/client.pid" || fail "the client did not start"
    clientPid=$(< "$TEST_ROOT/client.pid")
}

clientEnded() {
    ! runs "$client"
}

# waitClient SECONDS: wait until the client has ended. Sets `status`.
waitClient() {
    waitFor "$1" clientEnded || return 1
    status=0
    wait "$client" || status=$?
    client=
}

# holdLock FILE SECONDS: hold a lock in another program, as a second Nix would, until `letGo`.
holdLock() {
    rm -f "$TEST_ROOT/held"
    (
        exec 9>> "$1"
        flock -x 9
        now > "$TEST_ROOT/held"
        exec sleep "$2"
    ) &
    holder=$!
    waitFor 30 test -s "$TEST_ROOT/held" || fail "could not get the lock $1"
}

letGo() {
    kill "$holder" || fail "the program that holds the lock has ended too early"
    wait "$holder" 2> /dev/null || true
    holder=
}

# Whether somebody holds a lock
isHeld() {
    [[ -e $1 ]] && ! flock -n "$1" true
}

# How many of these locks are held
countHeld() {
    local file held=0
    for file in "$@"; do
        if isHeld "$file"; then
            held=$((held + 1))
        fi
    done
    echo "$held"
}

# makeSlowMachine FILE: write a program for `remote-program=` that plays a machine behind a slow line. The first 200
# pieces from the client pass at once, which is enough for all greetings. A piece has at most 64 KiB. The rest passes
# when $sync/gate exists. So an upload of more than 12.5 MiB stops in the middle until the test opens the gate.
# $sync/sent.PID gets a copy of everything that the client sends.
makeSlowMachine() {
    cat > "$1" <<EOF
#!$SHELL
sync='$sync'
EOF
    cat >> "$1" <<'EOF'
relay() {
    LC_ALL=C dd bs=65536 count=200 2> "$sync/pieces.$$"
    while IFS='+ ' read -r full partial rest; do
        [[ $rest != "records in"* ]] || break
    done < "$sync/pieces.$$"
    if ((full + partial >= 200)); then
        : > "$sync/at-gate.$$"
        for ((i = 0; i < 1500; i++)); do
            [[ ! -e $sync/gate ]] || break
            sleep 0.1
        done
    fi
    exec cat
}
unset LD_PRELOAD
# Not every bash gives its own input to a command in <( ).
exec 3<&0
exec nix-daemon "$@" < <(relay <&3 | tee "$sync/sent.$$") 3<&-
EOF
    chmod +x "$1"
}

# The EXIT trap. It stops everything that this test started, and nothing else.
cleanUp() {
    local status=$? pid clientState="not started, or already waited for"
    set +e
    { set +x; } 2> /dev/null
    if [[ -n $client ]] && runs "$client"; then
        clientState="still running"
        kill -KILL -- "-$client" 2> /dev/null
    elif [[ -n $client ]]; then
        wait "$client"
        clientState="ended with status $?"
    fi
    for pid in ${holder:+"$holder"} "${helpers[@]}" $(ourProcesses); do
        [[ $pid == "${_NIX_TEST_DAEMON_PID-}" ]] || kill -KILL "$pid" 2> /dev/null
    done
    if [[ $status -eq 0 ]]; then
        result "${TEST_NAME-}: passed"
    elif [[ $status -ne 77 ]]; then
        echo "--- the client: $clientState. The end of its log: ---"
        tail -n 300 "$log"
        echo "--- everything that the test saw ---"
        cat "$results"
        result "${TEST_NAME-}: FAILED with status $status"
    fi
    killDaemon
}
