#!/usr/bin/env bash

# A client that is killed while its builds log in, upload, build and download
# cannot clean up. The next client still gets all of them built, with the right
# contents.

source common.sh
source build-remote-ng-common.sh

# They hold a build in its phase until the test lets them go on. `dd` passes on
# every byte at once, while `head` would keep the greeting.
makeMachine login "system-features = login" <<'SH'
if [ ! -e "$sync/release" ]; then
    touch "$sync/at-login"
    waitFor release
fi
exec nix-daemon "$@"
SH
makeMachine upload "system-features = upload" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
{ dd bs=1 count=100000 2> /dev/null; touch "$sync/at-upload"; waitFor release; } | nix-daemon "$@"
SH
# If a daemon of the first client is still there, the next one waits for its lock.
makeMachine build "system-features = build
build-poll-interval = 1" <<'SH'
exec nix-daemon "$@"
SH
makeMachine download "system-features = download" <<'SH'
if [ -e "$sync/release" ]; then exec nix-daemon "$@"; fi
nix-daemon "$@" | { dd bs=1 count=100000 2> /dev/null; touch "$sync/at-download"; waitFor release; }
SH

head -c 1000000 /dev/urandom > "$TEST_ROOT/big"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  victim = feature: args: mkDerivation ({
    name = "remote-ng-killed-${feature}";
    requiredSystemFeatures = [ feature ];
  } // args);
in
[
  (victim "login" { buildCommand = "echo login > $out"; })
  (victim "upload" { big = ./big; buildCommand = "cp $big $out"; })
  (victim "build" {
    buildCommand = ''
      echo > ${sync}/at-build
      ${waitFor "${sync}/release"}
      echo build > $out
    '';
  })
  (victim "download" { buildCommand = "head -c 1000000 /dev/urandom > $out"; })
]
NIX

machines=
for feature in login upload build download; do
    machines+="ssh-ng://localhost?remote-program=$feature - - 1 1 $feature $feature ; "
done

startClient --builders "$machines"
for feature in login upload build download; do
    waitUntil marked 1 "at-$feature"
done
noHelper

# Not a signal that it could handle.
kill -KILL -- "-$client"
finishClient 137
[[ ! -s $outPaths ]]

# Without their client, the machines end as soon as they may go on.
touch "$sync/release"
for feature in login upload build download; do
    waitUntil gone "$sync/pids-$feature"
done

# No lock of the first client is in the way, and nothing that came in part is used.
runClient 0 --builders "$machines"
checkOutputs 4
noHelper
while read -r outPath; do
    nix store cat --store "$store" "$outPath" > "$TEST_ROOT/output"
    case $outPath in
        *-login) [[ $(< "$TEST_ROOT/output") == login ]] ;;
        *-upload) cmp "$TEST_ROOT/big" "$TEST_ROOT/output" ;;
        *-build) [[ $(< "$TEST_ROOT/output") == build ]] ;;
        *-download) [[ $(wc -c < "$TEST_ROOT/output") -eq 1000000 ]] ;;
    esac
done < "$outPaths"
nix-store --store "$store" --verify --check-contents
