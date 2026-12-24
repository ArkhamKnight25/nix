# shellcheck shell=bash
# shellcheck disable=SC2034 # many of the variables are for the tests that source this

# Shared by the `worst-ctrlc-*.sh` tests, not a test itself.
#
# A test starts a client, presses Ctrl-C at a chosen moment, and then looks at
# everything a user could be left with: a client that does not end, a wrong
# exit status, daemons and builders that still run, locks that are still held,
# half-copied paths, a next build that does not work.
#
# What is seen goes into lines that start with `RESULT`. A wrong thing is only
# noted, so that the rounds after it still run, and `finish` fails at the end.

TODO_NixOS
[[ $(uname) == Linux ]] || skipTest "needs /proc"
[[ $(type -p flock) ]] || skipTest "flock not installed"
# The code before the change does not have this helper.
if declare -F requireDaemonIsThisVersion > /dev/null; then
    requireDaemonIsThisVersion
fi

# Meson runs the tests with `bash -x`; the loops below would fill the log.
set +x

cstore="$TEST_ROOT/client" # the client's own store
currentLoad="$cstore/nix/var/nix/current-load"
sync="$TEST_ROOT/sync" # where the builders say how far they are
logs="$TEST_ROOT/logs"
results="$TEST_ROOT/results"
mkdir -p "$currentLoad" "$sync" "$logs" "$TEST_ROOT/bin" "$TEST_ROOT/tmp"
: > "$results"
export PATH="$TEST_ROOT/bin:$PATH"

options=(--store "$cstore" -j0 --option build-poll-interval 1 -vvv)
builders= # set by each test

mark=start # the name of the current round
log=/dev/null
client=   # the running client, which gets the Ctrl-C
other=    # another client, which does not
acceptor= # a daemon that may stay
held=     # the lock that the test holds

### Time

# Meson kills a test after 300 seconds. Stop before that, to print the results.
budget=260

enoughTime() { # SECONDS
    (( budget - SECONDS >= $1 ))
}

# Whether there is time for one more round. Says so if not.
skipped=0
roundFits() { # [SECONDS]
    enoughTime "${1-50}" && return
    skipped=$(( skipped + 1 ))
    result "SKIPPED $mark, the test has no time left"
    return 1
}

# Sets `limit`: this many seconds, or less if the test has less time left.
atMost() { # SECONDS
    limit=$(( budget - SECONDS ))
    (( limit >= 5 )) || limit=5
    (( limit <= $1 )) || limit=$1
}

