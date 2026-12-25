#!/usr/bin/env bash

# All outputs come back, also if they refer to each other, in which case a store
# takes them only in the right order.

source common.sh
source build-remote-ng-common.sh

# Neither the alphabet nor the list gives that order, which is d, b, e, a, c.
cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
let
  many = mkDerivation {
    name = "remote-ng-multi-output-${tag}";
    outputs = [ "a" "b" "c" "d" "e" "f" ];
    buildCommand = ''
      mkdir $a $b $c $d $e
      echo $e > $a/ref
      echo $d > $b/ref
      echo $a $b $c > $c/ref
      echo end > $d/end
      echo $b $d > $e/ref
      echo alone > $f
    '';
  };
in
many.all ++ [
  (mkDerivation {
    name = "remote-ng-multi-output-${tag}-user";
    inherit (many) a;
    buildCommand = ''
      read -r e < $a/ref
      read -r b d < $e/ref
      cat $d/end > $out
    '';
  })
]
NIX

# Copying to a binary cache would block the worker, so the helper does that.
for tag in cache client; do
    [[ $tag == client ]] || store="file://$TEST_ROOT/cache?compression=none"
    [[ $tag == cache ]] || store="$TEST_ROOT/client"
    runClient 0 --argstr tag "$tag" --builders "ssh-ng://localhost - - 1 1"
    checkOutputs 7
    [[ $(grep -c "building '.*' on 'ssh-ng://localhost'" "$log") -eq 2 ]]
    if [[ $tag == cache ]]; then
        [[ $(grep -c "hook reply is 'accept'" "$log") -eq 2 ]]
    else
        noHelper
    fi
    user=$(tail -n 1 "$outPaths")
    [[ $(nix store cat --store "$store" "$user") == end ]]
done

# With its references, in the order of the outputs.
c=$(sed -n 3p "$outPaths")
nix-store --store "$store" --query --references "$c" | sort > "$TEST_ROOT/references"
sed -n '1,3p' "$outPaths" | sort | diff "$TEST_ROOT/references" -
