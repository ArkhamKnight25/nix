#!/usr/bin/env bash

# A machine that speaks a protocol before 1.32 still gets its builds, but through
# the helper.

source common.sh
source build-remote-ng-common.sh

# Both sides start with a magic number and their version, in eight bytes each,
# and then use the lower version. Tells each of them that the other has 1.31.
makeMachine old <<'SH'
downgrade() {
    dd bs=1 count=8 2> /dev/null
    dd bs=1 count=8 > /dev/null 2>&1
    printf '\037\001\0\0\0\0\0\0'
    exec cat
}
downgrade | nix-daemon "$@" | downgrade
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  a = mkDerivation {
    name = "remote-ng-old-protocol-a";
    outputs = [ "out" "lib" ];
    buildCommand = "echo lib > $lib; echo $lib > $out";
  };
in
mkDerivation {
  name = "remote-ng-old-protocol-b";
  inherit a;
  buildCommand = "read -r lib < $a; cat $lib > $out; echo b >> $out";
}
NIX

runClient 0 --builders "ssh-ng://localhost?remote-program=old - - 1 1"
checkOutputs 1
[[ $(nix store cat --store "$store" "$(< "$outPaths")") == $'lib\nb' ]]
grepQuiet "starting build hook" "$log"
[[ $(grep -c "hook reply is 'accept'" "$log") -eq 2 ]]
[[ $(grep -c "building '.*' on 'ssh-ng://localhost?remote-program=old'" "$log") -eq 2 ]]
# That it is old does not mean that it is down.
grepQuietInverse "cannot build on '" "$log"
