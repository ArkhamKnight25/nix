#!/usr/bin/env bash

# A machine that gives and takes everything one byte at a time is strange, but it works.

source common.sh
source worst-strange-common.sh

head -c 100000 /dev/urandom > "$TEST_ROOT/source"
cat > "$TEST_ROOT/copy.nix" <<'NIX'
{ configNix, names }:
with import configNix;
[
  (mkDerivation {
    name = names;
    source = builtins.path { name = "strange-source"; path = ./source; };
    buildCommand = "echo ${names} says hello; cat $source $source > $out";
  })
]
NIX
expr="$TEST_ROOT/copy.nix"

# There is a pause after each of the first 300 bytes.
machine crumbs <<'EOF'
exec > >(
    for _ in $(seq 300); do dd bs=1 count=1 status=none; sleep 0.002; done
    exec dd bs=1 status=none
)
exec < <(exec dd bs=1 status=none)
exec nix-daemon "$@"
EOF
builders="$(uri crumbs) - - 1 1"
build 120 strange-crumbs
why=$(reason crumbs)
result "one byte at a time: status $status, $seconds s, ${why:-no error}"
checkClient "one byte at a time"
[[ $status -eq 0 ]] || wrong "one byte at a time: status $status"
nix store cat --store "$store" "${outPath[strange-crumbs]}" > "$TEST_ROOT/output" || true
cat "$TEST_ROOT/source" "$TEST_ROOT/source" | cmp - "$TEST_ROOT/output" \
    || wrong "one byte at a time: the output is not what the build wrote"

endTest
