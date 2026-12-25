#!/usr/bin/env bash

# `ssh-ng://` and `ssh://` machines in one list build at the same time. Only the
# latter need helpers.

source common.sh
source build-remote-ng-common.sh

# Without a feature, a build may run on either kind of machine.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  mk = kind: k: mkDerivation {
    name = "remote-ng-mixed-${kind}-${toString k}";
    requiredSystemFeatures = if kind == "any" then [ ] else [ kind ];
    buildCommand = ''
      ${meet 6}
      echo ${kind} ${toString k} > $out
    '';
  };
in
[ (mk "ng" 1) (mk "ng" 2) (mk "legacy" 1) (mk "legacy" 2) (mk "any" 1) (mk "any" 2) ]
NIX

makeMachine ng "system-features = ng" <<'SH'
exec nix-daemon "$@"
SH
makeMachine legacy "system-features = legacy" <<'SH'
exec nix-store "$@"
SH

# Each machine has room for its own two builds and for both of the others.
runClient 0 --builders "ssh-ng://localhost?remote-program=ng - - 4 1 ng ; ssh://localhost?remote-program=legacy - - 4 1 legacy"
checkOutputs 6
[[ $(grep -c "building '.*-ng-[12].drv' on 'ssh-ng://localhost?remote-program=ng'" "$log") -eq 2 ]]
[[ $(grep -c "building '.*-legacy-[12].drv' on 'ssh://localhost?remote-program=legacy'" "$log") -eq 2 ]]
[[ $(grep -c "building '.*' on 'ssh" "$log") -eq 6 ]]
accepted=$(grep -c "hook reply is 'accept'" "$log")
[[ $accepted -ge 2 && $accepted -le 4 ]] || fail "helpers did $accepted builds"
