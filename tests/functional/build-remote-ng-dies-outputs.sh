#!/usr/bin/env bash

# A machine that dies when one of two outputs has come back, in the middle of the
# other one, fails the build. The next client fetches what is missing, and nothing
# is built again.

source common.sh
source build-remote-ng-common.sh

# The first time, it dies after so many bytes. All that it sends before the large
# output is far shorter, and the large output is longer.
makeMachine dies <<'SH'
if mkdir "$sync/died" 2> /dev/null; then
    nix-daemon "$@" | dd bs=1 count=100000 2> /dev/null
    exit
fi
exec nix-daemon "$@"
SH

# The output that another one refers to is fetched first.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
(mkDerivation {
  name = "remote-ng-dies-outputs";
  outputs = [ "out" "small" ];
  buildCommand = ''
    echo >> ${sync}/ran
    echo $out $small > ${sync}/paths
    echo small > $small
    mkdir $out
    echo $small > $out/ref
    head -c 1000000 /dev/urandom > $out/large
  '';
}).all
NIX

machines="ssh-ng://localhost?remote-program=dies - - 1 1"

runClient 1 --builders "$machines"
[[ -d $sync/died ]]
grepQuiet "copying outputs from" "$log"
grepQuiet "Cannot build '.*-remote-ng-dies-outputs.drv'" "$log"
noHelper
waitUntil gone "$sync/pids-dies"
[[ ! -s $outPaths ]]

# What had arrived has stayed, and the rest is not there.
read -r out small < "$sync/paths"
nix path-info --store "$store" "$small"
if nix path-info --store "$store" "$out" 2> /dev/null; then
    fail "an output that came only in part is valid"
fi

# The machine has both outputs, and now it lives.
runClient 0 --builders "$machines"
checkOutputs 2
noHelper
[[ $(wc -l < "$sync/ran") -eq 1 ]]
[[ $(nix store cat --store "$store" "$small") == small ]]
[[ $(nix store cat --store "$store" "$out/ref") == "$small" ]]
[[ $(nix store cat --store "$store" "$out/large" | wc -c) -eq 1000000 ]]
nix-store --store "$store" --verify --check-contents