# Sets `now`, in milliseconds.
clock() {
    now=${EPOCHREALTIME//[!0-9]/}
    now=${now%???}
}

sleepMs() { # MILLISECONDS
    local seconds
    if (( $1 > 0 )); then
        printf -v seconds '%d.%03d' $(( $1 / 1000 )) $(( $1 % 1000 ))
        sleep "$seconds"
    fi
}

### Results

result() {
    echo "RESULT $*" | tee -a "$results"
}

wrongs=0
wrongLogs=()
wrong() {
    wrongs=$(( wrongs + 1 ))
    wrongLogs+=("$log")
    result "WRONG $mark: $*"
}

finish() {
    if (( wrongs > 0 )); then
        fail "$wrongs wrong things, see the lines with RESULT WRONG"
    fi
    if (( skipped > 0 )); then
        result "nothing wrong, but $skipped parts were SKIPPED"
    else
        result "all good"
    fi
}

onExit() {
    local status=$? file last=
    trap - EXIT ERR
    set +e
    releaseLock
    [[ -z $client ]] || kill -KILL -- "-$client" 2> /dev/null
    [[ -z $other ]] || kill -TERM "$other" 2> /dev/null
    [[ -z $acceptor ]] || kill -KILL "$acceptor" 2> /dev/null
    killMarked
    if (( status != 0 && status != 77 )); then
        (( ${#wrongLogs[@]} > 0 )) || wrongLogs=("$log")
        for file in "${wrongLogs[@]:0:3}"; do
            [[ $file != "$last" ]] || continue
            last=$file
            echo "--- the last lines of $file ---"
            tail -n 25 "$file" | cut -c 1-300
        done
        echo "--- all results once more ---"
        cat "$results"
    fi
    killDaemon
    exit "$status"
}
trap onExit EXIT

### Machines and locks

# A fake machine: for `ssh-ng://localhost` Nix starts the `remote-program`
# itself, without ssh.
makeMachine() { # NAME [WHAT IT DOES BEFORE IT SAYS HELLO]
    cat > "$TEST_ROOT/bin/$1" <<EOF
#!$SHELL
${2-}
exec nix-daemon "\$@"
EOF
    chmod +x "$TEST_ROOT/bin/$1"
}

machine() { # NAME SLOTS
    echo "ssh-ng://localhost?remote-program=$1&remote-store=local - - $2 1"
}

# How the names of a machine's lock files start. A `-0` for the first slot or
# `.upload-lock` follows.
lockFile() { # NAME
    echo "$currentLoad/ssh-ng:__localhost?remote-program=$1&remote-store=local"
}

# Hold a lock, as another Nix on this computer would.
holdLock() { # FILE
    exec {held}> "$1"
    flock -w 10 -x "$held" || fail "cannot get the lock $1"
}

releaseLock() {
    if [[ -n $held ]]; then
        flock -u "$held"
        exec {held}>&-
        held=
    fi
}

# Sets `locks`: the files in `current-load` that somebody holds.
findLocks() {
    local file
    locks=()
    for file in "$currentLoad"/*; do
        [[ -e $file ]] || continue
        flock -n "$file" true || locks+=("${file##*/}")
    done
}

### Processes

# Sets `daemons` and `helpers`: what still runs and is ours. The daemons of the
# machines (and in the old code the hooks) have `WORST_CTRLC` from the client,
# the builders and their children have `WORST_CTRLC_BUILDER` from their
# derivation. The values are folders of this test, as others may run next to it.
findProcesses() {
    local file pid
    daemons=()
    helpers=()
    while IFS= read -r file; do
        pid=${file//[!0-9]/}
        [[ $pid == "$client" || $pid == "$acceptor" ]] || daemons+=("$pid")
    done < <(command grep -lzsxF "WORST_CTRLC=$TEST_ROOT" /proc/[0-9]*/environ)
    while IFS= read -r file; do
        helpers+=("${file//[!0-9]/}")
    done < <(command grep -lzsxF "WORST_CTRLC_BUILDER=$sync" /proc/[0-9]*/environ)
}

describeProcess() { # PID
    local text state
    text=$(tr '\0\n' '  ' 2> /dev/null < "/proc/$1/cmdline" | cut -c 1-120) || true
    state=$(command grep -hs '^State' "/proc/$1/status" | tr '\t' ' ') || true
    echo "$1 [$state] $text"
}

killMarked() {
    local pid
    findProcesses
    for pid in "${daemons[@]}" "${helpers[@]}"; do
        kill -KILL "$pid" 2> /dev/null || true
    done
}

### Clients

# Start a client as a terminal does: in a process group of its own, and with
# SIGINT not ignored, which a shell does for background commands.
startClient() { # COMMAND...
    log="$logs/$mark"
    : > "$log"
    exitStatus=
    set -m
    WORST_CTRLC="$TEST_ROOT" TMPDIR="$TEST_ROOT/tmp" env --default-signal=INT "$@" \
        < /dev/null > "$log.out" 2> "$log" &
    client=$!
    set +m
    clock
    startedAt=$now
    # Until the new process runs another program than this shell, it could
    # swallow a Ctrl-C.
    local program=bash
    while [[ $program == bash ]]; do
        read -r program 2> /dev/null < "/proc/$client/comm" || break
    done
}

# Sleep until this many milliseconds after the start of the client.
sleepUntil() { # MILLISECONDS
    clock
    sleepMs $(( startedAt + $1 - now ))
}

logHas() { # PATTERN
    command grep -q -- "$1" "$log"
}

# How many lines of the log before the Ctrl-C match.
seen() { # PATTERN
    head -c "$logSize" "$log" | command grep -c -- "$1" || true
}

# Wait for something while the client runs. Fails if it takes too long or if
# the client ends before.
waitFor() { # SECONDS COMMAND...
    local deadline
    atMost "$1"
    shift
    clock
    deadline=$(( now + limit * 1000 ))
    until "$@"; do
        clock
        (( now < deadline )) || return 1
        if ! kill -0 "$client" 2> /dev/null; then
            # It may have come just before the end.
            "$@" || return 1
            return 0
        fi
        sleep 0.01
    done
}

# Press Ctrl-C: the terminal sends SIGINT to the whole process group. Fails if
# the client has already ended.
ctrlC() {
    logSize=$(stat -c %s "$log")
    clock
    pressedAt=$now
    kill -INT -- "-$client" 2> /dev/null
}

# Sets `exitStatus`, and `endedAfter` in milliseconds since the Ctrl-C. Like an
# impatient user, it can press Ctrl-C again.
waitForClient() { # SECONDS [MILLISECONDS UNTIL IT IS PRESSED AGAIN...]
    local seconds=$1 task
    shift
    while kill -0 "$client" 2> /dev/null; do
        clock
        if (( $# > 0 && now - pressedAt >= ${1-0} )); then
            kill -INT -- "-$client" 2> /dev/null || true
            shift
        fi
        if (( now - pressedAt > seconds * 1000 )); then
            wrong "the client still runs $seconds seconds after the Ctrl-C"
            for task in /proc/"$client"/task/*; do
                echo "thread ${task##*/} waits in $(cat "$task/wchan" 2> /dev/null || true)"
            done
            kill -KILL -- "-$client" 2> /dev/null || true
            break
        fi
        sleep 0.02
    done
    clock
    endedAfter=$(( now - pressedAt ))
    exitStatus=0
    wait "$client" || exitStatus=$?
    client=
}

# Nix ends with 1 and says why. Only in its first milliseconds, before it
# handles signals, it is killed by the signal like any other program.
checkInterrupted() {
    if [[ $exitStatus -eq 1 ]] && tail -c "+$(( logSize + 1 ))" "$log" | grepQuiet "interrupted by the user"; then
        return
    fi
    if [[ $exitStatus -eq 130 ]] && ! logHas "will be built"; then
        return
    fi
    wrong "exit status $exitStatus is not the one of an interrupt, last line: $(tail -n 1 "$log" | cut -c 1-200)"
}

# What is left when the client has ended, and is it gone 10 seconds later?
# Sets `after`, the text for the result line.
checkLeftovers() {
    local since pid file text thenDaemons thenHelpers thenLocks halfCopied=0

    # `now` is always the time when the last look around began.
    clock
    since=$now
    findProcesses
    findLocks
    thenDaemons=${#daemons[@]}
    thenHelpers=${#helpers[@]}
    thenLocks=${#locks[@]}
    while (( ${#daemons[@]} + ${#helpers[@]} + ${#locks[@]} > 0 )); do
        if (( now - since > 10000 )); then
            for pid in "${daemons[@]}" "${helpers[@]}"; do
                wrong "10 seconds later there is still the process $(describeProcess "$pid")"
            done
            for file in "${locks[@]}"; do
                wrong "10 seconds later somebody still holds the lock $file"
            done
            killMarked
            break
        fi
        sleep 0.05
        clock
        findProcesses
        findLocks
    done

    for file in "${cstore:?}"/nix/store/tmp-*; do
        [[ -e $file ]] || continue
        halfCopied=$(( halfCopied + 1 ))
        chmod -R u+w "$file" || true
        rm -rf "$file" || true
    done

    for text in "Nix crashed" "Assertion .* failed" "unexpected unrecoverable" "Cannot build '.*' on '" "cannot build on '"; do
        if logHas "$text"; then
            wrong "the client says: $(command grep -m 1 -- "$text" "$log" | cut -c 1-200)"
        fi
    done

    after="client-ended-after=${endedAfter}ms status=$exitStatus"
    after+=" left-then: daemons=$thenDaemons builders=$thenHelpers locks=$thenLocks"
    after+=" all-gone-after=$(( now - since ))ms half-copied=$halfCopied"
}

### Builds

# The derivations and outputs by name, without the `worst-ctrlc-` in front.
declare -A drvOf outOf

instantiate() { # FILE ARGUMENTS...
    local path all
    atMost 120
    timeout -k 5 "$limit" nix-instantiate "$@" \
        --argstr configNix "$config_nix" --argstr sync "$sync" --store "$cstore" > "$TEST_ROOT/drvs"
    mapfile -t all < "$TEST_ROOT/drvs"
    timeout -k 5 "$limit" nix-store --query --outputs "${all[@]}" --store "$cstore" > "$TEST_ROOT/outs"
    for path in "${all[@]}"; do
        path=${path%.drv}
        drvOf[${path##*-worst-ctrlc-}]=$path.drv
    done
    while IFS= read -r path; do
        outOf[${path##*-worst-ctrlc-}]=$path
    done < "$TEST_ROOT/outs"
}

# Sets `drvs`.
drvsOf() { # NAME...
    local name
    drvs=()
    for name in "$@"; do
        drvs+=("${drvOf[$name]}")
    done
}

# A normal build with the same stores and locks. Sets `next`, the text for the
# result line.
nextBuild() { # NAME...
    local name began outs=() status=0
    drvsOf "$@"
    for name in "$@"; do
        outs+=("${outOf[$name]}")
    done
    clock
    began=$now
    atMost 60
    WORST_CTRLC="$TEST_ROOT" timeout -k 5 "$limit" nix-store --realise "${drvs[@]}" "${options[@]}" --builders "$builders" \
        < /dev/null > "$log.next.out" 2> "$log.next" || status=$?
    clock
    next="next-build=ok($(( now - began ))ms)"
    if (( status != 0 )); then
        next="next-build=FAILED($status)"
        wrong "the next build failed with $status: $(tail -n 1 "$log.next" | cut -c 1-200)"
        wrongLogs+=("$log.next")
    elif ! timeout -k 5 "$limit" nix-store --verify-path "${outs[@]}" --store "$cstore"; then
        next="next-build=WRONG-CONTENT"
        wrong "the next build made something wrong"
    fi
}

# Sets `code`: `in-process`, or `hook` for the code before the change.
findCode() { # LOG OF A BUILD
    if command grep -q "remote build done" "$1"; then
        code=in-process
    elif command grep -q "hook build done" "$1"; then
        code=hook
    else
        fail "the build did not run on a machine"
    fi
    result "the code runs remote builds: $code"
}

# One normal build before everything else. If it fails, the test is broken.
warmUp() { # NAME
    mark=warm-up
    log="$logs/$mark"
    : > "$log"
    nextBuild "$1"
    if (( wrongs > 0 )); then
        log="$log.next"
        wrongLogs=("$log")
        fail "a normal build does not work"
    fi
    findCode "$log.next"
}

# Outputs that count as valid must have the right content, also those of an
# interrupted build. Removes them then, to save disk space. Sets `valid`.
checkOutputs() { # NAME...
    local name path all=() good=()
    local -A invalid=()
    for name in "$@"; do
        all+=("${outOf[$name]}")
    done
    atMost 60
    timeout -k 5 "$limit" nix-store --check-validity --print-invalid "${all[@]}" --store "$cstore" > "$TEST_ROOT/invalid"
    while IFS= read -r path; do
        invalid[$path]=1
    done < "$TEST_ROOT/invalid"
    for path in "${all[@]}"; do
        [[ -n ${invalid[$path]-} ]] || good+=("$path")
    done
    valid=${#good[@]}
    if (( valid > 0 )); then
        timeout -k 5 "$limit" nix-store --verify-path "${good[@]}" --store "$cstore" \
            || wrong "an output counts as valid but has the wrong content"
        timeout -k 5 "$limit" nix-store --delete "${good[@]}" --store "$cstore" > /dev/null 2> "$TEST_ROOT/delete-log" \
            || wrong "an output cannot be deleted: $(tail -n 1 "$TEST_ROOT/delete-log")"
    fi
}

# Empty the store of the machines, so that they need all inputs again.
cleanMachines() {
    atMost 60
    timeout -k 5 "$limit" nix-store --gc --store local > /dev/null 2> "$TEST_ROOT/gc-log" \
        || wrong "the store of the machines cannot be cleaned: $(tail -n 1 "$TEST_ROOT/gc-log")"
}
