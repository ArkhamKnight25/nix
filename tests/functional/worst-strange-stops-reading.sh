#!/usr/bin/env bash

# A machine that stops reading in the middle of an upload holds up only the builds that use
# it, and the client can be stopped. If the machine closes the connection instead, its build
# fails with a clear error, and the same machine can be used again.

source common.sh
source worst-strange-common.sh

# 8 MB, much more than fits into the pipes between the client and the daemon.
head -c 8000000 /dev/zero > "$TEST_ROOT/source"
useFeatures healthy strange

# 1. It takes 200000 bytes and then nothing more, but it keeps the connection.
machine stuck <<'EOF'
exec < <(dd bs=1 count=200000 status=none; exec sleep 1000)
exec nix-daemon "$@"
EOF
builders="$(uri stuck) - - 2 1 strange ; $(uri good) - - 1 1 healthy"
startBuild 120 stuck-1@strange stuck-2@strange healthy@healthy
while ! isBuilt healthy && [[ $((SECONDS - began)) -lt 60 ]] && kill -0 "$clientPid" 2> /dev/null; do
    sleep 0.2
done
result "stuck: the build on the other machine was done after $((SECONDS - began)) s: $(yesNo isBuilt healthy)"
isBuilt healthy || wrong "stuck: it held up the build on the other machine"

while [[ $((SECONDS - began)) -lt 20 ]] && kill -0 "$clientPid" 2> /dev/null; do
    sleep 0.5
done
if kill -0 "$clientPid" 2> /dev/null; then
    result "stuck: builds that copy to the machine:" \
        "$(command grep -ac "copying dependencies to '.*/stuck'" "$log")," \
        "builds that asked for the lock before that:" \
        "$(command grep -ac "waiting for the upload lock to '.*/stuck'" "$log")"
    weak "stuck: the client still waits after $((SECONDS - began)) s, there is no time limit for an upload"
    stopBuild stuck
    [[ $status -ne 0 ]] || wrong "stuck: stopped, but status 0"
else
    # Fine too: then there is a time limit.
    waitForBuild
    result "stuck: the client did not wait, status $status after $seconds s"
fi
checkClient stuck

builders="$(uri good) - - 2 1 strange"
build 60 stuck-1@strange stuck-2@strange
result "stuck, next build: status $status"
[[ $status -eq 0 ]] || wrong "stuck: the next build does not work"

# 2. It closes its side after 200000 bytes, but only the first time.
machine closes-once <<'EOF'
if mkdir "$sync/has-closed" 2> /dev/null; then
    exec < <(exec dd bs=1 count=200000 status=none)
fi
exec nix-daemon "$@"
EOF
# The builds above have brought the old source to the machine.
head -c 8000001 /dev/zero > "$TEST_ROOT/source"
builders="$(uri closes-once) - - 1 1 strange"
build 60 closes@strange
why=$(reason closes-once)
result "closes: status $status, $seconds s, ${why:-no error}"
checkClient closes
[[ $status -ne 0 ]] || wrong "closes: status 0, but the upload was cut"
[[ -n $why ]] || wrong "closes: no error that names the machine"

build 60 closes@strange
result "closes, next build on the same machine: status $status"
checkClient "closes, next build"
{ [[ $status -eq 0 ]] && isBuilt closes; } || wrong "closes: the next build does not work"

endTest
