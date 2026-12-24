#!/usr/bin/env bash

# Run a Nix command and measure what it costs: the time, the memory of the command
# and of the programs it starts, and how many processes start meanwhile.
#
# Usage: worst-busy-measure.sh DIRECTORY SECONDS COMMAND...
#
# DIRECTORY gets `client.out` and `client.log` (what the command prints) and `measured`
# (one line of `name=value`). The exit status is the one of the command, or 124 if it
# had to be stopped after SECONDS, or 137 if it did not even stop then.
#
# The loop uses only what bash has built in, so it starts no processes itself.

set -u

dir=$1
limit=$2
shift 2

rm -f "$dir/pid" "$dir/nap"
# Nobody writes to it, so reading with a time limit is a `sleep`.
mkfifo "$dir/nap"
exec {nap}<> "$dir/nap"

# Processes and threads that the whole computer has started since it booted.
countStarted() {
    local key value
    started=0
    while read -r key value; do
        [[ $key != processes ]] || started=$value
    done < /proc/stat
}

peakRss=0 peakPss=0 peakHelpers=0

# `nix-daemon` is what a fake machine (`ssh-ng://localhost`) runs. It and its
# builders belong to the machine, not to the client.
look() {
    local file line pid name up key value pss=0 helpers=0
    local -A parent=() program=()

    for file in /proc/[0-9]*/stat; do
        # `pid (name) state parent ...`, and the name can contain anything.
        { read -r line < "$file"; } 2> /dev/null || continue
        pid=${line%% *}
        name=${line#*\(}
        program[$pid]=${name%\)*}
        line=${line##*\) }
        line=${line#* }
        parent[$pid]=${line%% *}
    done

    for pid in "${!parent[@]}"; do
        up=$pid
        while [[ $up != "$client" && ${program[$up]-} != nix-daemon && ${parent[$up]-0} -gt 1 ]]; do
            up=${parent[$up]}
        done
        [[ $up == "$client" ]] || continue
        [[ $pid == "$client" ]] || helpers=$((helpers + 1))
        while read -r key value _; do
            [[ $key != Pss: ]] || pss=$((pss + value))
        done 2> /dev/null < "/proc/$pid/smaps_rollup"
    done

    while read -r key value _; do
        [[ $key != VmHWM: ]] || peakRss=$value
    done 2> /dev/null < "/proc/$client/status"

    [[ $pss -le $peakPss ]] || peakPss=$pss
    [[ $helpers -le $peakHelpers ]] || peakHelpers=$helpers
}

countStarted
startedBefore=$started
begin=${EPOCHREALTIME/[^0-9]/}

# shellcheck disable=SC2016 # for the inner shell
timeout -k 10 "$limit" "$BASH" -c 'echo $$ > "$0"; exec "$@"' "$dir/pid" "$@" > "$dir/client.out" 2> "$dir/client.log" &
runner=$!
trap 'kill -KILL -- "-$runner" 2> /dev/null' EXIT

client=0
for ((i = 0; i < 100; i++)); do
    if [[ -s $dir/pid ]]; then
        read -r client < "$dir/pid"
        break
    fi
    read -r -t 0.05 -u "$nap" _
done

while [[ $client -gt 0 && -d /proc/$client ]]; do
    look
    read -r -t 0.2 -u "$nap" _
done

status=0
wait "$runner" || status=$?
end=${EPOCHREALTIME/[^0-9]/}
countStarted

micro=$((end - begin))
printf 'seconds=%d.%d client-peak-rss-mb=%d client-and-helpers-peak-pss-mb=%d most-helpers-at-once=%d processes-and-threads-started=%d\n' \
    $((micro / 1000000)) $((micro / 100000 % 10)) \
    $((peakRss / 1024)) $((peakPss / 1024)) "$peakHelpers" $((started - startedBefore)) > "$dir/measured"

exit "$status"
