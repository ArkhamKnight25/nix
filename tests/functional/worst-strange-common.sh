# shellcheck shell=bash disable=SC2016,SC2154

# Shared by the `worst-strange-*.sh` tests: machines that do strange things, and builds
# that use them. Every build has a time limit. What a test saw is printed as lines that
# start with `RESULT`. `WEAK` is not nice but allowed, `WRONG` makes the test fail.

TODO_NixOS
# The code before the branch has no such check, and the tests can run on it too.
if [[ $(type -t requireDaemonIsThisVersion) == function ]]; then
    requireDaemonIsThisVersion
fi

store="file://$TEST_ROOT/cache"
machines="$TEST_ROOT/machines"
sync="$TEST_ROOT/sync"
log="$TEST_ROOT/log"
expr="$TEST_ROOT/strange.nix"
mkdir -p "$machines" "$sync"
: > "$log"
: > "$sync/pids"
clientPid=
extraPid=
wrongs=0
buildArgs=()
declare -A outPath

result() {
    echo "RESULT $*"
}

weak() {
    result "WEAK: $*"
}

# The test goes on, to show the other cases too. `endTest` makes it fail.
wrong() {
    result "WRONG: $*"
    wrongs=$((wrongs + 1))
}

endTest() {
    [[ $wrongs -eq 0 ]] || fail "$wrongs times WRONG, see the RESULT lines"
}

# Each machine is a session of its own, so its whole group goes.
stopMachines() {
    local pid
    while read -r pid; do
        kill -KILL -- "-$pid" 2> /dev/null || kill -KILL "$pid" 2> /dev/null || true
    done < "$sync/pids"
}

finish() {
    local status=$?
    set +e
    if [[ $status -ne 0 && $status -ne 77 ]]; then
        # The log can hold garbage from a machine.
        { echo "--- end of the last client log ---"; tail -c 20000 "$log" | cat -v; } >&2
    fi
    # `timeout` leads a group with the client in it.
    [[ -z $clientPid ]] || kill -KILL -- "-$clientPid" 2> /dev/null
    [[ -z $extraPid ]] || kill -KILL "$extraPid" 2> /dev/null
    stopMachines
    killDaemon
}
trap finish EXIT

# The daemons of the machines then take builds that need one of these features.
useFeatures() {
    echo "system-features = $*" >> "$test_nix_conf"
    restartDaemon
    trap finish EXIT
}

# NAME[@FEATURE[@SECONDS]] is a small build that writes NAME to its output. Only a machine
# with FEATURE gets it, and it takes SECONDS. If a test puts a file `source` next to this
# one, the builds with the feature `strange` need it. (All machines have the same store, so
# another build must not bring it there first.)
cat > "$expr" <<'NIX'
{ configNix, names }:
with import configNix;
let
  split = separator: text: builtins.filter builtins.isString (builtins.split separator text);
  build = spec:
    let
      parts = split "@" spec;
      name = builtins.elemAt parts 0;
      feature = if builtins.length parts > 1 then builtins.elemAt parts 1 else null;
      seconds = if builtins.length parts > 2 then builtins.elemAt parts 2 else "0";
      source = builtins.path { name = "strange-source"; path = ./source; };
    in
    mkDerivation {
      inherit name;
      requiredSystemFeatures = if feature == null then [ ] else [ feature ];
      buildCommand = ''
        echo ${name} says hello
        ${if feature == "strange" && builtins.pathExists ./source then "cat ${source} > /dev/null" else ""}
        sleep ${seconds}
        echo ${name} > $out
      '';
    };
in
map build (split " " names)
NIX

# machine NAME: the standard input is the program that runs in place of
# `nix-daemon --stdio` on this machine.
machine() {
    {
        echo "#!$SHELL"
        echo "sync='$sync'"
        # The daemon takes the place of this program, so this is its number too.
        echo 'echo $$ >> "$sync/pids"'
        echo 'echo started >> "$sync/used-${0##*/}"'
        cat
    } > "$machines/$1"
    chmod +x "$machines/$1"
}

uri() {
    echo "ssh-ng://localhost?remote-program=$machines/$1"
}

machine good <<'EOF'
exec nix-daemon "$@"
EOF

