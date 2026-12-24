#!/usr/bin/env bash

# Three machines get 300 MiB each and send 300 MiB back, all at the same time. One thread of the
# client does all of it. This only measures how fast that is and how busy the client is.

source worst-bigdata-common.sh

needDisk 5
smallBuild

inputs=()
for i in 0 1 2; do
    file="$TEST_ROOT/worst-bigdata-input-$i"
    dd if=/dev/urandom of="$file" bs=1M count=300 iflag=fullblock status=none
    inputs+=("$(timeout 100 nix-store --store "$clientStore" --add "$file")")
    rm "$file"
done
timeout 100 sync || true

# Remember a moment, and how much processor time the client itself had used by then (without the
# processes that it started), in 1/100 seconds.
declare -A used
moment() { # <name>
    if [[ -z ${seen[$1]:-} ]]; then
        note "$1"
        used[$1]=$cpu
    fi
}

look() {
    local fields
    if read -r -a fields 2> /dev/null < "/proc/$clientPid/stat"; then
        cpu=$((fields[13] + fields[14]))
    fi
    ! grepQuiet "^copying dependencies to " "$log" || moment sending
    [[ ! -e $sync/started_0 || ! -e $sync/started_1 || ! -e $sync/started_2 ]] || moment sent
    ! grepQuiet "^copying outputs from " "$log" || moment receiving
    [[ -z ${seen[client_ended]:-} ]] || moment received
}

busy() { # <name> <name>
    local time=$((${used[$2]:-0} - ${used[$1]:-0}))
    echo "$((time / 100)).$((time % 100 / 10))"
}

cpu=0
machines="ssh-ng://localhost - - 1 1 m0 ; ssh-ng://localhost?compress=true - - 1 1 m1 ; ssh-ng://localhost?compress=false - - 1 1 m2"
startClient -A three --arg inputs "[ \"${inputs[0]}\" \"${inputs[1]}\" \"${inputs[2]}\" ]"
watchClient 200

result "3 x 300 MiB went to three machines in $(secs sending sent) s, the client itself was busy for $(busy sending sent) s of it"
result "3 x 300 MiB came back in $(secs receiving received) s, the client itself was busy for $(busy receiving received) s of it"
reportMemory

for i in 0 1 2; do
    resultFile=$(echo "$clientStore"/nix/store/*-worst-bigdata-three-"$i")
    cmp "$clientStore/nix/store/${inputs[i]##*/}" "$resultFile" || problem "the client got a different result from machine $i"
done

finish
