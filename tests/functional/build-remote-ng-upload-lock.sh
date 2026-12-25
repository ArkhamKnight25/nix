#!/usr/bin/env bash

# If another process has the upload lock of a machine, a build waits for it but
# does not hold up others.

source common.sh
source build-remote-ng-common.sh

[[ $(type -p flock) ]] || skipTest "flock not installed"

for machine in one two; do
    makeMachine "$machine" "system-features = $machine" <<'SH'
exec nix-daemon "$@"
SH
done

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  one = k: mkDerivation {
    name = "remote-ng-upload-lock-one-${k}";
    requiredSystemFeatures = [ "one" ];
    buildCommand = "echo > ${sync}/built-one-${k}; echo ${k} > $out";
  };
  two = previous: k: mkDerivation {
    name = "remote-ng-upload-lock-two-${k}";
    requiredSystemFeatures = [ "two" ];
    inherit previous;
    buildCommand = "echo > ${sync}/built-two-${k}; echo ${k} > $out";
  };
in
[ (one "a") (one "b") (two (two "" "a") "b") ]
NIX

currentLoad="$store/nix/var/nix/current-load"
mkdir -p "$currentLoad"
exec {lock}> "$currentLoad/ssh-ng:__localhost?remote-program=one.upload-lock"
flock -x "$lock"

startClient --builders "ssh-ng://localhost?remote-program=one - - 2 1 one one ; ssh-ng://localhost?remote-program=two - - 1 1 two two"
waitUntil logged 2 "waiting for the upload lock to 'ssh-ng://localhost?remote-program=one'"
waitUntil marked 1 built-two-b
waitUntil logged 1 "building derivation '.*-remote-ng-upload-lock-two-b.drv': done"
# Without the lock, they would have been done long ago.
grepQuietInverse "copying dependencies to 'ssh-ng://localhost?remote-program=one'" "$log"
notMarked 1 built-one-

flock -u "$lock"
finishClient 0
checkOutputs 3
marked 2 built-one-
grepQuietInverse "somebody is hogging the upload lock" "$log"
noHelper
