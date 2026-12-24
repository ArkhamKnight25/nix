# shellcheck shell=bash
# shellcheck disable=SC2034 # the tests use what is set here

# Sourced by `worst-dies-*.sh`, after `common.sh`.
#
# The machine `deadbox` dies while the client uses it, and no goodbye packet comes. A script
# stands in for `ssh`, which notices this after some seconds, or never. The builds on
# `deadbox` have to fail with its name. The build on the healthy machine, `localhost`, has to
# go on.

TODO_NixOS
# The code before in-process remote builds does not have this function.
if declare -F requireDaemonIsThisVersion > /dev/null; then requireDaemonIsThisVersion; fi
[[ $(type -p flock) ]] || skipTest "flock not installed"

echo "system-features = dies other" >> "${test_nix_conf?}"
restartDaemon

cache="$TEST_ROOT/cache"
fakeBin="$TEST_ROOT/fake-ssh"
client=
problems=0
mkdir "$fakeBin"
head -c 20000000 /dev/zero > "$TEST_ROOT/big"

cleanUp() {
    local dir
    [[ -z $client ]] || kill -KILL -- -"$client" 2> /dev/null || true
    for dir in "$TEST_ROOT"/wire-*; do
        touch "$dir/go" "$dir/dead" "$dir/end" 2> /dev/null || true
        # shellcheck disable=SC2046
        kill -KILL $(cat "$dir/ssh-pids" "$dir/child-pids" 2> /dev/null) 2> /dev/null || true
    done
}
trap 'cleanUp; killDaemon' EXIT

# `local -` keeps `set +x` inside a function.
result() {
    local -
    { set +x; } 2> /dev/null
    echo "RESULT $*" >&2
}

# Only takes a note, so that the RESULT lines of the other cases still come.
problem() {
    problems=$((problems + 1))
    result "PROBLEM $*"
}

# within <seconds> <command>...: waits until the command succeeds.
within() {
    local -
    { set +x; } 2> /dev/null
    local end=$((SECONDS + $1))
    shift
    until "$@"; do
        [[ $SECONDS -lt $end ]] || return 1
        sleep 0.2
    done
}

cat > "$fakeBin/ssh" <<EOF
#!$SHELL
EOF
cat >> "$fakeBin/ssh" <<'EOF'
# The code before in-process builds asks for a master connection. There is none.
[[ " $* " != *" -O check "* ]] || exit 255
wire=$DIES_WIRE
host=$1
while [[ $# -gt 0 && $1 != -- ]]; do shift; done
shift
moment=$(< "$wire/moment")
ending=$(< "$wire/ending")
children=
echo $$ >> "$wire/ssh-pids"

# Nothing goes through any more, in both directions. Only ssh itself can end this.
dead() {
    touch "$wire/dead"
    if [[ $ending == never ]]; then
        until [[ -e $wire/end || $SECONDS -ge 120 ]]; do sleep 0.5; done
    else
        sleep "$ending"
    fi
    echo "Timeout, server $host not responding." >&2
    kill -KILL $children 2> /dev/null
    exit 255
}

[[ $moment != login ]] || dead
echo started
[[ $moment != hello ]] || dead

# Two fifos are the wire. This script keeps both open, so that the end of a relay is only
# silence, and not the end of the file.
fifos=$(mktemp -d "$wire/fifos.XXXXXX")
mkfifo "$fifos/up" "$fifos/down"
exec 3<&0 4<> "$fifos/up" 5<> "$fifos/down"

# Passes everything on. It stops in the middle of the big copy: 200 reads are 13 MB at most.
relay() {
    [[ $moment != "$1" ]] || exec dd bs=64k count=200 status=none
    exec cat
}
relay upload <&3 > "$fifos/up" 3<&- 4<&- 5<&- &
up=$!
relay download < "$fifos/down" 3<&- 4<&- 5<&- &
down=$!
"$@" < "$fifos/up" > "$fifos/down" 3<&- 4<&- 5<&- &
daemon=$!
children="$up $down $daemon"
echo "$children" >> "$wire/child-pids"

# After two minutes this ends by itself, also if the test was killed.
while [[ $SECONDS -lt 120 ]] && kill -0 "$daemon" 2> /dev/null; do
    case $moment in
        upload) kill -0 "$up" 2> /dev/null || touch "$wire/full" ;;
        download) kill -0 "$down" 2> /dev/null || touch "$wire/full" ;;
    esac
    if [[ -e $wire/cut && ! -e $wire/back ]]; then
        kill -STOP "$up" "$down" 2> /dev/null
        [[ $ending == comes-back ]] || dead
        sleep 3
        touch "$wire/back"
        kill -CONT "$up" "$down"
    fi
    sleep 0.2
done
kill -KILL $children 2> /dev/null
EOF
chmod +x "$fakeBin/ssh"

