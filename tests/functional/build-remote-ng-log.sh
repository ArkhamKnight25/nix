#!/usr/bin/env bash

# A build on an `ssh-ng://` machine needs no helper process, its output is shown,
# and its whole log ends up in the client's store.

source common.sh
source build-remote-ng-common.sh

# Not the test's store, where the machine writes its own copy of the log.
store="$TEST_ROOT/client"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-log";
  buildCommand = ''
    echo '@nix { "action": "setPhase", "phase": "somePhase" }' >&$NIX_LOG_FD
    echo hello from the machine
    echo hello from stderr >&2
    echo built > $out
  '';
}
NIX

runClient 0 --builders "ssh-ng://localhost - - 1 1"
checkOutputs 1
[[ $(nix store cat --store "$store" "$(< "$outPaths")") == built ]]
[[ $(grep -c "connecting to 'ssh-ng://localhost'" "$log") -eq 1 ]]
[[ $(grep -c "building '.*-remote-ng-log.drv' on 'ssh-ng://localhost'" "$log") -eq 1 ]]
grepQuiet "^hello from the machine$" "$log"
grepQuiet "^hello from stderr$" "$log"
noHelper
grepQuietInverse "hook reply is" "$log"

nix log --store "$store" "$(nix-instantiate "$TEST_ROOT/test.nix" --store "$store")" > "$TEST_ROOT/build-log"
diff - "$TEST_ROOT/build-log" <<'EOF'
@nix {"action":"setPhase","phase":"somePhase"}
hello from the machine
hello from stderr
EOF

# Nothing is left to do for a second client.
runClient 0 --builders "ssh-ng://localhost - - 1 1"
checkOutputs 1
grepQuietInverse "connecting to" "$log"
