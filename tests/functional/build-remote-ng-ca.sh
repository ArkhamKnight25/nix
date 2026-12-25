#!/usr/bin/env bash

# Floating content-addressed outputs come back from a machine under the paths
# that it has chosen, and are good for early cutoff.

source common.sh
source build-remote-ng-common.sh

enableFeatures "ca-derivations"
restartDaemon
trap cleanUp EXIT

store="$TEST_ROOT/client"

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ salt }:
with import ./lib.nix;
let
  mk = args: mkDerivation ({
    __contentAddressed = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
  } // args);
  # The salt changes the derivation but not its outputs.
  first = mk {
    name = "remote-ng-ca-first";
    outputs = [ "out" "lib" ];
    inherit salt;
    buildCommand = ''
      echo ran >> ${sync}/first-ran
      echo lib > $lib
      mkdir $out
      echo $lib $out > $out/refs
    '';
  };
  second = mk {
    name = "remote-ng-ca-second";
    inherit first;
    buildCommand = ''
      echo ran >> ${sync}/second-ran
      read -r lib self < $first/refs
      cat $lib > $out
      [ -e $self/refs ]
      echo second >> $out
    '';
  };
in
mkDerivation {
  name = "remote-ng-ca-third";
  inherit second;
  buildCommand = "cat $second > $out; echo third >> $out";
}
NIX

runClient 0 --argstr salt one --builders "ssh-ng://localhost - - 1 1 ca-derivations"
checkOutputs 1
[[ $(nix store cat --store "$store" "$(< "$outPaths")") == $'lib\nsecond\nthird' ]]
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 3 ]]
noHelper
[[ $(wc -l < "$sync/first-ran") -eq 1 ]]
[[ $(wc -l < "$sync/second-ran") -eq 1 ]]

runClient 0 --argstr salt two --builders "ssh-ng://localhost - - 1 1 ca-derivations"
checkOutputs 1
[[ $(wc -l < "$sync/first-ran") -eq 2 ]]
[[ $(wc -l < "$sync/second-ran") -eq 1 ]]
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 1 ]]
noHelper
