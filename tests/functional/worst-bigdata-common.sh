# shellcheck shell=bash

# For the worst-bigdata tests: remote builds with much data, all on one computer.
#
# The client has a store of its own. The machine is the usual store of the tests: with
# `ssh-ng://localhost` the client starts `nix-daemon --stdio` without ssh, and all data goes
# through its pipes. The parameter makes a second machine out of the same store, with its own
# slots and its own upload lock.

source common.sh

TODO_NixOS
[[ "$(uname)" == Linux ]] || skipTest "needs /proc to see the memory of a process"
[[ -z "${NIX_DAEMON_PACKAGE:-}" ]] || skipTest "the numbers say something only about this Nix"

# Meson sets this. Then malloc fills all memory with a pattern, and the memory numbers are too high.
unset MALLOC_PERTURB_

clientStore="$TEST_ROOT/client"
sync="$TEST_ROOT/sync"
log="$TEST_ROOT/log"
ticks="$TEST_ROOT/ticks"
machines="ssh-ng://localhost - - 2 1 big ; ssh-ng://localhost?compress=true - - 4 1 other"
echo "system-features = big other m0 m1 m2" >> "$test_nix_conf"
mkdir -p "$sync"
: > "$log"

kind=x          # part of the names of the builds, see worst-bigdata.nix
clientPid=
readerPid=
problems=0
declare -A seen # when something was seen first, in microseconds

# Wait until a process has ended, but not longer than this.
waitForEnd() { # <process id> <seconds>
    local end=$((SECONDS + $2))
    while kill -0 "$1" 2> /dev/null; do
        ((SECONDS < end)) || return 1
        sleep 0.1
    done
}

# Stop the client if it still runs.
stopClient() {
    # With these files every builder ends by itself.
    touch "$sync"/{ticker-runs,gate-runs,open,stop,enough,started_0,started_1,started_2}
    if [[ -n $clientPid ]] && kill -TERM "$clientPid" 2> /dev/null; then
        waitForEnd "$clientPid" 15 || kill -KILL "$clientPid"
    fi
    clientPid=
}

cleanup() {
    local status=$?
    { set +ex; } 2> /dev/null
    trap - ERR
    stopClient
    if ((status != 0 && status != 77)); then
        echo "--- the last messages of the client ---"
        command grep -v -e '^tick ' -e '^noise ' "$log" | tail -n 150
        echo "--- end ---"
    fi >&2
    # Give the disk back.
    chmod -R u+w "$clientStore" "$NIX_STORE_DIR" 2> /dev/null
    rm -rf "$clientStore" "$NIX_STORE_DIR" "$TEST_ROOT"/worst-bigdata-*
}
trap cleanup EXIT

# Print something for the reader.
result() {
    { local x=$-; set +x; } 2> /dev/null
    echo "RESULT $TEST_NAME: $*"
    [[ $x != *x* ]] || set -x
}

# Something is really wrong. Go on, so that one run shows everything.
problem() {
    result "WRONG: $*"
    problems=$((problems + 1))
}

finish() {
    ((problems == 0)) || fail "$problems things are wrong, see the RESULT lines with WRONG"
    result "all is right"
}

needDisk() { # <GiB>
    local blocks size
    read -r blocks size < <(stat -f -c '%a %S' "$TEST_ROOT")
    local free=$((blocks * size >> 30))
    result "$free GiB of disk are free, this test needs up to $1"
    ((free >= $1)) || skipTest "not enough disk"
}

# Remember when something was seen first.
note() { # <name>
    [[ -n ${seen[$1]:-} ]] || seen[$1]=${EPOCHREALTIME/[^0-9]/}
}

# The builders write the time into files of the same name.
readTimes() { # <name>...
    local name
    for name in "$@"; do
        seen[$name]=$(cat "$sync/$name" 2> /dev/null || true)
    done
}

# Note when the result of a build is complete and registered in the store of the client.
noteDone() { # <name>
    local path
    [[ -z ${seen[$1]:-} ]] || return 0
    for path in "$clientStore"/nix/store/*-worst-bigdata-"$1-$kind"; do
        if [[ -e $path ]] && timeout 30 nix-store --store "$clientStore" \
            --check-validity "$NIX_STORE_DIR/${path##*/}" 2> /dev/null; then
            note "$1"
        fi
    done
}

isBefore() { # <name> <name>
    [[ -n ${seen[$1]:-} && -n ${seen[$2]:-} && ${seen[$1]} -lt ${seen[$2]} ]]
}

# The seconds from one moment to another, or `?` if one of them did not come.
secs() { # <name> <name>
    local from=${seen[$1]:-} to=${seen[$2]:-}
    if [[ -n $from && -n $to ]]; then
        awk -v from="$from" -v to="$to" 'BEGIN { printf "%.1f\n", (to - from) / 1000000 }'
    else
        echo "?"
    fi
}

