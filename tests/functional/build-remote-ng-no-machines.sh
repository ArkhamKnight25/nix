#!/usr/bin/env bash

# Without machines, 20 builds run locally, and the helper is started once at most
# to find out that there are none.

source common.sh
source build-remote-ng-common.sh

store=${NIX_REMOTE:-local}

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
let
  mk = k: previous: mkDerivation {
    name = "remote-ng-no-machines-${tag}-${toString k}";
    inherit previous;
    buildCommand = "echo ${toString k} > $out";
  };
in
# Some ask right at the start, others later.
builtins.genList (k: mk k (if k < 10 then "" else mk (k - 10) "")) 20
NIX

check() {
    local starts
    runClient 0 -j4 "$@"
    checkOutputs 20
    starts=$(grep -c "starting build hook" "$log") || true
    [[ $starts -le 1 ]] || fail "the helper was started $starts times"
    grepQuietInverse "connecting to '" "$log"
    grepQuietInverse "waiting for a machine to build" "$log"
}

# The default is a file that does not exist.
check --argstr tag default
check --argstr tag empty --builders ""
# A comment is not a machine either.
echo "# ssh-ng://localhost" > "$TEST_ROOT/machines"
check --argstr tag comment --builders "@$TEST_ROOT/machines"
