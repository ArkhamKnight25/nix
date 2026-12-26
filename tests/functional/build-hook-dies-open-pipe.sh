#!/usr/bin/env bash

# A build hook that has answered dies, but something that it started keeps its
# output open. The next build that asks must not wait for the end of that output.

source common.sh
source build-remote-ng-common.sh

# The worker runs in the test's store, which can build.
store=${NIX_REMOTE:-local}

# Once it answers, nobody reads the requests any more. A later one declines
# everything.
makeMachine dies-open <<'SH'
if mkdir "$sync/died" 2> /dev/null; then
    exec 3<&0 < /dev/null
    cat <&3 3<&- > "$sync/requests" &
    reader=$!
    exec 3<&-
    i=0
    until grep -aq 'hook-dies-open-.\.drv' "$sync/requests" || [ "$i" -ge 1500 ]; do
        i=$((i + 1))
        sleep 0.1
    done
    kill "$reader"
    wait "$reader" 2> /dev/null
    sleep 300 &
    echo $! >> "$sync/pids-dies-open"
    echo "# decline" >&2
    exit 0
fi
echo "# decline-permanently" >&2
exec cat > /dev/null
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "hook-dies-open-${k}";
  buildCommand = "echo ${k} > $out";
}) [ "a" "b" "c" ]
NIX

SECONDS=0
runClient 0 -j1 --option build-hook "$bin/dies-open"
[[ $SECONDS -lt 100 ]] || fail "waited for the output of a dead hook"
checkOutputs 3
[[ -d $sync/died ]]
grepQuiet "build hook died unexpectedly" "$log"
waitUntil gone "$sync/pids-dies-open"
