#!/usr/bin/env bash

# Eight logins may be under way at once, not fewer and not more, and the others
# get their turn afterwards.

source common.sh
source build-remote-ng-common.sh

makeMachine slow-login <<'SH'
touch "$sync/login-$$"
waitFor release
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
builtins.genList (k: mkDerivation {
  name = "remote-ng-login-limit-${toString k}";
  buildCommand = "echo ${toString k} > $out";
}) 12
NIX

startClient --builders "ssh-ng://localhost?remote-program=slow-login - - 12 1"
waitUntil marked 8 login-
# Time for a ninth one to come, if it could.
sleep 3
notMarked 9 login- || fail "more than eight logins at once"

touch "$sync/release"
finishClient 0
checkOutputs 12
marked 12 login-
noHelper

# Each machine has its own limit, so one with slow logins does not keep others
# waiting.
rm "$sync"/*
for machine in slow-login-1 slow-login-2; do
    makeMachine "$machine" <<'SH'
touch "$sync/login-$$"
waitFor release
exec nix-daemon "$@"
SH
done

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
builtins.genList (k: mkDerivation {
  name = "remote-ng-login-limit-two-${toString k}";
  buildCommand = "echo ${toString k} > $out";
}) 24
NIX

startClient --builders "ssh-ng://localhost?remote-program=slow-login-1 - - 12 1 ; ssh-ng://localhost?remote-program=slow-login-2 - - 12 1"
waitUntil marked 16 login-
sleep 3
notMarked 17 login- || fail "more than eight logins to a machine at once"

touch "$sync/release"
finishClient 0
checkOutputs 24
marked 24 login-
noHelper
