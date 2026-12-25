#!/usr/bin/env bash

# Big files, many small ones, and many store paths get to a machine and back
# without a change.

source common.sh
source build-remote-ng-common.sh

store="$TEST_ROOT/client"

tree="$TEST_ROOT/tree"
mkdir -p "$tree/small" "$tree/empty-dir"
head -c 12000000 /dev/urandom > "$tree/big"
: > "$tree/empty"
for i in $(seq 600); do
    echo "file $i" > "$tree/small/$i"
done
ln -s ../big "$tree/small/link"
echo '#!/bin/sh' > "$tree/name with spaces"
chmod +x "$tree/name with spaces"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  copy = name: previous: mkDerivation {
    name = "remote-ng-large-${name}";
    tree = ./tree;
    inherit previous;
    # Differs from the input, so that it has to come from the machine.
    buildCommand = "cp -r $tree $out; chmod -R u+w $out; echo ${name} > $out/name";
  };
in
[
  (copy "a" "")
  (copy "c" (copy "b" ""))
  (mkDerivation {
    name = "remote-ng-large-paths";
    paths = builtins.genList (k: builtins.toFile "remote-ng-large-${toString k}" "path ${toString k}\n") 300;
    buildCommand = "cat $paths > $out";
  })
]
NIX

runClient 0 --builders "ssh-ng://localhost - - 4 1"
checkOutputs 3
[[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 4 ]]
noHelper

while read -r outPath; do
    output="$TEST_ROOT/client/nix/store/$(basename "$outPath")"
    name=${outPath##*-}
    if [[ $name == paths ]]; then
        seq 0 299 | sed 's/^/path /' | diff - "$output"
    else
        [[ $(< "$output/name") == "$name" ]]
        [[ -x "$output/name with spaces" && -L $output/small/link ]]
        diff -r "$tree" "$output" > "$TEST_ROOT/difference" || true
        [[ $(< "$TEST_ROOT/difference") == "Only in $output: name" ]]
    fi
done < "$outPaths"
nix-store --store "$store" --verify --check-contents
