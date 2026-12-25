#!/usr/bin/env bash

# Ctrl-C during builds on a machine stops the client, the machine's daemons and
# the builders.

source common.sh
source build-remote-ng-common.sh

makeMachine machine <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "remote-ng-interrupt-build-${k}";
  buildCommand = ''
    echo $$ >> ${sync}/builders
    echo > ${sync}/started-${k}
    ${waitFor "${sync}/release"}
    ${meet 3}
    echo ${k} > $out
  '';
}) [ "a" "b" "c" ]
NIX

startClient --builders "ssh-ng://localhost?remote-program=machine - - 3 1"
waitUntil marked 3 started-
interruptClient
noHelper
waitUntil gone "$sync/pids-machine"
if [[ $(uname) == Linux ]]; then
    waitUntil gone "$sync/builders"
else
    # Here, a builder outlives a daemon that was killed.
    while read -r pid; do
        kill -KILL "$pid" || true
    done < "$sync/builders"
fi
nix path-info --store "$store" --all | grepQuietInverse "interrupt-build-.$"

# This needs all three slots at once, so none may still be taken.
touch "$sync/release"
runClient 0 --builders "ssh-ng://localhost?remote-program=machine - - 3 1"
checkOutputs 3
