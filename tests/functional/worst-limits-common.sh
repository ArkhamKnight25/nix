# shellcheck shell=bash

# Not a test by itself. The `worst-limits-*.sh` tests share this: they start a
# client under small limits, hold its remote builds until a file appears, and
# look at the client from the outside. Every number they see is printed on a
# line that starts with `RESULT `, also when the test fails.

source common.sh

TODO_NixOS
# Older versions of the test suite do not have this function.
if declare -F requireDaemonIsThisVersion > /dev/null; then
    requireDaemonIsThisVersion
fi
needLocalStore "the process that builds is looked at"
[[ $(uname) == Linux ]] || skipTest "The numbers come from Linux' /proc"
[[ $(type -p flock) ]] || skipTest "flock not installed"

# The loops that wait would fill the log.
set +x

# The store of the client. The machine `localhost` uses the test's own store.
client="$TEST_ROOT/client"
runs="$TEST_ROOT/runs"
mkdir -p "$runs"

# A `build-hook` that is not the default one is always used, so this gives the
# way through the hook in a Nix that otherwise builds inside the client.
hookArgs=(--option build-hook "$(type -p nix) __build-remote")

clientJob=
clientPid=
clientStart=0
clientLimit=0
socketDaemon=
mistakes=0
weakPoints=0

result() {
    echo "RESULT ${TEST_NAME:-worst-limits}: $*"
}

# Wrong behaviour. The test goes on, to see the rest, and fails at its end.
mistake() {
    mistakes=$((mistakes + 1))
    result "WRONG: $*"
}

# Not good, but bounded and clean. Fails the test only with WORST_LIMITS_STRICT.
weakPoint() {
    weakPoints=$((weakPoints + 1))
    result "WEAK POINT: $*"
}

endOfTest() {
    result "end of the test: $mistakes wrong, $weakPoints weak points"
    if (( mistakes > 0 )); then
        fail "$mistakes things are wrong, see the lines with WRONG"
    fi
    if (( weakPoints > 0 )) && [[ -n ${WORST_LIMITS_STRICT-} ]]; then
        fail "$weakPoints weak points, see the lines with WEAK POINT"
    fi
}

# The ids of the processes of a run's machine that are still there. A process
# that has ended but still has an id has no command line any more.
liveDaemons() {
    local pid files=()
    while read -r pid; do
        files+=("/proc/$pid/cmdline")
    done < "$1/daemons"
    if (( ${#files[@]} > 0 )); then
        command grep -la -e -daemon "${files[@]}" 2> /dev/null | cut -d/ -f3 || true
    fi
}

allDaemonsGone() {
    [[ -z $(liveDaemons "$run") ]]
}

killDaemonsOf() {
    local pid
    for pid in $(liveDaemons "$1"); do
        kill -KILL "$pid" 2> /dev/null || true
    done
}

cleanUp() {
    local status=$? dir file
    set +e
    trap - ERR
    for dir in "$runs"/*/; do
        touch "${dir}sync/release"
    done 2> /dev/null
    if [[ -n $clientJob ]]; then
        # `timeout` and the client are a process group of their own.
        kill -KILL -- -"$clientJob" 2> /dev/null
    fi
    if [[ -n $socketDaemon ]]; then
        kill -KILL "$socketDaemon" 2> /dev/null
    fi
    for dir in "$runs"/*/; do
        if [[ -e ${dir}daemons ]]; then
            killDaemonsOf "$dir"
        fi
    done
    if (( status != 0 && status != 77 )); then
        for file in "$runs"/*/log*; do
            echo "--- the last lines of ${file#"$runs/"} ---"
            tail -n 20 "$file" | cut -c1-300
        done >&2
    fi
    killDaemon
    exit "$status"
}
trap cleanUp EXIT

# Run a command every quarter of a second until it succeeds, for at most the
# given number of seconds.
waitFor() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        if (( SECONDS >= deadline )); then return 1; fi
        sleep 0.25
    done
}

# How many of the given files exist.
countFiles() {
    local file n=0
    for file in "$@"; do
        if [[ -e $file ]]; then n=$((n + 1)); fi
    done
    echo "$n"
}

# Everything a client needs is new for every run: the files its builds wait
# for, the log, the temporary directory, and a name for the machine, which
# gives the machine slot files of its own.
newRun() {
    runName=$1
    run="$runs/$runName"
    sync="$run/sync"
    log="$run/log"
    mkdir -p "$sync" "$run/tmp"
    : > "$run/daemons"
    : > "$log"
    # Writes down the id of each daemon that is started on the machine.
    cat > "$run/machine-daemon" <<EOF
#!$SHELL
echo \$\$ >> "$run/daemons"
exec nix-daemon "\$@"
EOF
    chmod +x "$run/machine-daemon"
    machine="ssh-ng://localhost?remote-program=$run/machine-daemon"
}

useRoute() {
    route=$1
    routeArgs=()
    if [[ $route == hook ]]; then
        routeArgs=("${hookArgs[@]}")
    fi
}

cat > "$TEST_ROOT/with-limits" <<EOF
#!$SHELL
# Write down the process id, lower a limit, and become the given program.
echo \$\$ > "\$1"
if [[ -n \$2 ]]; then
    ulimit \$2 || exit 99
fi
shift 2
exec "\$@"
EOF
chmod +x "$TEST_ROOT/with-limits"

# Start `nix-build` in the background. The first argument is the number of
# seconds after which it is stopped, the second one is for `ulimit`.
startClient() {
    local limits=$2
    clientLimit=$1
    shift 2
    rm -f "$run/pid"
    TMPDIR="$run/tmp" timeout --kill-after=15 "$clientLimit" \
        "$TEST_ROOT/with-limits" "$run/pid" "$limits" \
        nix-build --no-out-link -j0 "$@" > "$run/out" 2> "$log" &
    clientJob=$!
    clientStart=$SECONDS
    waitFor 60 test -s "$run/pid" || fail "the client was not started"
    clientPid=$(< "$run/pid")
}

clientRuns() {
    kill -0 "$clientJob" 2> /dev/null
}

# Slot files and upload locks of this run that somebody still holds.
heldLocks() {
    local file
    for file in "$client/nix/var/nix/current-load"/* "$NIX_STATE_DIR/current-load"/*; do
        if [[ -e $file && ( $file == *"$runName"* || $file == */main-lock ) ]]; then
            flock --nonblock "$file" true || echo "$file"
        fi
    done
}

