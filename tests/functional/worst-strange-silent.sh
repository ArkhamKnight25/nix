#!/usr/bin/env bash

# A machine that says nothing holds up only its own builds. A client that waits for it can
# be stopped.

source common.sh
source worst-strange-common.sh

# Waits up to SECONDS until one of the two builds is done, and sets `first` to its name.
waitForFirst() {
    local limit=$1 name
    shift
    first=
    while [[ $((SECONDS - began)) -lt $limit ]]; do
        for name in "$@"; do
            if isBuilt "$name"; then
                first=$name
                return
            fi
        done
        sleep 0.2
    done
}

# 1. Nothing for 20 seconds, then a normal hello.
machine silent <<'EOF'
sleep 20
touch "$sync/silent-hello"
exec nix-daemon "$@"
EOF
# The faster machine gets the first build.
builders="$(uri silent) - - 1 2 ; $(uri good) - - 1 1"
startBuild 120 silent-a silent-b
waitForFirst 60 silent-a silent-b
firstAfter=$((SECONDS - began))
held=$(yesNo test -e "$sync/silent-hello")
waitForBuild
result "a machine is silent for 20 s: the build on the other machine was done after $firstAfter s," \
    "both after $seconds s, status $status"
checkClient "silent for 20 s"
wasUsed silent || wrong "silent for 20 s: the silent machine was not asked"
[[ -n $first && $held == no ]] || wrong "silent for 20 s: it held up the build on the other machine"
[[ $status -eq 0 ]] || wrong "silent for 20 s: status $status"
for name in silent-a silent-b; do
    isBuilt "$name" || wrong "silent for 20 s: $name is not built"
done

# 2. Five builds at once on a machine that needs 3 seconds for each hello.
machine sleepy <<'EOF'
sleep 3
date +%s >> "$sync/sleepy-hello"
exec nix-daemon "$@"
EOF
builders="$(uri sleepy) - - 5 1"
start=$(date +%s)
build 120 sleepy-1 sleepy-2 sleepy-3 sleepy-4 sleepy-5
result "5 builds at once, 3 s for each hello: hellos after" \
    "$(awk -v start="$start" '{ printf "%s%d", sep, $1 - start; sep = ", " }' "$sync/sleepy-hello") s," \
    "all done after $seconds s, status $status"
checkClient "5 builds, slow hello"
[[ $status -eq 0 ]] || wrong "5 builds, slow hello: status $status"
last=$(($(tail -n1 "$sync/sleepy-hello") - start))
if [[ $last -ge 12 ]]; then
    weak "5 builds, slow hello: one hello after the other, the last build has to wait $last s for it"
fi

# 3. Half a hello, and then nothing any more.
machine half <<'EOF'
printf 'oixd\0\0\0\0'
exec sleep 1000
EOF
builders="$(uri half) - - 1 2 ; $(uri good) - - 1 1"
startBuild 120 half-a half-b
waitForFirst 60 half-a half-b
result "half a hello, then silence: the build on the other machine was done after $((SECONDS - began)) s"
[[ -n $first ]] || wrong "half a hello: it held up the build on the other machine"
while [[ $((SECONDS - began)) -lt 25 ]] && kill -0 "$clientPid" 2> /dev/null; do
    sleep 0.5
done
if kill -0 "$clientPid" 2> /dev/null; then
    weak "half a hello: the client still waits for the machine after $((SECONDS - began)) s, there is no time limit"
    stopBuild "half a hello"
    [[ $status -ne 0 ]] || wrong "half a hello: stopped, but status 0"
else
    # Fine too: then there is a time limit, and the other machine got the build.
    waitForBuild
    result "half a hello: the client did not wait, status $status after $seconds s"
fi
checkClient "half a hello"

builders="$(uri good) - - 2 1"
build 60 half-a half-b
result "half a hello, next build: status $status"
[[ $status -eq 0 ]] || wrong "half a hello: the next build does not work"

endTest
