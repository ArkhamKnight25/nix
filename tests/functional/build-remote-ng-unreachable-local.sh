#!/usr/bin/env bash

# If all machines are down, everything is built locally, and each machine is
# tried only once.

source common.sh
source build-remote-ng-common.sh

store=${NIX_REMOTE:-local}

makeMachine hangs-up <<'SH'
exit 1
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
let
  step = k: previous: mkDerivation {
    name = "remote-ng-unreachable-local-${tag}-${toString k}";
    inherit previous;
    buildCommand = "echo local > $out";
  };
in
map (k: step k (step (k + 10) "")) [ 1 2 3 4 ]
NIX

for option in "" --fallback; do
    # shellcheck disable=SC2086
    runClient 0 $option -j2 --argstr tag "with$option" \
        --builders "ssh-ng://localhost?remote-program=no-such-program - - 1 1 ; ssh-ng://localhost?remote-program=hangs-up - - 1 1"
    checkOutputs 4
    while read -r outPath; do
        [[ $(< "$outPath") == local ]]
    done < "$outPaths"
    [[ $(grep -c "cannot build on 'ssh-ng://localhost?remote-program=no-such-program'" "$log") -eq 1 ]]
    [[ $(grep -c "cannot build on 'ssh-ng://localhost?remote-program=hangs-up'" "$log") -eq 1 ]]
    grepQuietInverse "building '.*' on '" "$log"
    noHelper
done
