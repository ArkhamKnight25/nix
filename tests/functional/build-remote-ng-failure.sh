#!/usr/bin/env bash

# With `--keep-going`, a build that fails on a machine takes down only what needs
# it, and the client reports the failure of the builder.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
rec {
  fails = mkDerivation {
    name = "remote-ng-failure-fails";
    buildCommand = ''
      ${waitFor "${sync}/held"}
      echo about to fail
      exit 3
    '';
  };
  needs-it = mkDerivation {
    name = "remote-ng-failure-needs-it";
    inherit fails;
    buildCommand = "echo > ${sync}/needs-it; echo > $out";
  };
  held = mkDerivation {
    name = "remote-ng-failure-held";
    buildCommand = ''
      echo $out > ${sync}/held
      ${waitFor "${sync}/release"}
      echo held > $out
    '';
  };
  after = mkDerivation {
    name = "remote-ng-failure-after";
    inherit held;
    buildCommand = "echo $out > ${sync}/after; echo after > $out";
  };
}
NIX

startClient --keep-going --builders "ssh-ng://localhost - - 2 1"
waitUntil logged 1 "building derivation '.*-remote-ng-failure-fails.drv': done"
# Only now may the others go on.
touch "$sync/release"
finishClient 1

grepQuiet "^about to fail$" "$log"
grepQuiet "Cannot build '.*-remote-ng-failure-fails.drv'" "$log"
grepQuiet "build of '.*-remote-ng-failure-fails.drv' on 'ssh-ng://localhost' failed: " "$log"
grepQuiet "builder failed with exit code 3" "$log"
grepQuietInverse "Cannot build '.*-remote-ng-failure-held.drv'" "$log"
[[ ! -e $sync/needs-it ]]
nix path-info --store "$store" "$(< "$sync/held")" "$(< "$sync/after")"
noHelper
