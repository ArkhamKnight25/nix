#!/usr/bin/env bash

# While one build floods the client with output, builds on the same machine and
# on another one start and finish. The flood ends only when they are done.

source common.sh
source build-remote-ng-common.sh

for machine in one two; do
    makeMachine "$machine" "system-features = $machine" <<'SH'
exec nix-daemon "$@"
SH
done

# A second quiet build needs the first one, so the client has to see the end of
# that and to log in again, all during the flood.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  quiet = machine: k: previous: mkDerivation {
    name = "remote-ng-flood-quiet-${machine}-${k}";
    requiredSystemFeatures = [ machine ];
    inherit previous;
    buildCommand = ''
      ${waitFor "${sync}/flooding"}
      echo > ${sync}/quiet-${machine}-${k}
      echo ${k} > $out
    '';
  };
in
[
  (mkDerivation {
    name = "remote-ng-flood";
    requiredSystemFeatures = [ "one" ];
    buildCommand = ''
      i=0
      while [ $i -lt 10000000 ]; do
        echo "line $i of the flood"
        i=$((i + 1))
        if [ $i -eq 2000 ]; then echo > ${sync}/flooding; fi
        if [ -e ${sync}/quiet-one-b ] && [ -e ${sync}/quiet-two-b ]; then break; fi
      done
      echo $i > $out
    '';
  })
  (quiet "one" "b" (quiet "one" "a" ""))
  (quiet "two" "b" (quiet "two" "a" ""))
]
NIX

runClient 0 --builders "ssh-ng://localhost?remote-program=one - - 2 1 one one ; ssh-ng://localhost?remote-program=two - - 1 1 two two"
checkOutputs 3
[[ $(grep -c "building '.*-remote-ng-flood-quiet-.*.drv' on 'ssh-ng://localhost" "$log") -eq 4 ]]
noHelper

lines=$(nix store cat --store "$store" "$(sed -n 1p "$outPaths")")
[[ $lines -ge 2000 && $lines -lt 10000000 ]] || fail "the flood ended by itself, after $lines lines"
# All of it has been shown.
grepQuiet "^line $((lines - 1)) of the flood$" "$log"
