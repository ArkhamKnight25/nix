#!/usr/bin/env bash

# 100 remote builds at once while the client may only have 256 open files. That
# is a problem of the client, not of the machine: some builds must fail with a
# clear message and the others must be built.

source worst-limits-common.sh

n=100

findRoutes

declare -A builtWith
for name in "${routes[@]}"; do
    useRoute "$name"
    for keepGoing in --keep-going --no-keep-going; do
        newRun "$route$keepGoing"
        more=()
        if [[ $keepGoing == --keep-going ]]; then more=(--keep-going); fi
        # `-n` lowers the hard limit too, so Nix cannot raise it again.
        startBuilds 240 "-n 256" "$n" "$n" -v "${routeArgs[@]}" "${more[@]}"
        waitForBuilders "$n" 20
        if clientRuns; then
            countFds "$clientPid"
            result "$route, $keepGoing: no more builds start, the client has $(describeFds)"
        else
            result "$route, $keepGoing: the client ended before anybody told its builds to go on"
        fi
        touch "$sync/release"
        endClient
        built=$(countBuilt)
        builtWith[$route$keepGoing]=$built
        result "$route, $keepGoing: $n builds with a hard limit of 256: $started started on the machine, $built were built; at most $fdMost open files were seen; exit status $status after $took seconds. The log says:"
        showErrors "$log"

        if (( status == 0 && built < n )); then
            mistake "$route, $keepGoing: exit status 0, but only $built of $n builds were built"
        fi
        if (( status != 0 )) && ! grepQuiet "Too many open files" "$log"; then
            mistake "$route, $keepGoing: the reader is not told that there were too many open files"
        fi

        # What a user does next: the same again with enough open files.
        if [[ $keepGoing == --keep-going ]]; then
            log="$run/log-again"
            : > "$run/daemons"
            startBuilds 240 "" "$n" "$n" -v "${routeArgs[@]}"
            endClient
            built=$(countBuilt)
            result "$route: the same again without the small limit: $built of $n builds are there, exit status $status after $took seconds"
            if (( status != 0 || built != n )); then
                mistake "$route: the builds that failed before cannot be built now"
                showErrors "$log"
            fi
        fi
    done
done

if [[ -n ${builtWith[in-process--keep-going]-} ]]; then
    inside=${builtWith[in-process--keep-going]}
    hook=${builtWith[hook--keep-going]}
    if (( hook == 0 )); then
        mistake "nothing was built through the hook either, so there is nothing to compare with"
    elif (( inside * 2 < hook )); then
        weakPoint "with a full table $inside of $n builds are built inside the client, and $hook through the hook: one failed login writes the machine off for all the others"
    fi
fi

endOfTest
