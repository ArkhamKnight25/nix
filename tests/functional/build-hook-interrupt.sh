#!/usr/bin/env bash

# Ctrl-C while one build waits for the answer of the build hook, and another one
# for its turn to ask, is an ordinary interrupt and also ends the hook.

source common.sh
source build-remote-ng-common.sh

store=${NIX_REMOTE:-local}

cat > "$bin/never-answers" <<SH
#!/bin/sh
echo \$\$ >> "$sync/hooks"
exec sleep 300
SH
chmod +x "$bin/never-answers"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "hook-interrupt-${k}";
  buildCommand = "echo ${k} > $out";
}) [ "a" "b" ]
NIX

startClient --option build-hook "$bin/never-answers"
waitUntil test -s "$sync/hooks"
# Time for the second build to start another one, if it would.
sleep 2
[[ $(wc -l < "$sync/hooks") -eq 1 ]]
interruptClient
waitUntil gone "$sync/hooks"
