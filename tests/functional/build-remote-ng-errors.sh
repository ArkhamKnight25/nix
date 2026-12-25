#!/usr/bin/env bash

# If a build can run nowhere, the client says why and does not hang.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  simple = map (k: mkDerivation {
    name = "remote-ng-errors-${k}";
    buildCommand = "echo ${k} > $out";
  }) [ "a" "b" "c" ];

  foreign = mkDerivation {
    name = "remote-ng-errors-foreign";
    system = "foreign-system";
    buildCommand = "echo > $out";
  };
}
NIX

down="ssh-ng://localhost?remote-program=no-such-program"

# The only machine is down, and the client's store cannot build.
runClient 100 -A simple --builders "$down - - 1 1"
[[ $(grep -c "cannot build on '$down'" "$log") -eq 1 ]]
grepQuiet "Unable to build with a primary store that isn't a local store" "$log"
grepQuietInverse "building '.*' on '" "$log"
noHelper

# The machine list has a mistake.
runClient 1 -A simple --builders "ssh-ng://localhost - - notanumber 1"
grepQuiet "bad machine specification: failed to convert column #3 in a row" "$log"
noHelper

# So it has if a local build is possible, which must not hide it.
store="$TEST_ROOT/client"
runClient 1 -A simple -j2 --builders "ssh-ng://localhost - - notanumber 1"
grepQuiet "bad machine specification: failed to convert column #3 in a row" "$log"

# Local builds are off, and there is no machine at all, or it is down.
runClient 100 -A simple --max-jobs 0 --builders ""
grepQuiet "local builds are disabled" "$log"
runClient 100 -A simple --max-jobs 0 --builders "$down - - 1 1"
grepQuiet "local builds are disabled" "$log"
grepQuiet "cannot build on '$down'" "$log"
noHelper

# The only machine for a foreign system is down.
runClient 100 -A foreign -j2 --builders "$down foreign-system - 1 1"
grepQuiet "cannot build on '$down'" "$log"
grepQuiet "platform mismatch" "$log"
noHelper
