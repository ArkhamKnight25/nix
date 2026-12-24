# shellcheck shell=bash

# Shared by the `worst-busy-*` tests: many builds at once, and two programs that use
# the same machine. What they see is printed as lines that start with `RESULT `.

source common.sh

TODO_NixOS
requireDaemonIsThisVersion

# The clients share this store, and with it the locks of the machines' slots. The
# machine itself, `ssh-ng://localhost`, uses the store of the test.
clientStore="$TEST_ROOT/client"
nix-store --store "$clientStore" --init

results="$TEST_ROOT/results"
touch "$results"

# The process groups of the clients that are running.
clients=()

# Print a line now, and again at the end, as only the end of a failed test is shown.
result() {
    local -
    set +x
    echo "RESULT $TEST_NAME: $*" | tee -a "$results"
}

finish() {
    local status=$? group log
    set +ex
    for group in "${clients[@]}"; do
        kill -KILL -- "-$group" 2> /dev/null
    done
    if [[ $status -ne 0 ]]; then
        for log in "$TEST_ROOT"/*/*.log; do
            [[ -s $log ]] || continue
            echo "--- the end of $log ---"
            tail -n 40 "$log"
        done
    fi
    echo "--- all results ---"
    cat "$results"
    killDaemon
}
trap finish EXIT

# Count how often two programs are started. Without in-process builds, Nix starts
# `nix __build-remote` from this directory for every remote build. A fake machine
# uses the `nix-daemon` here if it has it as its `remote-program`.
bin="$TEST_ROOT/bin"
mkdir "$bin"
touch "$TEST_ROOT/started"
for program in nix nix-daemon; do
    cat > "$bin/$program" <<END
#!$BASH
echo $program >> "$TEST_ROOT/started"
exec "$(type -p "$program")" "\$@"
END
    chmod +x "$bin/$program"
done
export NIX_BIN_DIR="$bin"

howOften() {
    command grep -cxF "$1" "$TEST_ROOT/started" || true
}

# Which code is tested. Only right after a remote build.
whichCode() {
    if [[ $(howOften nix) -eq 0 ]]; then echo in-process; else echo hook; fi
}

now() {
    date +%s%3N
}

# Every build appends `<milliseconds> 1 <name>` to a file when it starts, and
# `<milliseconds> -1 <name>` when it ends. In the same millisecond, ends come first.
inOrder() {
    sort -k1,1n -k2,2n "$1"
}

howManyStarts() {
    command grep -c ' 1 ' "$1" || true
}

# The most builds that ran at the same time.
mostAtOnce() {
    inOrder "$1" | awk '{ n += $2 } n > most { most = n } END { print most + 0 }'
}

# Wait until a command succeeds, for so many seconds at most.
waitUntil() {
    local - i
    set +x
    for ((i = 0; i < $1 * 5; i++)); do
        if "${@:2}"; then return 0; fi
        sleep 0.2
    done
    return 1
}

# The file has so many output paths, and all of them are in the clients' store.
checkOutputs() {
    local - outPaths
    set +x
    mapfile -t outPaths < "$1"
    [[ ${#outPaths[@]} -eq $2 ]] || fail "$1 has ${#outPaths[@]} output paths instead of $2"
    nix-store --store "$clientStore" --check-validity "${outPaths[@]}"
}
