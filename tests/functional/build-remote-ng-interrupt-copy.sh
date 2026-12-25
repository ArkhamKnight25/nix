#!/usr/bin/env bash

# Ctrl-C while one build uploads, one waits for the upload lock, and one
# downloads its output.

source common.sh
source build-remote-ng-common.sh

# They stop after some of the 4 MB, until the test lets them go on.
# `dd` passes on every byte at once, while `head` would keep the greeting.
makeMachine stops-upload "system-features = upload" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
{ dd bs=1 count=300000 2> /dev/null; touch "$sync/uploading"; waitFor release; } | nix-daemon "$@"
SH
makeMachine stops-download "system-features = download" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
nix-daemon "$@" | { dd bs=1 count=300000 2> /dev/null; touch "$sync/downloading"; waitFor release; }
SH

head -c 4000000 /dev/urandom > "$TEST_ROOT/big"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  upload = k: mkDerivation {
    name = "remote-ng-interrupt-upload-${k}";
    requiredSystemFeatures = [ "upload" ];
    big = ./big;
    buildCommand = "cp $big $out";
  };
in
[
  (upload "a")
  (upload "b")
  (mkDerivation {
    name = "remote-ng-interrupt-download";
    requiredSystemFeatures = [ "download" ];
    buildCommand = "head -c 4000000 /dev/urandom > $out";
  })
]
NIX

machines="ssh-ng://localhost?remote-program=stops-upload - - 2 1 upload upload ; ssh-ng://localhost?remote-program=stops-download - - 1 1 download download"
startClient --builders "$machines"
waitUntil marked 1 uploading
waitUntil marked 1 downloading
waitUntil logged 2 "waiting for the upload lock to 'ssh-ng://localhost?remote-program=stops-upload'"
[[ $(grep -c "copying dependencies to 'ssh-ng://localhost?remote-program=stops-upload'" "$log") -eq 1 ]]
interruptClient
noHelper
waitUntil gone "$sync/pids-stops-upload"
waitUntil gone "$sync/pids-stops-download"

# No lock is in the way, and nothing that came only in part is used.
touch "$sync/release"
runClient 0 --builders "$machines"
checkOutputs 3
while read -r outPath; do
    nix store cat --store "$store" "$outPath" > "$TEST_ROOT/output"
    case $outPath in
        *-upload-?) cmp "$TEST_ROOT/big" "$TEST_ROOT/output" ;;
        *-download) [[ $(wc -c < "$TEST_ROOT/output") -eq 4000000 ]] ;;
    esac
done < "$outPaths"
