#!/usr/bin/env bash

# A build that has waited for its turn to look for a machine must know whether a
# local build can start now, not whether one could when it began to wait. This
# goes for machines that the client logs in to itself, and for the build hook.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
{
  holder = mkDerivation {
    name = "postpone-queued-holder";
    buildCommand = ''
      echo > ${sync}/holding
      ${waitFor "${sync}/release"}
      echo > $out
    '';
  };
  waiting = map (k: mkDerivation {
    name = "postpone-queued-${tag}-${k}";
    buildCommand = ''
      echo > ${sync}/running-${tag}-${k}
      ${waitFor "${sync}/release-${tag}"}
      echo ${k} > $out
    '';
  }) [ "a" "b" "c" ];
}
NIX

# Another client's build has the machine's only slot until the end. Both clients
# use the state directory of the test, where the locks of the slots are, but not
# the same store, since the machine builds in the second one's.
store="file://$TEST_ROOT/cache?compression=none"
startClient --argstr tag "" -A holder --builders "ssh-ng://localhost - - 1 1"
waitUntil marked 1 holding
holder=$client
holderLog=$log

# Only the hook that comes with Nix may be skipped.
cat > "$bin/wrapper" <<'SH'
#!/bin/sh
exec nix __build-remote "$@"
SH
chmod +x "$bin/wrapper"

store=${NIX_REMOTE:-local}
for tag in self hook; do
    args=(--argstr tag "$tag" -A waiting -j1 --builders "ssh-ng://localhost - - 1 1")
    if [[ $tag == hook ]]; then
        args+=(--option build-hook "$bin/wrapper")
    fi
    # There is one local slot for the three of them.
    startClient "${args[@]}"
    waitUntil logged 2 "waiting for a machine to build '.*-postpone-queued-$tag-.*.drv'"
    waitUntil marked 1 "running-$tag-"
    if [[ $tag == hook ]]; then
        [[ $(grep -c "hook reply is 'decline'" "$log") -eq 1 ]]
    else
        noHelper
    fi
    notMarked 2 "running-$tag-"

    touch "$sync/release-$tag"
    finishClient 0
    checkOutputs 3
    grepQuietInverse "building '.*' on '" "$log"
done

client=$holder
log=$holderLog
touch "$sync/release"
finishClient 0