# Wait for the client, then look for what no limit may cause: a hang, a crash,
# a daemon that stays on the machine, a lock that stays taken.
endClient() {
    local left held
    status=0
    wait "$clientJob" || status=$?
    took=$((SECONDS - clientStart))
    clientJob=
    if (( status == 99 )); then
        fail "ulimit does not work here"
    elif (( status == 124 || status == 137 )); then
        mistake "$runName: the client was still running after $clientLimit seconds (status $status)"
    elif (( status >= 128 )); then
        mistake "$runName: the client was killed by signal $((status - 128))"
    fi
    if command grep -q "Nix crashed" "$log"; then
        mistake "$runName: the client says that Nix crashed"
    fi
    if ! waitFor 30 allDaemonsGone; then
        left=$(liveDaemons "$run" | wc -l)
        mistake "$runName: $left daemons still run on the machine, 30 seconds after the client ended"
        killDaemonsOf "$run"
    fi
    held=$(heldLocks | wc -l)
    if (( held > 0 )); then
        mistake "$runName: $held locks of the machine are still taken after the client ended"
    fi
    left=$(find "$run/tmp" -mindepth 1 -maxdepth 1 | wc -l)
    if (( left > 0 )); then
        result "$runName: the client left $left temporary directories behind"
        rm -rf "$run/tmp"
        mkdir "$run/tmp"
    fi
}

# N builds that wait until the file `release` is there. They give up after a
# while, so that nothing stays when a test is stopped.
cat > "$TEST_ROOT/paused.nix" <<'NIX'
{ configNix, sync, n, name }:
with import configNix;
let
  builder = builtins.toFile "worst-limits-builder.sh" ''
    echo started > $sync/started-$k
    i=0
    while [ ! -e $sync/release ]; do
      i=$((i + 1))
      if [ $i -ge 500 ]; then exit 1; fi
      sleep 1
    done
    echo $k > $out
  '';
in
builtins.genList (k: mkDerivation {
  name = "worst-${name}-${toString k}";
  inherit builder sync;
  k = toString k;
}) n
NIX

# startBuilds SECONDS LIMITS N SLOTS [ARGUMENTS...]
startBuilds() {
    local seconds=$1 limits=$2 n=$3 slots=$4
    shift 4
    startClient "$seconds" "$limits" "$TEST_ROOT/paused.nix" \
        --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr name "$runName" --arg n "$n" \
        --store "$client" --builders "$machine - - $slots 1" "$@"
}

