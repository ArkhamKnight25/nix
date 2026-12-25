#!/usr/bin/env bash

# Ctrl-C while a build floods the client with output works at once, and what has
# come of the log until then can be read.

source common.sh
source build-remote-ng-common.sh

# Not the test's store, where the machine writes its own copy of the log.
store="$TEST_ROOT/client"

makeMachine machine <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-interrupt-log";
  buildCommand = ''
    i=0
    while [ ! -e ${sync}/release ] && [ $i -lt 10000000 ]; do
      echo "line $i"
      i=$((i + 1))
    done
    echo $i > $out
  '';
}
NIX

startClient --builders "ssh-ng://localhost?remote-program=machine - - 1 1"
waitUntil logged 1000 "^line "
interruptClient
noHelper
waitUntil gone "$sync/pids-machine"

nix log --store "$store" "$(nix-instantiate "$TEST_ROOT/test.nix" --store "$store")" > "$TEST_ROOT/build-log"
[[ $(wc -l < "$TEST_ROOT/build-log") -ge 1000 ]]
seq 0 999 | sed 's/^/line /' > "$TEST_ROOT/expected"
head -n 1000 "$TEST_ROOT/build-log" | diff "$TEST_ROOT/expected" -

touch "$sync/release"
runClient 0 --builders "ssh-ng://localhost?remote-program=machine - - 1 1"
checkOutputs 1
