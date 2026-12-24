#!/usr/bin/env bash

# 1 GiB goes to a machine and 500 MiB come back. The client must not keep the data in memory, and
# small builds that become ready during the upload must be done before the big one.

source worst-bigdata-common.sh

needDisk 5
smallBuild

# Random, so that nothing can make it smaller on the way.
file="$TEST_ROOT/worst-bigdata-input"
dd if=/dev/urandom of="$file" bs=1M count=1024 iflag=fullblock status=none
inputSum=$(sha256sum < "$file")
input=$(timeout 200 nix-store --store "$clientStore" --add "$file")
rm "$file"
# Otherwise the disk is still busy with it when the test begins.
timeout 100 sync || true

look() {
    local size
    # The machine writes what it receives into a temporary folder first.
    size=$(stat -c %s "$NIX_STORE_DIR"/tmp-*/x 2> /dev/null | sort -n | tail -n 1)
    ((${size:-0} < 1024 * 1024)) || note upload
    if ((${size:-0} >= 64 * 1024 * 1024)); then
        note ready
        touch "$sync/open"
    fi
    # If the upload was not seen, the test fails, but it need not wait for the gate.
    [[ ! -e $sync/big_started ]] || touch "$sync/open"
    noteDone other
    noteDone same
    noteDone big
    [[ -z ${seen[big]:-} ]] || touch "$sync/stop"
}

startClient -A big -A same -A other -A ticker --argstr input "$input"
watchClient 200
readTimes big_started big_built

# Both times include that the machine reads the file once more.
result "1024 MiB went to the machine in $(secs upload big_started) s"
result "small build on the other machine: done $(secs ready other) s after it was ready, $(secs other big_started) s before the upload was over"
result "small build on the same machine: done $(secs big_started same) s after the upload was over, $(secs same big) s before the big build"
result "500 MiB came back in $(secs big_built big) s"
reportDelays "during the upload" upload big_started
uploadDelay=$longest
reportDelays "while the machine builds" big_started big_built
reportDelays "while the result comes back" big_built big
reportMemory

[[ -n ${seen[ready]:-} ]] || problem "the test did not see the upload, so it says nothing about it"
isBefore other big || problem "the small build on the other machine was not done before the big one"
isBefore same big || problem "the small build on the same machine was not done before the big one"
# A slow disk may hold up the client for a moment, but not for a third of the upload.
if [[ $uploadDelay != "?" ]] && ((uploadDelay > 1000 && uploadDelay * 3000 > seen[big_started] - seen[upload])); then
    problem "the upload holds up the other builds"
fi
[[ $(cat "$sync/input-sum" || true) == "$inputSum" ]] || problem "the machine got a different input"
resultFile=$(echo "$clientStore"/nix/store/*-worst-bigdata-big-x)
[[ $(sha256sum < "$resultFile" || true) == "$(cat "$sync/result-sum" || true)" ]] || problem "the client got a different result"

finish
