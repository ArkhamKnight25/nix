#!/usr/bin/env bash

# How many open files one remote build costs the client, inside the client and
# through the hook. Whether the number stays flat over many builds. Whether
# Nix raises a small soft limit by itself.

source worst-limits-common.sh

findRoutes

# Part 1: the price of one build, from the difference between 8 and 24 builds.

declare -A price
for name in "${routes[@]}"; do
    useRoute "$name"
    total=()
    for n in 8 24; do
        newRun "$route-$n"
        startBuilds 300 "" "$n" "$n" -v "${routeArgs[@]}"
        waitForBuilders "$n" 60
        sleep 1
        countFds "$clientPid"
        total[n]=$fdTotal
        result "$route: $started of $n builds wait on the machine: $(describeFds)"
        touch "$sync/release"
        endClient
        built=$(countBuilt)
        if (( status != 0 || built != n )); then
            mistake "$route: $built of $n builds were built, exit status $status"
            showErrors "$log"
        fi
    done
    price[$route]=$(awk -v few="${total[8]}" -v many="${total[24]}" 'BEGIN { printf "%.1f", (many - few) / 16 }')
    result "$route: one build costs the client ${price[$route]} open files, and $(
        awk -v many="${total[24]}" -v price="${price[$route]}" 'BEGIN {
            base = many - 24 * price
            printf "%d are open without any build", base
            if (price > 0)
                printf ", so there is room for about %d builds with a limit of 256, %d with 1024, %d with 4096",
                    (256 - base) / price, (1024 - base) / price, (4096 - base) / price
        }'
    )"
    if awk -v price="${price[$route]}" 'BEGIN { exit !(price > 8 || price < 1) }'; then
        mistake "$route: ${price[$route]} open files per build, about 5 were expected"
    fi
done
if [[ -n ${price[in-process]-} ]] \
    && awk -v new="${price[in-process]}" -v old="${price[hook]}" 'BEGIN { exit !(new > old + 0.5) }'; then
    weakPoint "a build inside the client needs more open files than one through the hook"
fi

# Part 2: 48 short builds, 4 at a time. The client must not need more in the
# second half than in the first one.

useRoute "${routes[0]}"
newRun "$route-one-by-one"
touch "$sync/release"
startBuilds 300 "" 48 4 -v --option build-poll-interval 1 "${routeArgs[@]}"
# Not before the first build runs: a client that just starts has less of all.
waitForBuilders 1 60
: > "$run/samples"
while clientRuns; do
    countFds "$clientPid"
    memory=$(procStatus VmRSS "$clientPid")
    if (( fdTotal > 0 )) && [[ -n $memory ]]; then
        echo "$fdTotal $(listStacks "$clientPid" | wc -l) $memory" >> "$run/samples"
    fi
    sleep 0.2
done
endClient
built=$(countBuilt)
if (( status != 0 || built != 48 )); then
    mistake "$route: $built of 48 short builds were built, exit status $status"
    showErrors "$log"
fi

# The least and the most of each column of the samples, in both halves.
declare -A seen
while read -r what half least most; do
    seen[$what-$half-least]=$least
    seen[$what-$half-most]=$most
done < <(awk '
    { for (i = 1; i <= 3; i++) value[NR, i] = $i + 0 }
    END {
        split("files stacks memory", what, " ")
        for (i = 1; i <= 3; i++)
            for (half = 1; half <= 2; half++) {
                first = half == 1 ? 1 : int(NR / 2) + 1
                last = half == 1 ? int(NR / 2) : NR
                least = most = value[first, i] + 0
                for (line = first; line <= last; line++) {
                    if (value[line, i] < least) least = value[line, i]
                    if (value[line, i] > most) most = value[line, i]
                }
                print what[i], half, least, most
            }
    }' "$run/samples")

halves() {
    echo "at least ${seen[$1-1-least]} then ${seen[$1-2-least]}, at most ${seen[$1-1-most]} then ${seen[$1-2-most]}"
}

# What is not given back lifts the least and the most. One of them alone can be
# chance, because the client is only looked at a few times a second.
grows() {
    (( ${seen[$1-2-least]} > ${seen[$1-1-least]} + $2 && ${seen[$1-2-most]} > ${seen[$1-1-most]} + $2 ))
}

samples=$(wc -l < "$run/samples")
result "$route: 48 short builds on 4 slots took $took seconds, looked $samples times. In the first and in the second half there were:"
result "$route:   open files: $(halves files)"
result "$route:   stacks of 8 MiB (threads too): $(halves stacks)"
result "$route:   KiB of memory: $(halves memory)"
if (( samples < 10 )); then
    result "$route:   these are too few looks to say anything"
elif grows files 8; then
    mistake "$route: the number of open files grows from build to build"
elif grows stacks 4; then
    mistake "$route: the stacks of finished builds are not given back"
fi

# Part 3: only the soft limit is small. Nix may raise it, and must.

hard=$(ulimit -Hn)
if [[ $hard == unlimited ]]; then hard=1048576; fi
newRun "$route-soft-limit"
startBuilds 400 "-Sn 256" 80 80 -v "${routeArgs[@]}"
waitForBuilders 80 60
sleep 1
countFds "$clientPid"
read -r soft _ <<< "$(openFileLimits "$clientPid")"
result "$route: started with a soft limit of 256, the client now has ${soft:-?} (hard limit $hard); $started of 80 builds wait: $(describeFds)"
touch "$sync/release"
endClient
built=$(countBuilt)
result "$route: soft limit 256: $built of 80 builds were built, exit status $status, $took seconds"
if (( hard < 512 )); then
    result "$route: the hard limit of this shell is too small to say anything about that"
else
    if [[ $soft != "$hard" ]]; then
        mistake "$route: Nix did not raise its soft limit"
    fi
    if (( status != 0 || built != 80 )); then
        mistake "$route: a small soft limit made builds fail"
        showErrors "$log"
    fi
fi

endOfTest
