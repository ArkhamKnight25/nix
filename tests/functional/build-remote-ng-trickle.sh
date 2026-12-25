#!/usr/bin/env bash

# A connection that passes on one byte at a time, in both directions and through
# all phases, gives the same result as any other: inputs, log and outputs.

source common.sh
source build-remote-ng-common.sh

# `dd` reads and writes every byte by itself.
makeMachine trickles <<'SH'
dd bs=1 2> /dev/null | nix-daemon "$@" | dd bs=1 2> /dev/null
SH

# More than fits into a pipe, so that the client also has to wait when it writes.
seq 30000 > "$TEST_ROOT/data"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
rec {
  drv = mkDerivation {
    name = "remote-ng-trickle";
    outputs = [ "out" "lib" ];
    data = ./data;
    buildCommand = ''
      echo '@nix { "action": "setPhase", "phase": "slowPhase" }' >&$NIX_LOG_FD
      i=0
      while [ $i -lt 200 ]; do
        echo "line $i"
        i=$((i + 1))
      done
      mkdir $out $lib
      cp $data $lib/data
      echo $lib > $out/ref
    '';
  };
  all = drv.all;
}
NIX

runClient 0 -A all --builders "ssh-ng://localhost?remote-program=trickles - - 1 1"
checkOutputs 2
[[ $(grep -c "building '.*-remote-ng-trickle.drv' on 'ssh-ng://localhost?remote-program=trickles'" "$log") -eq 1 ]]
grepQuiet "^line 199$" "$log"
noHelper

out=$(sed -n 1p "$outPaths")
lib=$(sed -n 2p "$outPaths")
[[ $(nix store cat --store "$store" "$out/ref") == "$lib" ]]
nix store cat --store "$store" "$lib/data" | cmp "$TEST_ROOT/data" -
[[ $(nix-store --store "$store" --query --references "$out") == "$lib" ]]

nix log --store "$store" "$(nix-instantiate "$TEST_ROOT/test.nix" -A drv --store "$store")" > "$TEST_ROOT/build-log"
{
    echo '@nix {"action":"setPhase","phase":"slowPhase"}'
    seq 0 199 | sed 's/^/line /'
} | diff - "$TEST_ROOT/build-log"

waitUntil gone "$sync/pids-trickles"
