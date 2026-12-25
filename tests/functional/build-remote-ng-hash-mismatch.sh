#!/usr/bin/env bash

# An output with the wrong hash fails the build, and the client gets to know why.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-hash-mismatch";
  outputHashMode = "flat";
  outputHashAlgo = "sha256";
  outputHash = "0000000000000000000000000000000000000000000000000000000000000000";
  buildCommand = "echo wrong > $out";
}
NIX

runClient 1 --builders "ssh-ng://localhost - - 1 1"
grepQuiet "hash mismatch in fixed-output derivation '.*-remote-ng-hash-mismatch.drv'" "$log"
grepQuiet "Cannot build '.*-remote-ng-hash-mismatch.drv'" "$log"
grepQuietInverse "copying outputs from" "$log"
noHelper
