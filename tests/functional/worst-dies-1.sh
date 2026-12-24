#!/usr/bin/env bash

# A machine dies at five different moments. `ssh` notices it after 2 seconds, as it does with
# `ServerAliveInterval`. Builds that are not logged in yet go to the other machine. The others
# fail with the name of the machine. The next client works again.

source common.sh
source worst-dies-common.sh

for moment in login hello upload build download; do
    dieAt "$moment" 2 "$moment"
    finish 30
    result "$moment: exit status $status, over $((SECONDS - died)) s after the machine died. ssh needs 2 s"

    if [[ $kind == quick ]]; then
        logins=$(command grep -c "cannot build on 'ssh-ng://deadbox'" "$wire/log" || true)
        result "$moment: failed logins for 3 builds: $logins"
        [[ $status -eq 0 ]] || problem "$moment: the healthy machine can do it all, but the exit status is $status"
        [[ $logins -eq 1 ]] || problem "$moment: $logins failed logins, one is enough to know"
    else
        named=$(countInLog "Cannot build '.*-victim[01].drv' on 'ssh-ng://deadbox'")
        result "$moment: errors that name the machine: $named of 2"
        result "$moment: log: $(command grep -m1 -A1 "Cannot build '.*-victim" "$wire/log" | tr '\n' ' ')"
        [[ $status -eq 1 ]] || problem "$moment: the exit status is $status"
        [[ $named -eq 2 ]] || problem "$moment: an error does not name the machine"
    fi
    healthyDone || problem "$moment: the build on the healthy machine did not end well"
    checkClean

    # The machine is back, and a new client does the same again.
    start "$moment-again" "$kind" none 2 1
    touch "$wire/go" "$wire/dead"
    finish 60
    result "$name: exit status $status"
    [[ $status -eq 0 ]] || problem "$name: a new client does not work"
    checkClean
done

summary
