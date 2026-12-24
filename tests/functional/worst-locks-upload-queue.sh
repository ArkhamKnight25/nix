#!/usr/bin/env bash

# Ten builds for one machine need the same big input. One of them sends it, and its upload is made to stop in the
# middle. Meanwhile the other nine have to wait for the upload lock, builds for another machine have to go on, and at
# the end the big input must have been sent only once.

source common.sh

TODO_NixOS
source worst-locks-common.sh

n=10
echo "system-features = queue free" >> "$test_nix_conf"
restartDaemon
trap cleanUp EXIT

cat > "$TEST_ROOT/queue.nix" <<'NIX'
{ configNix, sync, big, n }:
with import configNix;
let
  bigInput = builtins.path {
    name = "worst-locks-big";
    path = big;
  };

  queue = k: mkDerivation {
    name = "worst-locks-queue-${toString k}";
    requiredSystemFeatures = [ "queue" ];
    inherit bigInput;
    buildCommand = ''
      date +%s%3N > ${sync}/started-${toString k}
      [ -s $bigInput ]
      echo ${toString k} > $out
    '';
  };

  # Each one needs the one before.
  free = k: mkDerivation {
    name = "worst-locks-free-${toString k}";
    requiredSystemFeatures = [ "free" ];
    previous = if k == 1 then "" else free (k - 1);
    buildCommand = ''
      echo ${toString k} > $out
    '';
  };
in
builtins.genList queue n ++ [ (free 3) ]
NIX

head -c 33554432 /dev/urandom > "$TEST_ROOT/big"
size=$(stat -c %s "$TEST_ROOT/big")

makeSlowMachine "$TEST_ROOT/slow-machine"
slow="ssh-ng://localhost?remote-program=$TEST_ROOT/slow-machine"
uploadLock="$load/${slow//\//_}.upload-lock"

waiting="waiting for the upload lock to '$slow'"
sending="copying dependencies to '$slow'"

begin=$(now)
startClient nix-build "$TEST_ROOT/queue.nix" \
    --argstr configNix "$config_nix" --argstr sync "$sync" --argstr big "$TEST_ROOT/big" --arg n "$n" \
    --store "$clientStore" --builders "$slow - - $n 1 queue ; ssh-ng://localhost - - 1 1 free" \
    -j0 --no-out-link -vvv

# The gate is closed: the first upload cannot end.
waitFor 90 atLeast "$n" "$waiting" \
    || fail "only $(lines "$waiting") of $n builds asked for the upload lock"
waitFor 30 anyFile "$sync/at-gate.*" || fail "no upload has reached the gate"
result "all $n builds asked for the upload lock within $(($(now) - begin)) ms"

free=no
waitFor 30 atLeast 1 "worst-locks-free-3.drv': \(remote\|hook\) build done" && free=yes
result "three builds in a row on another machine were done while the upload stood still: $free"

# Each waiting build looks once a second. So all of them look a few more times now.
sleep 3
uploads=$(lines "$sending")
result "$uploads of $n builds sends, the others wait. The upload lock is held: $(yesNo isHeld "$uploadLock")"
result "logins that are open on the machine meanwhile: $(machineDaemons | wc -l)"
result "builds that have started meanwhile: $(find "$sync" -name 'started-*' | wc -l)"

[[ -e $uploadLock ]] || fail "there is no lock file $uploadLock, but: $(ls "$load")"
[[ $uploads -eq 1 ]] || fail "more than one build sends at the same time"
isHeld "$uploadLock" || fail "a build sends without the upload lock"
! anyFile "$sync/started-*" || fail "a build has started before its input was there"
[[ $free == yes ]] || fail "the waiting builds held up another machine"

opened=$(now)
touch "$sync/gate"
waitClient 90 || fail "the client did not end"
result "the client ended $(($(now) - opened)) ms after the upload could go on, with status $status"
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"

mapfile -t starts < <(sort -n "$sync"/started-*)
result "after the upload the first build started after $((starts[0] - opened)) ms," \
    "the last one after $((starts[n - 1] - opened)) ms"
result "so it took $((starts[n - 1] - starts[0])) ms to give the lock to the $((n - 1)) waiting builds," \
    "one after the other"

copies=$(lines "copying path '[^']*-worst-locks-big'.* to 'ssh-ng://localhost")
full=0
total=0
for sent in "$sync"/sent.*; do
    bytes=$(stat -c %s "$sent")
    total=$((total + bytes))
    if ((bytes >= size)); then
        full=$((full + 1))
    fi
done
result "how often the big input was sent: $copies times in the log, $full connections carried all of it"
result "the big input has $size bytes. All connections to the machine together got $total bytes"

[[ $(wc -l < "$TEST_ROOT/out") -eq $((n + 1)) ]] || fail "expected $((n + 1)) results"
while IFS= read -r outPath; do
    nix path-info --store "$clientStore" "$outPath" > /dev/null || fail "$outPath is missing"
done < "$TEST_ROOT/out"
[[ $copies -eq 1 && $full -eq 1 ]] || fail "the big input was not sent exactly once"
! isHeld "$uploadLock" || fail "the upload lock is still held at the end"
