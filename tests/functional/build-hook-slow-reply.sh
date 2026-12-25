#!/usr/bin/env bash

# A build hook may send its reply in pieces. While the rest of a line is still to
# come, the worker does not sit in a read: local builds start and finish.

source common.sh
source build-remote-ng-common.sh

# The worker runs in the test's store, which can build.
store=${NIX_REMOTE:-local}

# Sends half of its reply at once, and the rest when the test lets it.
makeMachine halves <<'SH'
(
    printf '# decline-'
    touch "$sync/half-sent"
    waitFor release
    printf 'permanently\n'
) >&2 &
exec cat > /dev/null
SH

# `second` can only start after the worker has seen the end of `first`.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
let
  first = mkDerivation {
    name = "hook-slow-reply-first";
    preferLocalBuild = true;
    buildCommand = ''
      ${waitFor "${sync}/half-sent"}
      echo first > $out
    '';
  };
in
[
  (mkDerivation {
    name = "hook-slow-reply-asks";
    buildCommand = "echo asks > $out";
  })
  (mkDerivation {
    name = "hook-slow-reply-second";
    preferLocalBuild = true;
    inherit first;
    buildCommand = ''
      echo > ${sync}/second-built
      cat $first > $out
    '';
  })
]
NIX

startClient -j2 --option build-hook "$bin/halves"
waitUntil marked 1 half-sent
# The hook still owes the end of its line.
waitUntil marked 1 second-built
[[ ! -e $sync/release ]]
kill -0 "$client"

touch "$sync/release"
finishClient 0
checkOutputs 2
# It was asked once, and has declined for good.
[[ $(wc -l < "$sync/pids-halves") -eq 1 ]]
