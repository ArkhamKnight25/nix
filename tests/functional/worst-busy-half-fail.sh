#!/usr/bin/env bash

# Half of forty builds fail, with `--keep-going`. Every failed build is named in the
# errors, no other build is, and all others finish.

source worst-busy-common.sh

# A build ends when the file `release` exists, so that many can end at the same moment.
cat > "$TEST_ROOT/half-fail.nix" <<'NIX'
{ configNix, dir, round }:
with import configNix;
let
  build = kind: k: mkDerivation {
    name = "worst-busy-${round}-${kind}-${toString (k + 1)}";
    buildCommand = ''
      echo "$(date +%s%3N) 1 ${kind}-${toString (k + 1)}" >> ${dir}/events
      i=0
      while [ ! -e ${dir}/release ]; do
        i=$((i + 1))
        if [ $i -ge 600 ]; then echo "nobody released this build"; exit 2; fi
        sleep 0.2
      done
      echo "$(date +%s%3N) -1 ${kind}-${toString (k + 1)}" >> ${dir}/events
      echo "this is a ${kind} build"
      if [ ${kind} = bad ]; then exit 1; fi
      echo ${kind} > $out
    '';
  };
in
rec {
  good = builtins.genList (build "good") 20;
  bad = builtins.genList (build "bad") 20;
  all = builtins.concatLists (builtins.genList (k: [ (build "good" k) (build "bad" k) ]) 20);
  top = mkDerivation {
    name = "worst-busy-${round}-top";
    buildCommand = "echo ${toString all} > $out";
  };
}
NIX

# $1: directory. $2: which attribute.
instantiate() {
    nix-instantiate "$TEST_ROOT/half-fail.nix" -A "$2" \
      --argstr configNix "$config_nix" --argstr dir "$1" --argstr round "$(basename "$1")" \
      --store "$clientStore" > "$1/$2.drvs" 2>> "$1/instantiate.log"
}

# $1: directory. $2: which attribute. $3: the machines. $4...: more options.
startClient() {
    timeout -k 10 120 nix-build "$TEST_ROOT/half-fail.nix" -A "$2" \
      --argstr configNix "$config_nix" --argstr dir "$1" --argstr round "$(basename "$1")" \
      --store "$clientStore" --builders "$3" -j0 --keep-going \
      --no-out-link "${@:4}" > "$1/client.out" 2> "$1/client.log" &
    client=$!
    clients=("$client")
}

# Look at everything the client said and did. $1: directory. $2: its exit status.
check() {
    local - dir=$1 status=$2 round code log bad good drv n goodOutputs
    local named=0 twice=0 machine=0 wrong=0 valid=0 inLastLine=0 lastLine
    set +x
    round=$(basename "$dir")
    code=$(whichCode)
    log="$dir/client.log"
    mapfile -t bad < "$dir/bad.drvs"
    mapfile -t good < "$dir/good.drvs"

    lastLine=$(command grep "error: build of '.* failed" "$log" | tail -n 1 || true)
    for drv in "${bad[@]}"; do
        n=$(command grep -cF "Cannot build '$drv'." "$log" || true)
        if [[ $n -ge 1 ]]; then named=$((named + 1)); fi
        if [[ $n -ge 2 ]]; then twice=$((twice + 1)); fi
        if command grep -qE "(while building|build of) '$drv' on '" "$log"; then machine=$((machine + 1)); fi
        if [[ $lastLine == *"'$drv'"* ]]; then inLastLine=$((inLastLine + 1)); fi
    done
    for drv in "${good[@]}"; do
        if command grep -qF "Cannot build '$drv'." "$log"; then wrong=$((wrong + 1)); fi
        if [[ $lastLine == *"'$drv'"* ]]; then wrong=$((wrong + 1)); fi
    done
    mapfile -t goodOutputs < <(nix-store --store "$clientStore" --query --outputs "${good[@]}")
    for drv in "${goodOutputs[@]}"; do
        if nix-store --store "$clientStore" --check-validity "$drv" 2> /dev/null; then valid=$((valid + 1)); fi
    done

    result "$round: code=$code exit=$status started=$(howManyStarts "$dir/events") most-at-once=$(mostAtOnce "$dir/events")"
    result "$round: failed-builds=${#bad[@]} named=$named named-more-than-once=$twice named-with-their-machine=$machine in-the-last-line=$inLastLine"
    result "$round: good-builds=${#good[@]} finished=$valid wrongly-named-as-failed=$wrong"

    [[ ${#bad[@]} -eq 20 && ${#good[@]} -eq 20 && ${#goodOutputs[@]} -eq 20 ]] || fail "$round: the test itself is wrong"
    if command grep -q "Nix crashed" "$log"; then fail "$round: the client crashed"; fi
    # 100 is the status for a failed build. The old code only knows that its helper failed.
    [[ $status -eq 100 || ( $code == hook && $status -eq 1 ) ]] || fail "$round: the client ended with status $status"
    [[ $named -eq 20 ]] || fail "$round: only $named of 20 failed builds are named in the errors"
    [[ $wrong -eq 0 ]] || fail "$round: $wrong good builds are named as failed"
    [[ $valid -eq 20 ]] || fail "$round: only $valid of 20 good builds are in the store"
    [[ $(howManyStarts "$dir/events") -eq 40 ]] || fail "$round: not every build was started exactly once"
}

# All forty run at the same time on one machine, and end at the same moment.
dir="$TEST_ROOT/together"
mkdir "$dir"
touch "$dir/events"
instantiate "$dir" good
instantiate "$dir" bad
startClient "$dir" all "ssh-ng://localhost - - 40 1"
allStarted() {
    [[ $(howManyStarts "$dir/events") -ge 40 ]] || ! kill -0 "$client" 2> /dev/null
}
waitUntil 90 allStarted || true
result "together: $(howManyStarts "$dir/events") of 40 builds run when they are told to end"
touch "$dir/release"
status=0
wait "$client" || status=$?
clients=()
check "$dir" "$status"
[[ $(mostAtOnce "$dir/events") -eq 40 ]] || fail "the forty builds did not run at the same time"

# One more build needs all forty. There are only eight slots, so builds fail while
# others still wait for a slot. The failed ones must not stop them.
dir="$TEST_ROOT/deps"
mkdir "$dir"
touch "$dir/events" "$dir/release"
instantiate "$dir" good
instantiate "$dir" bad
instantiate "$dir" top
startClient "$dir" top "ssh-ng://localhost?priority=1 - - 4 1 ; ssh-ng://localhost?priority=2 - - 4 1" \
    --option build-poll-interval 1
status=0
wait "$client" || status=$?
clients=()
check "$dir" "$status"
[[ $(mostAtOnce "$dir/events") -le 8 ]] || fail "more than eight builds ran at once on eight slots"
grepQuiet -F "Cannot build '$(< "$dir/top.drvs")'." "$dir/client.log"
grepQuiet -F "Reason: 20 dependencies failed." "$dir/client.log"
