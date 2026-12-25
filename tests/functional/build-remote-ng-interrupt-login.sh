#!/usr/bin/env bash

# Ctrl-C while machines are being logged in to ends the client and all logins.

source common.sh
source build-remote-ng-common.sh

makeMachine hangs <<'SH'
if [ ! -e "$sync/release" ]; then
    touch "$sync/login-$$"
    exec sleep 300
fi
exec nix-daemon "$@"
SH

# Ten builds: eight log in, two wait for their turn to do so.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
builtins.genList (k: mkDerivation {
  name = "remote-ng-interrupt-login-${toString k}";
  buildCommand = ''
    ${meet 10}
    echo ${toString k} > $out
  '';
}) 10
NIX

startClient --builders "ssh-ng://localhost?remote-program=hangs - - 10 1"
waitUntil marked 8 login-
interruptClient
noHelper
waitUntil gone "$sync/pids-hangs"

# This needs all ten slots at once, so none may still be taken.
touch "$sync/release"
runClient 0 --builders "ssh-ng://localhost?remote-program=hangs - - 10 1"
checkOutputs 10
rm "$sync/release"

# The same for a real host name, where `ssh` has not logged in yet.
makeMachine ssh <<'SH'
if [ "$1" = -O ]; then exit 255; fi
touch "$sync/ssh-started"
exec sleep 300
SH
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-interrupt-login-ssh";
  buildCommand = "echo > $out";
}
NIX
startClient --builders "ssh-ng://far-away - - 1 1"
waitUntil marked 1 ssh-started
interruptClient
noHelper
waitUntil gone "$sync/pids-ssh"
