#!/usr/bin/env bash

# A machine dies at five different moments, and `ssh` never notices, as without
# `ServerAliveInterval`. The client then waits for ever. But the build on the healthy machine
# has to end, and the user has to be able to stop the client.

source common.sh
source worst-dies-common.sh

for moment in login hello upload build download; do
    # The two options look as if they would help here.
    dieAt "$moment" never "never-$moment" --timeout 3 --max-silent-time 3

    if within 15 healthyDone; then
        result "$name: the build on the healthy machine ended after $((SECONDS - died)) s"
    else
        problem "$name: the build on the healthy machine waits for the dead one"
    fi

    sleep 5
    waits=yes
    ! clientEnded || waits=no
    result "$name: $((SECONDS - died)) s after the machine died, does the client still wait? $waits. Taken: $(busyLocks)"

    # Nix handles this like Ctrl-C, and `timeout` passes it on.
    stopped=$SECONDS
    kill -TERM "$client" 2> /dev/null || true
    finish 10
    result "$name: the client was stopped in $((SECONDS - stopped)) s, exit status $status"
    checkClean
done

# A short silence is no reason to lose a build. What the machine says meanwhile comes later.
start silence build build comes-back 1
touch "$wire/dead" # the healthy machine does not have to wait
within 40 test -e "$wire/building-victim0" || problem "$name: the build never ran"
touch "$wire/cut"
sleep 1
touch "$wire/go"
finish 40
result "$name: the machine was silent for 3 s, exit status $status"
[[ $status -eq 0 ]] || problem "$name: 3 s of silence have ended the build"
checkClean

summary
