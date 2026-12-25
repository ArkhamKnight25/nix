#!/usr/bin/env bash

# A login that takes forever keeps up only the build that needs it.

source common.sh
source build-remote-ng-common.sh

makeMachine slow-login "system-features = slow" <<'SH'
touch "$sync/login"
waitFor release
exec nix-daemon "$@"
SH

# A chain on the other machine, as each step needs the worker again.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  slow = mkDerivation {
    name = "remote-ng-slow-login";
    requiredSystemFeatures = [ "slow" ];
    buildCommand = "echo slow > $out";
  };
  chain = k: mkDerivation {
    name = "remote-ng-slow-login-other-${toString k}";
    previous = if k == 0 then "" else chain (k - 1);
    # So that it cannot be done before the login has begun.
    buildCommand = ''
      ${waitFor "${sync}/login"}
      echo ${toString k} > $out
    '';
  };
in
[ slow (chain 3) ]
NIX

startClient --builders "ssh-ng://localhost?remote-program=slow-login - - 1 1 slow slow ; ssh-ng://localhost - - 1 1"
waitUntil logged 1 "building derivation '.*-remote-ng-slow-login-other-3.drv': done"
[[ -e $sync/login ]]
grepQuietInverse "building '.*' on 'ssh-ng://localhost?remote-program=slow-login'" "$log"

touch "$sync/release"
finishClient 0
checkOutputs 2
grepQuiet "building '.*-remote-ng-slow-login.drv' on 'ssh-ng://localhost?remote-program=slow-login'" "$log"
noHelper
