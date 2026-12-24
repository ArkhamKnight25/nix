#!/usr/bin/env bash

# What a machine writes to its standard error reaches the user, who can then see why it
# does not work.

source common.sh
source worst-strange-common.sh

recordAnswers strange-first

inLog() {
    command grep -aq "$1" "$log"
}

# 1. It gives a reason and ends before its hello.
machine disk-full <<'EOF'
echo "strange-machine: the disk is full" >&2
exit 3
EOF
builders="$(uri disk-full) - - 1 2 ; $(uri good) - - 1 1"
build 60 strange-disk-full
result "disk-full: status $status, $seconds s, the user sees the text of the machine:" \
    "$(yesNo inLog "the disk is full"), $(reason disk-full)"
checkClient disk-full
{ [[ $status -eq 0 ]] && wasUsed good && isBuilt strange-disk-full; } \
    || wrong "disk-full: not built on the other machine, status $status"
[[ -n $(reason disk-full) ]] || wrong "disk-full: no error that names the machine"
inLog "strange-machine: the disk is full" || wrong "disk-full: the text of the machine is lost"

# 2. It gives a reason and dies when the build has begun.
machine power-gone <<'EOF'
exec > >(
    dd bs=1 count="$(< "$sync/hello")" status=none
    echo "strange-machine: the power is gone" >&2
    kill -KILL $$ 2> /dev/null
)
exec nix-daemon "$@"
EOF
builders="$(uri power-gone) - - 1 1"
build 60 strange-power-gone
result "power-gone: status $status, $seconds s, the user sees the text of the machine:" \
    "$(yesNo inLog "the power is gone"), $(reason power-gone)"
checkClient power-gone
[[ $status -ne 0 ]] || wrong "power-gone: status 0, but the machine died"
[[ -n $(reason power-gone) ]] || wrong "power-gone: no error that names the machine"
inLog "strange-machine: the power is gone" || wrong "power-gone: the text of the machine is lost"

# 3. It writes a lot, and then everything is as always.
machine talks <<'EOF'
seq -f 'strange-machine: line %g' 5000 >&2
exec nix-daemon "$@"
EOF
builders="$(uri talks) - - 1 1"
build 60 strange-talks
lines=$(command grep -ac 'strange-machine: line' "$log" || true)
result "talks: status $status, $seconds s, $lines of 5000 lines reached the user"
checkClient talks
{ [[ $status -eq 0 ]] && isBuilt strange-talks; } || wrong "talks: not built, status $status"
# A message of the client can land in the middle of a line, as both write to the same file.
[[ $lines -ge 4990 ]] || wrong "talks: some lines of the machine are lost"

builders="$(uri good) - - 1 1"
build 60 strange-power-gone
[[ $status -eq 0 ]] || wrong "the next build does not work, status $status"

# 4. As 1, but the builds run in a daemon, as on most computers.
socket="$TEST_ROOT/socket"
daemonLog="$TEST_ROOT/daemon-log"
NIX_REMOTE='' nix --extra-experimental-features nix-command daemon \
    --store "local?root=$TEST_ROOT/daemon-store" --socket-path "$socket" 2> "$daemonLog" &
extraPid=$!
for _ in $(seq 100); do
    [[ ! -S $socket ]] || break
    sleep 0.1
done
[[ -S $socket ]] || fail "the daemon did not start"

# The machine that works must use the store of this test, and not that of the daemon.
began=$SECONDS
status=0
timeout -k 10 60 nix build -f "$expr" --argstr configNix "$config_nix" --argstr names strange-daemon \
    --store "unix://$socket" --no-link -vvv -j0 \
    --builders "$(uri disk-full) - - 1 2 ; $(uri good)&remote-store=local - - 1 1" \
    2> "$log" || status=$?
seconds=$((SECONDS - began))
result "disk-full through a daemon: status $status, $seconds s, the text of the machine is" \
    "on the terminal of the user: $(yesNo inLog "the disk is full")," \
    "in the log of the daemon: $(yesNo command grep -aq "the disk is full" "$daemonLog")"
checkClient "disk-full through a daemon"
[[ $status -eq 0 ]] || wrong "disk-full through a daemon: status $status"
[[ -n $(reason disk-full) ]] || wrong "disk-full through a daemon: no error that names the machine"
inLog "the disk is full" || weak "disk-full through a daemon: the user reads that the machine failed, but not why"
kill -0 "$extraPid" 2> /dev/null || wrong "disk-full through a daemon: the daemon is gone"

endTest
