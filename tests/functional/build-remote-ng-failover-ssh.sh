#!/usr/bin/env bash

# If the `ssh-ng://` machine is down, an `ssh://` one takes over, for which the
# helper is started. It still applies the log limit.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  simple = mkDerivation {
    name = "remote-ng-failover-ssh";
    buildCommand = "echo simple > $out";
  };
  noisy = mkDerivation {
    name = "remote-ng-failover-ssh-noisy";
    buildCommand = ''
      for i in $(seq 200); do echo noisy noisy noisy noisy noisy noisy; done
      echo > $out
    '';
  };
}
NIX

down="ssh-ng://localhost?remote-program=no-such-program"

runClient 0 -A simple --builders "$down - - 1 2 ; ssh://localhost - - 1 1"
checkOutputs 1
grepQuiet "cannot build on '$down'" "$log"
grepQuiet "starting build hook" "$log"
grepQuiet "hook reply is 'accept'" "$log"
[[ $(grep -c "building '.*' on 'ssh://localhost'" "$log") -eq 1 ]]
grepQuietInverse "building '.*' on 'ssh-ng://" "$log"

runClient 1 -A noisy --max-build-log-size 100 --builders "ssh://localhost - - 1 1"
grepQuiet "killed after writing more than 100 bytes of log output" "$log"