# Puts the time in front of every line.
stamp() {
    { set +x; } 2> /dev/null
    local line
    while IFS= read -r line; do
        echo "${EPOCHREALTIME/[^0-9]/} $line"
    done
}

# How late did the lines of the ticker arrive that it printed between two moments? The longest
# delay in milliseconds is then in `longest`, or `?` if there were no lines.
reportDelays() { # <text> <name> <name>
    local middle count from=${seen[$2]:-} to=${seen[$3]:-}
    read -r count middle longest < <(
        [[ -z $from || -z $to ]] || awk -v from="$from" -v to="$to" \
            '$2 == "tick" && $3 >= from && $3 <= to { print int(($1 - $3) / 1000) }' "$ticks" \
            | sort -n \
            | awk '{ late[NR] = $1 } END { if (NR) print NR, late[int((NR + 1) / 2)], late[NR] }'
        echo "0 ? ?"
    )
    result "$1: $count lines of another build, usually $middle ms late, at most $longest ms"
    # The ticker prints 20 lines a second, so only a very short time can be without one.
    ((count > 0 || (from > 0 && to > 0 && to - from < 500000))) || problem "$1: the delay was not measured"
}

# Keep the highest memory in KiB: of the client, and of the helper processes that it starts for
# remote builds (`nix __build-remote`, only before the change).
sampleMemory() {
    local name pid parent kib now=0
    while read -r name pid parent kib; do
        if [[ $pid == "$clientPid" ]]; then
            clientMemory=$kib
        elif [[ $parent == "$clientPid" && $name == nix ]]; then
            now=$((now + 1))
            ((kib <= helperMemory)) || helperMemory=$kib
        fi
    done < <(cat /proc/[0-9]*/status 2> /dev/null | awk '
        $1 == "Name:" { name = $2 }
        $1 == "Pid:" { pid = $2 }
        $1 == "PPid:" { parent = $2 }
        $1 == "VmHWM:" { print name, pid, parent, $2 }')
    ((now <= helpers)) || helpers=$now
}

reportMemory() {
    result "highest memory: client $((clientMemory / 1024)) MiB, for a small build $((smallMemory / 1024)) MiB; helper processes: $helpers at once, the largest $((helperMemory / 1024)) MiB"
    ((clientMemory > 0)) || problem "the memory of the client was not seen"
    ((clientMemory < smallMemory + 100 * 1024)) || problem "the client keeps the data in memory"
}

# Start a client in the background. The lines of the ticker go to `ticks`, with the time of arrival.
startClient() { # <argument of nix-build>...
    clientMemory=0 helperMemory=0 helpers=0 seen=()
    rm -f "$sync"/* "$TEST_ROOT/stderr"
    # Otherwise `look` could still find the messages of the client before.
    : > "$log"
    : > "$ticks"
    mkfifo "$TEST_ROOT/stderr"
    # Not with the output of the test, because meson waits until nobody has that open any more.
    { tee "$log" < "$TEST_ROOT/stderr" | command grep --line-buffered '^tick ' | stamp > "$ticks"; } &> /dev/null &
    readerPid=$!
    # Without `timeout`, because we need its process id. `watchClient` has a time limit.
    nix-build worst-bigdata.nix --argstr configNix "$config_nix" --argstr sync "$sync" --argstr kind "$kind" \
        --store "$clientStore" --builders "$machines" -j0 --no-out-link -vvv "$@" \
        > "$TEST_ROOT/stdout" 2> "$TEST_ROOT/stderr" &
    clientPid=$!
    note client_started
}

# What a test wants to look at while the client runs.
look() { :; }

# Wait for the client, but not longer than this. `clientStatus` is then its exit status, or `hangs`.
watchClient() { # <seconds>
    { local x=$-; set +x; } 2> /dev/null
    local end=$((SECONDS + $1))
    while kill -0 "$clientPid" 2> /dev/null && ((SECONDS < end)); do
        look || true
        sampleMemory
        sleep 0.1
    done
    note client_ended
    look || true
    clientStatus=0
    if kill -0 "$clientPid" 2> /dev/null; then
        clientStatus=hangs
        problem "the client still runs after $1 seconds"
        stopClient
    else
        wait "$clientPid" || clientStatus=$?
        clientPid=
        [[ $clientStatus == 0 ]] || problem "the client ended with status $clientStatus"
    fi
    # The log is complete when nobody can write to it any more.
    waitForEnd "$readerPid" 10 || result "10 s after the end of the client something still has its output open"
    [[ $x != *x* ]] || set -x
}

# A small remote build. It shows that everything works here, and how much memory a client needs anyway.
smallBuild() {
    startClient -A small
    watchClient 60
    ((problems == 0)) || fail "even a small remote build does not work"
    smallMemory=$clientMemory
    ((smallMemory > 0)) || fail "the memory of the client is not in /proc"
    if grepQuiet "remote build done" "$log"; then
        result "code: new, the client does the remote builds itself"
    else
        result "code: old, a helper process does each remote build"
    fi
}
