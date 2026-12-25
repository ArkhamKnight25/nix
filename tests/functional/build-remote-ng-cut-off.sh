#!/usr/bin/env bash

# A connection may break at any byte: in the greeting, in the middle of a
# message, during the upload or in the log of the build. Each time that build
# fails, without a hang or a crash and without harm to other builds, and the next
# client can use the same machines.

source common.sh
source build-remote-ng-common.sh

# What the client sends is cut after so many bytes, or what the machine sends.
# The input and the derivation are larger than the largest of the first, and the
# log of the build is larger than the largest of the second.
cutIn=(1 12 40 150 2000 10000 25000 35000)
cutOut=(1 10 30 70 100 130 1000 6000)

# Each of them does it only the first time. `dd` passes on every byte at once,
# while `head` would keep the greeting.
for n in "${cutIn[@]}"; do
    makeMachine "cut-in-$n" "system-features = cut-in-$n" <<'SH'
if mkdir "$sync/died-${0##*/}" 2> /dev/null; then
    dd bs=1 count="${0##*-}" 2> /dev/null | nix-daemon "$@"
    exit
fi
exec nix-daemon "$@"
SH
done
# Here the daemon may wait for the next request while the client waits for the
# rest of an answer, so it has to be killed.
for n in "${cutOut[@]}"; do
    makeMachine "cut-out-$n" "system-features = cut-out-$n" <<'SH'
if mkdir "$sync/died-${0##*/}" 2> /dev/null; then
    pidFile="$sync/daemon-${0##*/}"
    sh -c 'echo $$ > "$0"; exec nix-daemon "$@"' "$pidFile" "$@" | {
        dd bs=1 count="${0##*-}" 2> /dev/null
        read -r pid < "$pidFile"
        kill -KILL "$pid" 2> /dev/null
    }
    exit
fi
exec nix-daemon "$@"
SH
done
makeMachine whole "system-features = whole" <<'SH'
exec nix-daemon "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ cuts }:
with import ./lib.nix;
let
  names = builtins.filter builtins.isString (builtins.split " " cuts);
  thousand = builtins.concatStringsSep "" (builtins.genList (_: "0123456789") 100);
  big = builtins.concatStringsSep "" (builtins.genList (_: thousand) 20);
  cut = name: mkDerivation {
    name = "remote-ng-cut-off-${name}";
    requiredSystemFeatures = [ name ];
    # Unlike a file that all of them share, this is uploaded each time.
    input = builtins.toFile "remote-ng-cut-off-input-${name}" "${name} ${big}";
    padding = big;
    buildCommand = ''
      i=0
      while [ $i -lt 400 ]; do
        echo "a line of the build log with the number $i"
        i=$((i + 1))
      done
      cat $input > $out
    '';
  };
  # They end only when all the others have got to their machines.
  whole = k: mkDerivation {
    name = "remote-ng-cut-off-whole-${k}";
    requiredSystemFeatures = [ "whole" ];
    buildCommand = ''
      i=0
      while set -- ${sync}/died-*; [ $# -lt ${toString (builtins.length names)} ]; do
        i=$((i + 1))
        if [ $i -ge 1500 ]; then echo "only $# machines were started"; exit 1; fi
        sleep 0.1
      done
      echo $out > ${sync}/whole-${k}
      echo ${k} > $out
    '';
  };
in
map cut names ++ [ (whole "a") (whole "b") ]
NIX

names=()
for n in "${cutIn[@]}"; do names+=("cut-in-$n"); done
for n in "${cutOut[@]}"; do names+=("cut-out-$n"); done
machines="ssh-ng://localhost?remote-program=whole - - 2 1 whole whole"
for name in "${names[@]}"; do
    machines+=" ; ssh-ng://localhost?remote-program=$name - - 1 1 $name $name"
done

# A login that fails leaves no machine for its build, which makes the status 100.
# The first byte in either direction is surely part of a login.
runClient 100 --keep-going --argstr cuts "${names[*]}" --builders "$machines"
noHelper
for name in "${names[@]}"; do
    [[ -d $sync/died-$name ]]
    # Either the login has failed, or what came after it.
    grepQuiet -e "cannot build on 'ssh-ng://localhost?remote-program=$name'" \
        -e "Cannot build '.*-remote-ng-cut-off-$name.drv'" "$log"
done
[[ ! -s $outPaths ]]

# The builds on the machine that stayed were not disturbed.
grepQuietInverse "Cannot build '.*-remote-ng-cut-off-whole-" "$log"
nix path-info --store "$store" "$(< "$sync/whole-a")" "$(< "$sync/whole-b")"
cat "$sync"/pids-* "$sync"/daemon-* > "$TEST_ROOT/all-pids"
waitUntil gone "$TEST_ROOT/all-pids"

# All of them work now, with the locks and whatever else the first client left.
runClient 0 --argstr cuts "${names[*]}" --builders "$machines"
checkOutputs $((${#names[@]} + 2))
noHelper
while read -r outPath; do
    case $outPath in
        *-cut-in-* | *-cut-out-*) [[ $(nix store cat --store "$store" "$outPath" | wc -c) -ge 20000 ]] ;;
    esac
done < "$outPaths"
