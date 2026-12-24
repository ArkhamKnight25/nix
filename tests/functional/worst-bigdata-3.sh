#!/usr/bin/env bash

# When a big result has arrived, the client may have to read it again or wait for the disk. This
# shows how long the other builds stand still meanwhile. That is only slow, so it is no failure.

source worst-bigdata-common.sh

needDisk 3
smallBuild

file="$TEST_ROOT/worst-bigdata-data"
dd if=/dev/urandom of="$file" bs=1M count=500 iflag=fullblock status=none
dataHash=$(sha256sum < "$file" | cut -d' ' -f1)

look() {
    noteDone result
    [[ -z ${seen[result]:-} ]] || touch "$sync/stop"
}

for kind in normal hash optimise fsync; do
    options=()
    case $kind in
        optimise) options=(--option auto-optimise-store true) ;;
        fsync) options=(--option fsync-store-paths true) ;;
    esac
    timeout 100 sync || true

    startClient -A result -A ticker --argstr data "$file" --argstr dataHash "$dataHash" "${options[@]}"
    watchClient 100
    readTimes result_built

    # This includes that the machine reads the result once more.
    result "result $kind: 500 MiB came back in $(secs result_built result) s"
    reportDelays "result $kind" result_built result
    reportMemory

    resultFile=$(echo "$clientStore"/nix/store/*-worst-bigdata-result-"$kind")
    [[ $(sha256sum < "$resultFile" | cut -d' ' -f1 || true) == "$dataHash" ]] || problem "the client got a different result"
    [[ $clientStatus == 0 ]] || break

    # The next one needs the space.
    rm -f "$clientStore"/nix/store/*-worst-bigdata-result-* "$NIX_STORE_DIR"/*-worst-bigdata-result-*
    rm -rf "$clientStore/nix/store/.links"
done

finish
