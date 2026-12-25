#!/usr/bin/env bash

# With `builders-use-substitutes`, a machine fetches the inputs that its own
# substituters have, and the client sends only the rest.

source common.sh
source build-remote-ng-common.sh

# A binary cache that only the machine uses.
machineCache="file://$TEST_ROOT/machine-cache"
makeMachine machine "substituters = $machineCache
require-sigs = false" <<'SH'
exec nix-daemon "$@"
SH

# It has one of the two inputs. That gets there through a third store, since the
# machine builds in the test's store and must not have it yet.
echo "from the cache" > "$TEST_ROOT/known"
echo "from the client" > "$TEST_ROOT/unknown"
known=$(nix-store --store "$TEST_ROOT/third" --add "$TEST_ROOT/known")
nix copy --no-check-sigs --from "$TEST_ROOT/third" --to "$machineCache" "$known"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-substitutes";
  known = ./known;
  unknown = ./unknown;
  buildCommand = "cat $known $unknown > $out";
}
NIX

runClient 0 --option builders-use-substitutes true --builders "ssh-ng://localhost?remote-program=machine - - 1 1"
checkOutputs 1
nix store cat --store "$store" "$(< "$outPaths")" > "$TEST_ROOT/output"
cat "$TEST_ROOT/known" "$TEST_ROOT/unknown" | cmp - "$TEST_ROOT/output"
noHelper
# The machine's own messages arrive here too, so look at where a path goes.
grepQuiet "copying path '.*-unknown' to 'ssh-ng://" "$log"
grepQuietInverse "copying path '.*-known' to 'ssh-ng://" "$log"
