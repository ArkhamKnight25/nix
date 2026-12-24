#!/usr/bin/env bash

# A build prints 300,000 lines as fast as it can. Every line must be in the log file, the memory of
# the client must not grow with the log, and a second build must get through.

source worst-bigdata-common.sh

needDisk 2
smallBuild

# The machine reads this file too, and it writes a log of its own. Without bzip2 there it sends the
# lines much faster. The client gets this setting on its command line.
echo "compress-build-log = false" >> "$test_nix_conf"

look() {
    if [[ -e $sync/open && $memoryThen == 0 ]]; then
        sampleMemory
        memoryThen=$clientMemory
    fi
    noteDone other
    if [[ -n ${seen[other]:-} && ! -e $sync/enough ]]; then
        linesThen=$(command grep -c '^noise ' "$log")
        touch "$sync/enough"
    fi
    noteDone noisy
    [[ -z ${seen[noisy]:-} ]] || touch "$sync/stop"
}

# The second time without bzip2 in the client, to see how much of the delay comes from it.
for kind in compressed uncompressed; do
    compress=true
    [[ $kind == compressed ]] || compress=false
    linesThen="?"
    memoryThen=0
    drvPath=$(timeout 60 nix-instantiate worst-bigdata.nix -A noisy --argstr configNix "$config_nix" \
        --argstr sync "$sync" --argstr kind "$kind" --store "$clientStore")

    startClient -A noisy -A other -A ticker --option compress-build-log "$compress"
    watchClient 200
    readTimes noisy_started open
    lines=$(cat "$sync/noisy-lines" || echo 0)

    # Every line has its number, so a lost, doubled or mixed up line shows.
    timeout 60 nix log --store "$clientStore" "$drvPath" > "$TEST_ROOT/noisy-log" || true
    read -r inLog wrong < <(awk '
        $1 != "noise" || $2 != NR || NF != 3 || $3 !~ /only-noise$/ { wrong++ }
        END { print NR, wrong + 0 }' "$TEST_ROOT/noisy-log")
    onScreen=$(command grep -c '^noise ' "$log" || true)

    result "$kind log: $lines lines in $(secs noisy_started noisy) s; in the log file $inLog, wrong $wrong; on the screen $onScreen"
    result "$kind log: second build done $(secs open other) s after it was ready, the noisy build had printed $linesThen lines by then"
    reportDelays "$kind log" noisy_started noisy
    reportMemory
    result "$kind log: after 20000 lines the client had $((memoryThen / 1024)) MiB"

    ((lines >= 300000)) || problem "the noisy build did not print its 300000 lines"
    [[ $inLog == "$lines" && $wrong == 0 ]] || problem "the log file is not complete"
    [[ $onScreen == "$lines" ]] || problem "not all lines came to the screen"
    # All lines together have 25 MiB.
    ((clientMemory < memoryThen + 15 * 1024)) || problem "the client keeps the log in memory"
    # The noisy build waits for the second one, but not for ever.
    isBefore other noisy || problem "the second build did not get through while the other one printed $lines lines"
    ((${seen[other]:-0} - ${seen[open]:-0} < 20 * 1000000)) || problem "the noisy build holds up the second one"
    [[ $clientStatus == 0 ]] || break
done

finish
