#!/usr/bin/env bash

# A `build-hook` given on the command line decides about all builds, even if
# there is an `ssh-ng://` machine that the client could use by itself.

source common.sh
source build-remote-ng-common.sh

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
map (k: mkDerivation {
  name = "remote-ng-custom-hook-${tag}-${k}";
  buildCommand = "echo ${k} > $out";
}) [ "a" "b" ]
NIX

# One that never wants a build. `exec cat` reads what Nix still sends.
cat > "$bin/declines" <<SH
#!/bin/sh
echo ran >> "$sync/declines-ran"
echo "# decline-permanently" >&2
exec cat > /dev/null
SH
chmod +x "$bin/declines"

store=${NIX_REMOTE:-local}
runClient 0 --argstr tag declines -j1 --option build-hook "$bin/declines" \
    --builders "ssh-ng://localhost?remote-program=no-such-program - - 1 1"
checkOutputs 2
[[ $(wc -l < "$sync/declines-ran") -eq 1 ]]
grepQuiet "starting build hook '$bin/declines" "$log"
grepQuietInverse "connecting to 'ssh-ng://" "$log"
grepQuietInverse "building '.*' on '" "$log"

# One that wraps the usual helper still does builds on such a machine.
cat > "$bin/wrapper" <<'SH'
#!/bin/sh
exec nix __build-remote "$@"
SH
chmod +x "$bin/wrapper"
store="file://$TEST_ROOT/cache?compression=none"
runClient 0 --argstr tag nix --option build-hook "$bin/wrapper" \
    --builders "ssh-ng://localhost - - 2 1"
checkOutputs 2
[[ $(grep -c "hook reply is 'accept'" "$log") -eq 2 ]]
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 2 ]]
grepQuietInverse "build hook died unexpectedly" "$log"