# Fills `outPath` without building or writing anything.
findOutPaths() {
    local spec i=0 paths
    mapfile -t paths < <(nix-instantiate --eval --strict --json "$expr" \
        --argstr configNix "$config_nix" --argstr names "$*" | jq -r '.[]')
    [[ ${#paths[@]} -eq $# ]] || fail "cannot find the output paths of: $*"
    for spec in "$@"; do
        outPath[${spec%%@*}]=${paths[i]}
        i=$((i + 1))
    done
}

# startBuild LIMIT NAME[@FEATURE[@SECONDS]]...: one client for all these builds, on the
# machines in `builders`. It is stopped after LIMIT seconds.
startBuild() {
    local limit=$1
    shift
    findOutPaths "$@"
    rm -f "$sync"/used-*
    began=$SECONDS
    timeout -k 10 "$limit" nix-build "$expr" \
        --argstr configNix "$config_nix" --argstr names "$*" --store "$store" \
        --builders "$builders" -j0 --no-out-link -vvv "${buildArgs[@]}" \
        > "$TEST_ROOT/out-paths" 2> "$log" &
    clientPid=$!
}

# Sets `status` and `seconds`.
waitForBuild() {
    status=0
    wait "$clientPid" || status=$?
    clientPid=
    seconds=$((SECONDS - began))
}

build() {
    startBuild "$@"
    waitForBuild
}

# Stops the client as Ctrl-C would, and says how long that takes. It must not need the
# help of the time limit.
stopBuild() {
    local before=$SECONDS
    kill -TERM "$clientPid"
    for _ in $(seq 200); do
        kill -0 "$clientPid" 2> /dev/null || break
        sleep 0.1
    done
    if kill -0 "$clientPid" 2> /dev/null; then
        wrong "$1: the client was still running 20 s after SIGTERM"
        kill -KILL -- "-$clientPid" 2> /dev/null || true
    fi
    waitForBuild
    result "$1: stopped, the client ended after $((SECONDS - before)) s with status $status"
}

isBuilt() {
    [[ $(nix store cat --store "$store" "${outPath[$1]}" 2> /dev/null) == "$1" ]]
}

yesNo() {
    if "$@"; then echo yes; else echo no; fi
}

# Did this build start the machine NAME, and how often?
wasUsed() {
    [[ -e $sync/used-$1 ]]
}

timesUsed() {
    if wasUsed "$1"; then wc -l < "$sync/used-$1"; else echo 0; fi
}

# A signal (`abort` is 134), a failed assertion, or Nix's own words. 124 and 137 are the time
# limit.
crashed() {
    [[ $status -ge 128 && $status -ne 137 ]] \
        || command grep -aq -e "Assertion '.*' failed" -e "Nix crashed" "$log"
}

# Without colours, and nothing in it that a terminal would act on.
plain() {
    sed $'s/\e\\[[0-9;]*m//g' | cat -v | cut -c1-300
}

# Whatever a machine does, the client must not crash or hang, and nothing of the machines
# may be left when it has ended.
checkClient() {
    local pid left
    if crashed; then
        wrong "$1: Nix crashed, status of the client $status, $(command grep -a -m1 "Assertion '" "$log" | plain)"
    elif [[ $status -eq 124 || $status -eq 137 ]]; then
        wrong "$1: the client was still running after $seconds s"
    fi
    for _ in $(seq 75); do
        left=
        while read -r pid; do
            ! kill -0 "$pid" 2> /dev/null || left+=" $pid"
        done < "$sync/pids"
        [[ -n $left ]] || break
        sleep 0.2
    done
    if [[ -n $left ]]; then
        wrong "$1: processes of the machines are left 15 s after the client ended:$left"
        stopMachines
    fi
    : > "$sync/pids"
}

# Why the client gave up the machine NAME, in its own words.
reason() {
    { command grep -a -m1 "annot build .*/$1'" "$log" || true; } | sed "s/.*\/$1': //; s/error: //g" | plain
}

# Builds NAME on a machine that writes down what it answers in `$sync/answers`. `answerEnds`
# is after how many bytes each answer is complete, not counting the values that follow it.
# The first one ends the hello.
recordAnswers() {
    machine recorder <<'EOF'
# `tee` gives each piece to the file first, as the client may end right after it has it.
exec > >(exec tee /dev/fd/3 3>&1 > "$sync/answers")
exec nix-daemon "$@"
EOF
    builders="$(uri recorder) - - 1 1"
    build 60 "$1"
    if [[ $status -ne 0 ]] || ! isBuilt "$1"; then
        fail "a build on a normal machine does not work, status $status"
    fi
    # The daemon ends each answer with `STDERR_LAST`. All numbers have 8 bytes.
    mapfile -t answerEnds < <(od -An -v -t x8 -w8 "$sync/answers" \
        | awk '$1 == "00000000616c7473" { print NR * 8 }')
    hello=${answerEnds[0]}
    total=$(wc -c < "$sync/answers")
    echo "$hello" > "$sync/hello"
    result "the hello of the daemon has $hello bytes, all its answers for a small build have $total," \
        "complete answers after ${answerEnds[*]}"
}

# A number and a text as the protocol sends them: 8 bytes with the lowest first, and the
# length, the text and zeros up to the next multiple of 8.
num() {
    printf '%b' "$(printf '\\x%02x' \
        $(($1 & 255)) $(($1 >> 8 & 255)) $(($1 >> 16 & 255)) $(($1 >> 24 & 255)) \
        $(($1 >> 32 & 255)) $(($1 >> 40 & 255)) $(($1 >> 48 & 255)) $(($1 >> 56 & 255)))"
}

str() {
    num ${#1}
    printf '%s' "$1"
    head -c $(((8 - ${#1} % 8) % 8)) /dev/zero
}
