#!/usr/bin/env bash

# Two clients want the same derivation at the same time, and use the same
# machine. It is built once, both get it, and the client that has to wait for it
# does its other build meanwhile.

source common.sh
source build-remote-ng-common.sh

# Looks every second whether the lock of another build is free.
makeMachine machine "build-poll-interval = 1" <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
rec {
  shared = mkDerivation {
    name = "remote-ng-same-derivation-shared-${tag}";
    buildCommand = ''
      echo >> ${sync}/ran-${tag}
      ${waitFor "${sync}/release-${tag}"}
      echo shared > $out
    '';
  };
  both = [
    shared
    (mkDerivation {
      name = "remote-ng-same-derivation-own-${tag}";
      buildCommand = "echo own > $out";
    })
  ];
}
NIX

machines="ssh-ng://localhost?remote-program=machine - - 3 1"
firstStore=$store

# With the same store, the second client waits for the lock of the output there.
# With a store of its own, it asks the machine, which makes it wait.
for tag in same other; do
    secondStore=$firstStore
    [[ $tag == same ]] || secondStore="$TEST_ROOT/other-client"

    store=$firstStore
    outPaths="$TEST_ROOT/out-paths-$tag-first"
    startClient --argstr tag "$tag" -A shared --builders "$machines"
    first=$client
    firstLog=$log
    waitUntil marked 1 "ran-$tag"

    store=$secondStore
    outPaths="$TEST_ROOT/out-paths-$tag-second"
    startClient --argstr tag "$tag" -A both --builders "$machines"
    waitUntil logged 1 "building derivation '.*-remote-ng-same-derivation-own-$tag.drv': done"
    if [[ $tag == same ]]; then
        waitUntil logged 1 "waiting for lock on"
    else
        waitUntil logged 1 "building '.*-remote-ng-same-derivation-shared-$tag.drv' on 'ssh-ng://localhost"
    fi
    kill -0 "$client"
    [[ ! -e $sync/release-$tag ]]

    touch "$sync/release-$tag"
    finishClient 0
    checkOutputs 2
    noHelper
    while read -r outPath; do
        content=$(nix store cat --store "$store" "$outPath")
        case $outPath in
            *-shared-"$tag") [[ $content == shared ]] ;;
            *-own-"$tag") [[ $content == own ]] ;;
        esac
    done < "$outPaths"
    if [[ $tag == same ]]; then
        grepQuietInverse "building '.*-remote-ng-same-derivation-shared-$tag.drv' on '" "$log"
    fi

    client=$first
    log=$firstLog
    store=$firstStore
    outPaths="$TEST_ROOT/out-paths-$tag-first"
    finishClient 0
    checkOutputs 1
    noHelper

    # Nobody has built it a second time.
    [[ $(wc -l < "$sync/ran-$tag") -eq 1 ]]
done