# Wait until so many builders run. Stop when the client has ended, or when no
# new builder came for the given number of seconds. Sets `started`, and
# `fdMost` to the most open files that the client was seen with.
waitForBuilders() {
    local want=$1 quiet=$2 last=$SECONDS now
    started=0
    fdMost=0
    while (( started < want )) && clientRuns && (( SECONDS - last < quiet )); do
        sleep 0.2
        countFds "$clientPid"
        if (( fdTotal > fdMost )); then fdMost=$fdTotal; fi
        now=$(countFiles "$sync"/started-*)
        if (( now != started )); then
            started=$now
            last=$SECONDS
        fi
    done
}

# Count the open files of a process, by what they are for.
countFds() {
    local link
    fdTotal=0 fdOutputs=0 fdSlots=0 fdLogs=0 fdPipes=0 fdOthers=0
    while read -r link; do
        fdTotal=$((fdTotal + 1))
        case "$link" in
            */current-load/*) fdSlots=$((fdSlots + 1)) ;;
            */store/*.lock) fdOutputs=$((fdOutputs + 1)) ;;
            */drvs/*) fdLogs=$((fdLogs + 1)) ;;
            pipe:*) fdPipes=$((fdPipes + 1)) ;;
            *) fdOthers=$((fdOthers + 1)) ;;
        esac
    done < <(find "/proc/$1/fd" -mindepth 1 -maxdepth 1 -printf '%l\n' 2> /dev/null || true)
}

describeFds() {
    echo "$fdTotal open files ($fdOutputs output locks, $fdSlots slot locks, $fdLogs log files, $fdPipes pipe ends, $fdOthers others)"
}

# One value of /proc/<pid>/status, such as `VmHWM` in KiB.
procStatus() {
    awk -v key="$1:" '$1 == key { print $2 }' "/proc/$2/status" 2> /dev/null || true
}

# The soft and the hard limit for the open files of a process.
openFileLimits() {
    awk '/^Max open files/ { print $4, $5 }' "/proc/$1/limits" 2> /dev/null || true
}

# The stacks of about 8 MiB in a process: their start, their size and what of
# them is in memory, in KiB. Each lies right above a page that nobody may
# touch. That is true for a remote build's stack and also for a thread's.
listStacks() {
    awk '
        /^[0-9a-f]+-[0-9a-f]+ / {
            split($1, range, "-")
            candidate = $2 == "rw-p" && (range[1] "") == (guardEnd "")
            isGuard = $2 == "---p"
            start = range[1]
            end = range[2]
        }
        $1 == "Size:" {
            guardEnd = isGuard && $2 == 4 ? end : "none"
            if ($2 < 8188) candidate = 0
            size = $2
        }
        $1 == "Rss:" { rss = $2 }
        $1 == "Swap:" && candidate { print start, size, rss + $2 }
    ' "/proc/$1/smaps" 2> /dev/null || true
}

# How deep a stack that starts at the given address was ever used, in KiB. The
# kernel says for each of its 2,048 pages whether it was touched; the stack
# grows down, so the lowest one tells the depth.
touchedKiB() {
    dd if="/proc/$1/pagemap" bs=8 skip=$((16#$2 / 4096)) count=2048 2> /dev/null \
        | od -An -v -t x8 -w8 \
        | awk '/^ *[4-9a-f]/ && !lowest { lowest = NR } END { print lowest ? (NR - lowest + 1) * 4 : 0 }' \
        || true
}

# Sets `stacks` to the number of these stacks, and `stackUsed` to the deepest
# use of any of them. `stackRss` is a second opinion: what is in memory.
measureStacks() {
    local start size rss used
    stacks=0 stackUsed=0 stackRss=0
    while read -r start size rss; do
        stacks=$((stacks + 1))
        if (( rss > stackRss )); then stackRss=$rss; fi
        used=$(touchedKiB "$1" "$start")
        if (( used > stackUsed )); then stackUsed=$used; fi
    done < <(listStacks "$1")
}

# The process of the build hook that a client has started, if any.
hookOf() {
    local file pid
    for file in $(command grep -l "^PPid:[[:space:]]*$1\$" /proc/[0-9]*/status 2> /dev/null || true); do
        pid=${file#/proc/}
        pid=${pid%/status}
        if command grep -qa __build-remote "/proc/$pid/cmdline" 2> /dev/null; then
            echo "$pid"
        fi
    done
}

