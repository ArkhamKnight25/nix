#!/usr/bin/env bash

# Ctrl-C while waiting for a slot that another client has. That one is not
# disturbed, and nothing is left behind.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  holds = mkDerivation {
    name = "remote-ng-interrupt-slot-holds";
    buildCommand = ''
      echo > ${sync}/holding
      ${waitFor "${sync}/release"}
      echo held > $out
    '';
  };
  waits = map (k: mkDerivation {
    name = "remote-ng-interrupt-slot-waits-${k}";
    buildCommand = "echo > ${sync}/ran-${k}; echo ${k} > $out";
  }) [ "a" "b" ];
}
NIX

startClient -A holds --builders "ssh-ng://localhost - - 1 1"
waitUntil marked 1 holding
holder=$client
holderLog=$log

startClient -A waits --builders "ssh-ng://localhost - - 1 1"
waitUntil logged 1 "waiting for a machine to build '.*-waits-a.drv'"
waitUntil logged 1 "waiting for a machine to build '.*-waits-b.drv'"
interruptClient
grepQuietInverse "connecting to" "$log"
noHelper
notMarked 1 ran-

kill -0 "$holder"
touch "$sync/release"
client=$holder
log=$holderLog
finishClient 0

runClient 0 -A waits --builders "ssh-ng://localhost - - 1 1"
checkOutputs 2
marked 2 ran-
