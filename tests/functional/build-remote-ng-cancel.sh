#!/usr/bin/env bash

# Without `--keep-going`, a build that fails stops all others, whatever they are
# doing: logging in, waiting for a slot or the upload lock, uploading, building,
# downloading, or building with a helper.

source common.sh
source build-remote-ng-common.sh

makeMachine login "system-features = login" <<'SH'
if [ ! -e "$sync/release" ]; then
    touch "$sync/at-login"
    exec sleep 300
fi
exec nix-daemon "$@"
SH
makeMachine upload "system-features = upload" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
{ dd bs=1 count=300000 2> /dev/null; touch "$sync/at-upload"; waitFor release; } | nix-daemon "$@"
SH
makeMachine build "system-features = build" <<'SH'
exec nix-daemon "$@"
SH
makeMachine download "system-features = download" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
nix-daemon "$@" | { dd bs=1 count=300000 2> /dev/null; touch "$sync/at-download"; waitFor release; }
SH
makeMachine helper "system-features = helper" <<'SH'
exec nix-store "$@"
SH

head -c 4000000 /dev/urandom > "$TEST_ROOT/big"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  victim = feature: k: buildCommand: mkDerivation {
    name = "remote-ng-cancel-victim-${feature}-${toString k}";
    requiredSystemFeatures = [ feature ];
    big = if feature == "upload" then ./big else "";
    inherit buildCommand;
  };
  waits = feature: ''
    echo $$ > ${sync}/at-${feature}
    ${waitFor "${sync}/release"}
    echo > $out
  '';
in
{
  victims = [
    (victim "login" 1 "echo > $out")
    (victim "upload" 1 "echo > $out")
    (victim "upload" 2 "echo > $out")
    # The machine has one slot, so one of these waits for it.
    (victim "build" 1 (waits "build"))
    (victim "build" 2 (waits "build"))
    (victim "download" 1 "head -c 4000000 /dev/urandom > $out")
    (victim "helper" 1 (waits "helper"))
  ];
  fails = mkDerivation {
    name = "remote-ng-cancel-fails";
    buildCommand = ''
      ${waitFor "${sync}/go"}
      exit 3
    '';
  };
}
NIX

machines="ssh-ng://localhost - - 1 1 ; ssh://localhost?remote-program=helper - - 1 1 helper helper"
for feature in login build download; do
    machines+=" ; ssh-ng://localhost?remote-program=$feature - - 1 1 $feature $feature"
done
machines+=" ; ssh-ng://localhost?remote-program=upload - - 2 1 upload upload"

# `nix-build` looks for lists only where it is told to.
startClient -A victims -A fails --builders "$machines"
for feature in login upload build download helper; do
    waitUntil marked 1 "at-$feature"
done
waitUntil logged 1 "waiting for a machine to build '.*-victim-build-[12].drv'"
waitUntil logged 2 "waiting for the upload lock to 'ssh-ng://localhost?remote-program=upload'"
waitUntil logged 1 "building '.*-remote-ng-cancel-fails.drv' on 'ssh-ng://localhost'"

# Nobody else can go on, so the client must end because of the failure.
touch "$sync/go"
waitUntil clientStopped
finishClient 1
grepQuiet "builder failed with exit code 3" "$log"
grepQuiet "Cannot build '.*-remote-ng-cancel-fails.drv'" "$log"
grepQuietInverse "Cannot build '.*-victim-" "$log"
grepQuietInverse "cannot build on '" "$log"
grepQuietInverse "building derivation '.*-victim-.*': done" "$log"
[[ ! -e $sync/release ]]
for feature in login upload build download; do
    waitUntil gone "$sync/pids-$feature"
done
if [[ $(uname) == Linux ]]; then
    waitUntil gone "$sync/at-build"
fi

# None of them has left a lock behind.
touch "$sync/release"
runClient 0 -A victims --builders "$machines"
checkOutputs 7
