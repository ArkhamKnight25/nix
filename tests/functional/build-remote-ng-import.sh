#!/usr/bin/env bash

# What an expression imports from a derivation is built on a machine during the
# evaluation, by a worker of its own. The build that was asked for comes after
# it, in the same process.

source common.sh
source build-remote-ng-common.sh

makeMachine machine <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  generated = k: mkDerivation {
    name = "remote-ng-import-generated-${k}";
    buildCommand = ''
      echo > ${sync}/generated-${k}
      echo "\"${k} was imported\"" > $out
    '';
  };
  imported = map (k: import (generated k)) [ "a" "b" ];
in
map (k: mkDerivation {
  name = "remote-ng-import-${k}";
  text = imported;
  buildCommand = ''
    ${meet 2}
    echo $text > $out
  '';
}) [ "c" "d" ]
NIX

runClient 0 --builders "ssh-ng://localhost?remote-program=machine - - 2 1"
checkOutputs 2
while read -r outPath; do
    [[ $(nix store cat --store "$store" "$outPath") == "a was imported b was imported" ]]
done < "$outPaths"
marked 2 generated-
[[ $(grep -c "building '.*-remote-ng-import-generated-[ab].drv' on 'ssh-ng://localhost" "$log") -eq 2 ]]
[[ $(grep -c "building '.*-remote-ng-import-[cd].drv' on 'ssh-ng://localhost" "$log") -eq 2 ]]
noHelper
waitUntil gone "$sync/pids-machine"
