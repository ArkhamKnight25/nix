#!/usr/bin/env bash

# 24 builds of one client run on one machine at the same time.

source common.sh
source build-remote-ng-common.sh

# No build ends before all of them have started.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
builtins.genList (k: mkDerivation {
  name = "remote-ng-many-${toString k}";
  buildCommand = ''
    ${meet 24}
    echo ${toString k} > $out
  '';
}) 24
NIX

runClient 0 --builders "ssh-ng://localhost - - 24 1"
checkOutputs 24
[[ $(sort -u "$outPaths" | wc -l) -eq 24 ]]
[[ $(grep -c "building '.*-remote-ng-many-.*.drv' on 'ssh-ng://localhost'" "$log") -eq 24 ]]
noHelper
