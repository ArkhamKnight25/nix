#!/usr/bin/env bash

# Builds for a system that only one machine has wait while that one is busy. They
# must not fail because the client itself cannot do them.

source common.sh
source build-remote-ng-common.sh

# A store that could build, if it were for the client's own system.
store="$TEST_ROOT/client"

makeMachine foreign "extra-platforms = foreign-system" <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ system }:
with import ./lib.nix;
map (k: mkDerivation {
  name = "remote-ng-${system}-${k}";
  inherit system;
  buildCommand = ''
    echo > ${sync}/started-${k}
    ${waitFor "${sync}/release"}
    echo ${k} > $out
  '';
}) [ "a" "b" "c" ]
NIX

machines="ssh-ng://localhost?remote-program=foreign foreign-system - 1 1 ; ssh-ng://localhost - - 4 1"
startClient --argstr system foreign-system -j4 --builders "$machines"
waitUntil marked 1 started-
waitUntil logged 2 "waiting for a machine to build '.*-remote-ng-foreign-system-.*.drv'"
# They have been told to wait again and again meanwhile.
waitUntil logged 6 "building derivation '.*-remote-ng-foreign-system-.*.drv': wait for a while"
notMarked 2 started-
grepQuietInverse "platform mismatch" "$log"

touch "$sync/release"
finishClient 0
checkOutputs 3
[[ $(grep -c "building '.*' on 'ssh-ng://localhost?remote-program=foreign'" "$log") -eq 3 ]]
noHelper

# No machine has this one, which the client must explain at once.
runClient 100 --argstr system other-system -j4 --builders "$machines"
grepQuiet "Failed to find a machine for remote build" "$log"
grepQuiet "required (system, features): (other-system, \[\])" "$log"
grepQuiet "platform mismatch" "$log"
grepQuietInverse "waiting for a machine to build" "$log"
