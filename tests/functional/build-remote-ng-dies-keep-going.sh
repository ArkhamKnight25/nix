#!/usr/bin/env bash

# With `--keep-going`, the client goes on to the next output after one that it
# could not fetch. If the machine dies while the first of two outputs comes back,
# the build still fails, the client ends, and a build on another machine is done.

source common.sh
source build-remote-ng-common.sh

# The first time, it dies after so many bytes, which is in the large output.
makeMachine dies "system-features = dies" <<'SH'
if mkdir "$sync/died" 2> /dev/null; then
    nix-daemon "$@" | dd bs=1 count=100000 2> /dev/null
    exit
fi
exec nix-daemon "$@"
SH
makeMachine lives "system-features = lives" <<'SH'
exec nix-daemon "$@"
SH

# The large output is fetched first, since the other one refers to it.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  two = (mkDerivation {
    name = "remote-ng-dies-keep-going";
    outputs = [ "out" "large" ];
    requiredSystemFeatures = [ "dies" ];
    buildCommand = ''
      echo >> ${sync}/ran
      echo $out $large > ${sync}/paths
      head -c 1000000 /dev/urandom > $large
      echo $large > $out
    '';
  }).all;
  other = mkDerivation {
    name = "remote-ng-dies-keep-going-other";
    requiredSystemFeatures = [ "lives" ];
    buildCommand = ''
      ${waitFor "${sync}/died"}
      echo $out > ${sync}/other
      echo other > $out
    '';
  };
}
NIX

machines="ssh-ng://localhost?remote-program=dies - - 1 1 dies dies ; ssh-ng://localhost?remote-program=lives - - 1 1 lives lives"

runClient 1 --keep-going -A two -A other --builders "$machines"
[[ -d $sync/died ]]
grepQuiet "could not copy" "$log"
noHelper
[[ ! -s $outPaths ]]
nix path-info --store "$store" "$(< "$sync/other")"
waitUntil gone "$sync/pids-dies"
waitUntil gone "$sync/pids-lives"

# Half an output is not an output.
read -r out large < "$sync/paths"
if nix path-info --store "$store" "$large" 2> /dev/null; then
    fail "an output that came only in part is valid"
fi

runClient 0 --keep-going -A two -A other --builders "$machines"
checkOutputs 3
noHelper
[[ $(wc -l < "$sync/ran") -eq 1 ]]
[[ $(nix store cat --store "$store" "$out") == "$large" ]]
[[ $(nix store cat --store "$store" "$large" | wc -c) -eq 1000000 ]]
nix-store --store "$store" --verify --check-contents
