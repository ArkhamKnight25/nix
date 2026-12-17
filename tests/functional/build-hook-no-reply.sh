#!/usr/bin/env bash

# A build hook that closes its output without an answer is an error, not a hang.

source common.sh

requireDaemonIsThisVersion
TODO_NixOS

hook="$TEST_ROOT/hook.sh"
pidFile="$TEST_ROOT/hook-pid"
rm -f "$pidFile"

# Closes the reply pipe, but keeps reading so that Nix's write succeeds.
cat > "$hook" <<EOF
#!/bin/sh
echo \$\$ > "$pidFile"
exec cat > /dev/null 2>&1
EOF
chmod +x "$hook"

echo "build-hook = $hook" >> "$test_nix_conf"
restartDaemon

status=0
# shellcheck disable=SC2016
timeout 100 nix-build --no-out-link -E '
  with import '"${config_nix}"';
  mkDerivation { name = "hook-no-reply"; buildCommand = "echo > $out"; }
' 2> "$TEST_ROOT/log" || status=$?

(( status != 0 && status < 124 )) || fail "the client ended with status $status: $(< "$TEST_ROOT/log")"
grepQuiet "unexpected EOF reading a line" "$TEST_ROOT/log"
grepQuietInverse "Nix crashed" "$TEST_ROOT/log"

hookPid=$(< "$pidFile")
for _ in $(seq 20); do
    kill -0 "$hookPid" 2> /dev/null || break
    sleep 1
done
if kill -0 "$hookPid" 2> /dev/null; then
    kill -KILL "$hookPid"
    fail "the hook is still running"
fi
