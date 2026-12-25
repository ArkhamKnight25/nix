#!/usr/bin/env bash

# A build hook that dies without an answer fails the build that has asked it.
# With `--keep-going`, the builds that wait for their turn are not left waiting:
# they get an answer, from another hook if need be, and the client ends.

source common.sh
source build-remote-ng-common.sh

# The worker runs in the test's store, which can build.
store=${NIX_REMOTE:-local}

# The first one goes away when it has been asked. Each request names the
# derivation. A later one declines everything.
makeMachine dies-once <<'SH'
if mkdir "$sync/died" 2> /dev/null; then
    (
        i=0
        until grep -aq 'hook-dies-.\.drv' "$sync/requests" 2> /dev/null || [ "$i" -ge 1500 ]; do
            i=$((i + 1))
            sleep 0.1
        done
        kill "$$"
    ) &
    exec cat > "$sync/requests"
fi
echo "# decline-permanently" >&2
exec cat > /dev/null
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "hook-dies-${k}";
  buildCommand = ''
    echo $out > ${sync}/built-${k}
    echo ${k} > $out
  '';
}) [ "a" "b" "c" ]
NIX

runClient 1 --keep-going -j1 --option build-hook "$bin/dies-once"
[[ -d $sync/died ]]
asked=$(grep -ao "hook-dies-.\.drv" "$sync/requests")
[[ ! -s $outPaths ]]

# The one that had asked is lost, the other two were built here.
marked 2 built-
notMarked 3 built-
[[ $asked =~ ^hook-dies-(.)\.drv$ ]]
notMarked 1 "built-${BASH_REMATCH[1]}"
for built in "$sync"/built-*; do
    nix path-info --store "$store" "$(< "$built")"
done
waitUntil gone "$sync/pids-dies-once"
