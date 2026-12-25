#!/usr/bin/env bash

# A `build-hook` from the system-wide `nix.conf` decides about all builds, just
# like one from the command line.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-configured-hook";
  buildCommand = "echo > $out";
}
NIX

# `exec cat` reads what Nix still sends.
cat > "$bin/declines" <<SH
#!/bin/sh
echo ran >> "$sync/declines-ran"
echo "# decline-permanently" >&2
exec cat > /dev/null
SH
chmod +x "$bin/declines"

echo "build-hook = $bin/declines" >> "$test_nix_conf"

# The client's store cannot build, so with the hook declining, nobody can. If the
# client succeeds, it has ignored the hook and used the machine.
runClient 100 --builders "ssh-ng://localhost - - 1 1"
[[ -e $sync/declines-ran ]] || fail "the hook from nix.conf was ignored"
grepQuiet "starting build hook '$bin/declines" "$log"
grepQuietInverse "connecting to 'ssh-ng://" "$log"
grepQuietInverse "building '.*' on '" "$log"