# How deep the remote build's stack was ever used, in KiB: `stackDepth`. That
# is the build's own stack inside the client, or the main stack of the hook.
measureRemoteStack() {
    local hook huge
    stackDepth=0
    if ! clientRuns; then
        stackNote=" (not measured, the client has ended)"
    elif [[ $route == hook ]]; then
        hook=$(hookOf "$clientPid")
        hook=${hook%%$'\n'*}
        stackDepth=$(procStatus VmStk "${hook:-none}")
        stackDepth=${stackDepth:-0}
        stackNote=" (main stack of the hook, process ${hook:-not found})"
    else
        measureStacks "$clientPid"
        stackDepth=$stackUsed
        huge=$(awk '/^AnonHugePages:/ { print $2 }' "/proc/$clientPid/smaps_rollup" 2> /dev/null || true)
        stackNote=" (the deepest of $stacks stacks of 8 MiB; in memory $stackRss KiB; huge pages ${huge:-?} KiB)"
    fi
}

# makeChain CACHE NAME N BASE: write a binary cache with a chain of N paths,
# each needs the one before it. The top of the chain has the lowest number, so
# it comes first when the paths are sorted by name, and a sort that starts
# there goes N levels deep. All paths have the same contents.
makeChain() {
    local cache=$1 name=$2 n=$3 base=$4 nar
    mkdir -p "$cache/nar"
    nar="$cache/nar/$name.nar"
    echo chain > "$TEST_ROOT/one-path"
    nix-store --dump "$TEST_ROOT/one-path" > "$nar"
    awk -v cache="$cache" -v store="$NIX_STORE_DIR" -v name="$name" -v n="$n" -v base="$base" \
        -v hash="$(nix-hash --type sha256 --base32 --flat "$nar")" -v size="$(stat -c %s "$nar")" '
        BEGIN {
            for (k = 1; k <= n; k++) {
                number = sprintf("%032d", base - k)
                file = cache "/" number ".narinfo"
                printf "StorePath: %s/%s-%s\nURL: nar/%s.nar\nCompression: none\nNarHash: sha256:%s\nNarSize: %s\nReferences: %s\n",
                    store, number, name, name, hash, size, previous > file
                close(file)
                previous = number "-" name
            }
        }'
    chainTop="$NIX_STORE_DIR/$(printf '%032d' $((base - n)))-$name"
}

# How many outputs of this run's builds are valid in the client's store.
countBuilt() {
    nix path-info --all --store "$client" 2> /dev/null \
        | command grep -c -- "-worst-$runName-[0-9]*\$" || true
}

# What a reader finds in a log about the problem, each kind of line once, with
# the number of times it is there.
showErrors() {
    { command grep -E "^error|Too many open files|cannot build on|stack overflow|disconnected unexpectedly|Failed to find a machine|are disabled|builder failed|does not exist in binary cache" "$1" || true; } \
        | sed -E "s#$TEST_ROOT/##g; s/[0-9a-z]{32}-//g; s/-[0-9]+(['\".])/-N\1/g" \
        | sort | uniq -c | sort -rn | cut -c1-400 | sed -n '1,8s/^/RESULT     /p'
}

# Look which way this Nix takes, and check that the setting for the other way
# works. `routes` are the ways that the tests compare.
findRoutes() {
    local way
    routes=(in-process hook)
    for way in default hook; do
        useRoute "$way"
        newRun "try-$way"
        touch "$sync/release"
        startBuilds 100 "" 1 1 -vvv "${routeArgs[@]}"
        endClient
        if (( status != 0 )); then
            showErrors "$log"
            fail "not even one remote build works ($way)"
        fi
        if [[ $way == default ]] && ! grepQuiet "remote build done" "$log"; then
            # The code before the change puts its own full path here.
            if [[ $(nix config show build-hook) == "nix __build-remote" ]]; then
                fail "this Nix should build inside the client, but it did not"
            fi
            result "this Nix has no remote builds inside the client, so only the hook is looked at"
            routes=(hook)
        fi
        if [[ $way == hook ]] && ! grepQuiet "hook build done" "$log"; then
            fail "the setting build-hook does not lead to the hook"
        fi
    done
}
