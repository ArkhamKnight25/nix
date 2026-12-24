#!/usr/bin/env bash

# 150 and 200 remote builds at once in a client that may have 1024 open files.
# 150 must fit. 200 are at the edge, and are here to show what happens there.

source worst-limits-common.sh

findRoutes

for name in "${routes[@]}"; do
    useRoute "$name"
    for n in 150 200; do
        newRun "$route-$n"
        startBuilds 360 "-n 1024" "$n" "$n" -v --keep-going "${routeArgs[@]}"
        waitForBuilders "$n" 30
        startedAfter=$((SECONDS - clientStart))
        sleep 1
        if clientRuns; then
            countFds "$clientPid"
            result "$route: $started of $n builds wait on the machine after $startedAfter seconds: $(describeFds); at most $fdMost were seen"
            result "$route: the client uses $(procStatus VmRSS "$clientPid") KiB of memory, $(procStatus VmHWM "$clientPid") at most, and $(procStatus Threads "$clientPid") threads"
        else
            result "$route: the client ended before anybody told its $n builds to go on, $started had started"
        fi
        touch "$sync/release"
        endClient
        built=$(countBuilt)
        result "$route: $n builds with a hard limit of 1024: $built were built, exit status $status after $took seconds"
        if (( built != n )); then
            showErrors "$log"
        fi
        if (( status == 0 && built < n )); then
            mistake "$route: exit status 0, but only $built of $n builds were built"
        fi
        if (( n == 150 && ( status != 0 || built != n ) )); then
            mistake "$route: 150 builds do not fit into 1024 open files"
        fi
        if (( n == 200 && built < 180 )); then
            weakPoint "$route: only $built of 200 builds were built, although there is room for about 198"
        fi
    done
done

endOfTest
