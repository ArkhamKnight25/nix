#!/usr/bin/env bash

# A daemon builds on `ssh-ng://` machines for its clients, also without a helper,
# and stops when the client goes away.

source common.sh
source build-remote-ng-common.sh

makeMachine machine <<'SH'
exec nix-daemon "$@"
SH

# Apart from the test's store, where the machine builds.
daemonStore="local?root=$TEST_ROOT/daemon-store"
socket="$TEST_ROOT/dSocket2"
set -m
NIX_REMOTE='' nix daemon --store "$daemonStore" --socket-path "$socket" 2> "$TEST_ROOT/daemon-log-2" &
daemon=$!
set +m
clients[daemon]=1
waitUntil test -S "$socket"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  pair = map (k: mkDerivation {
    name = "remote-ng-daemon-${k}";
    buildCommand = ''
      echo ${k} says hello
      ${meet 2}
      echo ${k} > $out
    '';
  }) [ "a" "b" ];
  stuck = mkDerivation {
    name = "remote-ng-daemon-stuck";
    buildCommand = ''
      echo $$ > ${sync}/stuck
      ${waitFor "${sync}/release"}
      echo > $out
    '';
  };
}
NIX

# `nix-build` would look for the `.drv` files of the daemon's store.
log="$TEST_ROOT/log-pair"
timeout 200 nix build -f "$TEST_ROOT/test.nix" pair --no-link --print-out-paths -vvv \
    --store "unix://$socket" -j0 --builders "ssh-ng://localhost?remote-program=machine - - 2 1" \
    > "$outPaths" 2> "$log"
store=$daemonStore
checkOutputs 2
[[ $(grep -c "building '.*' on 'ssh-ng://localhost?remote-program=machine'" "$log") -eq 2 ]]
noHelper
# Asking the daemon would show the logs of the test's store.
nix log --store "$store" "$(nix-instantiate "$TEST_ROOT/test.nix" -A pair.0 --store "unix://$socket")" \
    | grepQuiet "^a says hello$"

store="unix://$socket"
startClient -A stuck --builders "ssh-ng://localhost?remote-program=machine - - 1 1"
waitUntil test -s "$sync/stuck"
interruptClient
noHelper
waitUntil gone "$sync/pids-machine"
if [[ $(uname) == Linux ]]; then
    waitUntil gone "$sync/stuck"
fi
kill -0 "$daemon"
grepQuietInverse "crashed" "$TEST_ROOT/daemon-log-2"

# The daemon still works, and the machine's only slot is free.
touch "$sync/release"
timeout 200 nix build -f "$TEST_ROOT/test.nix" stuck --no-link \
    --store "unix://$socket" -j0 --builders "ssh-ng://localhost?remote-program=machine - - 1 1"
