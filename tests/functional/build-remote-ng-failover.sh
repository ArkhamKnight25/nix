#!/usr/bin/env bash

# A machine that is down is passed over, although it looks like the better one.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  mk = name: args: mkDerivation ({
    name = "remote-ng-failover-${name}";
    buildCommand = "echo ${name} > $out";
  } // args);
in
{
  chain = mk "c" { previous = mk "b" { previous = mk "a" { }; }; };
  many = builtins.genList (k: mk (toString k) { }) 10;
  fails = mk "fails" { buildCommand = "exit 3"; };
}
NIX

down="ssh-ng://localhost?remote-program=no-such-program"
machines="$down - - 4 2 ; ssh-ng://localhost - - 2 1"

runClient 0 -A chain --builders "$machines"
checkOutputs 1
grepQuiet "cannot build on '$down'" "$log"
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 3 ]]
noHelper

runClient 0 -A many --builders "$machines"
checkOutputs 10
grepQuiet "cannot build on '$down'" "$log"
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 10 ]]
noHelper

# The error names the machine that ran the build.
runClient 1 -A fails --builders "$machines"
grepQuiet "cannot build on '$down'" "$log"
grepQuiet "build of '.*-remote-ng-failover-fails.drv' on 'ssh-ng://localhost' failed" "$log"
noHelper
