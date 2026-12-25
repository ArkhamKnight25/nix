#!/usr/bin/env bash

# Builds on an `ssh://` machine run at the same time. A helper that has taken a
# build belongs to it, so each of them needs one.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "hook-concurrent-${k}";
  buildCommand = ''
    ${meet 3}
    echo ${k} > $out
  '';
}) [ "a" "b" "c" ]
NIX

runClient 0 --builders "ssh://localhost - - 3 1"
checkOutputs 3
[[ $(grep -c "building '.*-hook-concurrent-[abc].drv' on 'ssh://localhost'" "$log") -eq 3 ]]
[[ $(grep -c "starting build hook '" "$log") -eq 3 ]]
[[ $(grep -c "hook reply is 'accept'" "$log") -eq 3 ]]
