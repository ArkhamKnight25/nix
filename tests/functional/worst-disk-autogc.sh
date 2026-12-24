#!/usr/bin/env bash

# The disk is nearly full, so Nix cleans up the store by itself (`min-free`)
# while remote builds run. The build whose result comes back waits until the
# clean-up is done. Do the other builds of the same process have to wait too?
# Only shown, as nothing gets lost by it.

source common.sh

TODO_NixOS
requireDaemonIsThisVersion

client="$TEST_ROOT/client"
sync="$TEST_ROOT/sync"
log="$TEST_ROOT/log"
freeSpace="$TEST_ROOT/free-space"
gcSync="$TEST_ROOT/gc-sync"
chmod -R +w "$client" 2> /dev/null || true
rm -rf "$client" "$sync"
mkdir -p "$sync"
build=

cleanup() {
    local status=$?
    touch "$sync/stop"
    [[ -z $build ]] || kill -KILL -- "-$build" 2> /dev/null || true
    if [[ $status -ne 0 ]]; then
        echo "RESULT the test stopped with status $status"
        echo "--- end of the client log ---" >&2
        tail -n 200 "$log" >&2 || true
    fi
    killDaemon
}
trap cleanup EXIT

cat > "$TEST_ROOT/autogc.nix" <<'NIX'
{ configNix, sync }:
with import configNix;
[
  # Ends as soon as `talker` talks, so its result comes back while `talker` runs.
  (mkDerivation {
    name = "worst-disk-autogc-quick";
    buildCommand = ''
      i=0
      while [ ! -e ${sync}/said ]; do
        i=$((i + 1))
        if [ $i -ge 600 ]; then exit 1; fi
        sleep 0.2
      done
      echo quick > $out
    '';
  })
  # Writes five log lines a second until we stop it, for two minutes at most.
  (mkDerivation {
    name = "worst-disk-autogc-talker";
    buildCommand = ''
      i=0
      while [ ! -e ${sync}/stop ] && [ $i -lt 600 ]; do
        i=$((i + 1))
        echo talker-line-$i
        echo $i > ${sync}/said.new
        mv ${sync}/said.new ${sync}/said
        sleep 0.2
      done
      echo talker > $out
    '';
  })
]
NIX

# With the clean-up not yet on, as adding these files would wait for it too.
drvPaths=$(timeout 60 nix-instantiate "$TEST_ROOT/autogc.nix" \
  --argstr configNix "$config_nix" --argstr sync "$sync" --store "$client")
# shellcheck disable=SC2086
outPaths=$(timeout 60 nix-store --store "$client" --query --outputs $drvPaths)
[[ $(wc -l <<< "$outPaths") -eq 2 ]] || fail "expected two output paths, got: $outPaths"

# Pretend that the disk is nearly full. The clean-up reads this pipe before it
# deletes anything, so it lasts until we close our end.
echo 100 > "$freeSpace"
mkfifo "$gcSync"
exec 9<> "$gcSync"

# shellcheck disable=SC2086
_NIX_TEST_FREE_SPACE_FILE="$freeSpace" _NIX_TEST_GC_SYNC_2="$gcSync" \
  timeout -k 10 200 nix-store --store "$client" --realise $drvPaths \
  --builders "ssh-ng://localhost - - 2 1" -j0 -vvv \
  --option min-free 1K --option max-free 2K --option min-free-check-interval 1 \
  > "$TEST_ROOT/out" 2> "$log" 9>&- &
build=$!

# Whether the copy of the first result has come to the clean-up. The first text
# is from the worker, the second one from the build hook of the old code.
copyWaits() {
    sed -n "/copying path '.*-worst-disk-autogc-quick' from/,\$p" "$log" \
      | grepQuiet -e "waiting for auto-GC to finish" -e "waiting for the big garbage collector lock"
}

for _ in $(seq 240); do
    copyWaits && break
    kill -0 "$build" 2> /dev/null || fail "the builds ended before the clean-up did"
    sleep 0.5
done
copyWaits || fail "the first result did not come back"

# The log lines that the other build has written, and those that the user sees.
said() { cat "$sync/said"; }
shown() { command grep -c "talker-line-" "$log" || true; }

sleep 1
said1=$(said)
shown1=$(shown)
sleep 5
said2=$(said)
shown2=$(shown)
echo "RESULT in 5 seconds of clean-up the other build wrote $((said2 - said1)) log lines, the user saw $((shown2 - shown1))"
[[ $said2 -gt $said1 ]] || fail "the other build does not run any more"
if [[ $shown2 -eq $shown1 ]]; then
    echo "RESULT WEAK: one clean-up stops all remote builds of the process"
else
    echo "RESULT the other build goes on during the clean-up"
fi

# End this clean-up. Later ones, which only the old code has, do not wait.
echo > "$gcSync.new"
mv -f "$gcSync.new" "$gcSync"
exec 9>&-
touch "$sync/stop"

status=0
wait "$build" || status=$?
build=
echo "RESULT exit status $status, in the end the user saw $(shown) of $(said) log lines"
[[ $status -eq 0 ]] || fail "the builds did not survive the clean-up"
for outPath in $outPaths; do
    timeout 60 nix path-info --store "$client" "$outPath"
done

grepQuiet "running auto-GC to free" "$log"
if grepQuiet "starting build hook '" "$log"; then
    echo "RESULT the builds went through the build hook, so this is the old code"
else
    [[ $(grep -c "remote build done" "$log") -eq 2 ]] || fail "the builds did not run inside the worker"
fi