cat > "$TEST_ROOT/dies.nix" <<'EOF'
{ configNix, wire, big, tag, kind, victims }:
with import configNix;
let
  build = name: feature: buildCommand: mkDerivation {
    name = "dies-${tag}-${name}";
    requiredSystemFeatures = [ feature ];
    inherit buildCommand;
  };

  # Goes on only when the file is there. Gives up after a minute.
  waitFor = file: ''
    for i in $(seq 120); do
      [ ! -e ${wire}/${file} ] || break
      sleep 0.5
    done
    [ -e ${wire}/${file} ]
  '';

  victim = name: {
    quick = "echo ${name} > $out";
    upload = "wc -c < ${builtins.path { path = /. + big; name = "dies-big"; }} > $out";
    build = ''
      touch ${wire}/building-${name}
      ${waitFor "go"}
      echo ${name} > $out
    '';
    download = "head -c 20000000 /dev/zero > $out";
  }.${kind};
in
builtins.genList (n: build "victim${toString n}" "dies" (victim "victim${toString n}")) victims
++ [
  (build "other" "other" ''
    ${waitFor "dead"}
    echo other > $out
  '')
]
EOF

# start <name> <kind> <moment> <ending> <victims> <option of nix-build>...
start() {
    name=$1
    kind=$2
    problemsBefore=$problems
    wire="$TEST_ROOT/wire-$name"
    mkdir "$wire"
    echo "$3" > "$wire/moment"
    echo "$4" > "$wire/ending"
    local victims=$5 features=other
    # These builds can also go to the healthy machine.
    [[ $kind != quick ]] || features=dies,other
    shift 5
    PATH="$fakeBin:$PATH" DIES_WIRE="$wire" timeout 100 nix-build "$TEST_ROOT/dies.nix" \
        --argstr configNix "${config_nix?}" --argstr wire "$wire" --argstr big "$TEST_ROOT/big" \
        --argstr tag "$name" --argstr kind "$kind" --arg victims "$victims" \
        --store "file://$cache?compression=none" -j0 --keep-going --no-out-link -vvv \
        --builders "ssh-ng://deadbox - - 4 2 dies ; ssh-ng://localhost - - 4 1 $features" \
        "$@" > "$wire/out" 2> "$wire/log" &
    client=$!
}

clientEnded() {
    ! kill -0 "$client" 2> /dev/null
}

# finish <seconds>: the client has to end by itself in this time. Sets `status`.
finish() {
    if ! within "$1" clientEnded; then
        problem "$name: the client still runs after $1 s"
        kill -KILL -- -"$client" 2> /dev/null || true
    fi
    status=0
    wait "$client" || status=$?
    client=
}

# How many lines of the log match, each text counted once.
countInLog() {
    { command grep -o "$1" "$wire/log" || true; } | sort -u | wc -l
}

bothLoggedIn() {
    [[ $(command grep -c "waiting for the upload lock to 'ssh-ng://deadbox'" "$wire/log") -ge 2 ]]
}

copyingBack() {
    command grep -q "copying path '.*-victim[01]' from 'ssh-ng://deadbox'" "$wire/log"
}

healthyDone() {
    command grep -qs -- "-dies-$name-other$" "$cache"/*.narinfo
}

noSshLeft() {
    local pid
    while read -r pid; do
        ! kill -0 "$pid" 2> /dev/null || return 1
    done < "$wire/ssh-pids"
}

# Slots and upload locks that somebody still holds.
busyLocks() {
    local file
    for file in "$NIX_STATE_DIR"/current-load/*; do
        flock -n "$file" true || echo -n "${file##*/} "
    done
}

# dieAt <moment> <ending> <name> <option of nix-build>...
# Starts builds and lets `deadbox` die at this moment. Sets `died`.
dieAt() {
    local moment=$1
    case $moment in
        login | hello) start "$3" quick "$moment" "$2" 3 "${@:4}" ;;
        *) start "$3" "$moment" "$moment" "$2" 2 "${@:4}" ;;
    esac

    # In `upload`, one build is in the middle of its copy and the other waits for its turn.
    case $moment in
        upload) within 40 test -e "$wire/full" && within 40 bothLoggedIn ;;
        build) within 40 test -e "$wire/building-victim0" && within 40 test -e "$wire/building-victim1" ;;
        download) within 40 test -e "$wire/full" && within 5 copyingBack ;;
    esac || problem "$name: the right moment never came"
    touch "$wire/cut"
    within 20 test -e "$wire/dead" || problem "$name: deadbox did not die, was ssh started at all?"
    died=$SECONDS
}

# Nothing may be left of a client that has ended.
checkClean() {
    local locks
    locks=$(busyLocks)
    result "$name: still taken: ${locks:-nothing}"
    [[ -z $locks ]] || problem "$name: slots or upload locks are still taken"
    within 5 noSshLeft || problem "$name: an ssh still runs"
    ! command grep -q "Nix crashed" "$wire/log" || problem "$name: Nix crashed"
    touch "$wire/go" "$wire/dead" "$wire/end"
    if [[ $problems -gt $problemsBefore ]]; then
        echo "--- $name: the end of the client's log ---" >&2
        tail -n 60 "$wire/log" >&2
    fi
}

# The end of the test.
summary() {
    result "summary: $problems problems"
    [[ $problems -eq 0 ]] || fail "$problems problems, see the lines with RESULT PROBLEM"
}
