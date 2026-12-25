#!/usr/bin/env bash

# Builds that want the build hook at once share one, taking turns.

source common.sh

requireDaemonNewerThan "2.37.0pre20261225"
TODO_NixOS

# The machine matches no derivation, so the hook declines each and stays.
# shellcheck disable=SC2016
timeout 200 nix-build --max-jobs 6 --no-out-link -vvv \
    --builders "$TEST_ROOT/nosuchstore nosuchsystem - 1 1" -E '
  with import '"${config_nix}"';
  map (n: mkDerivation {
    name = "shared-hook-${toString n}";
    buildCommand = "echo > $out";
  }) [ 1 2 3 4 5 6 ]
' 2> "$TEST_ROOT/log" || fail "the build failed: $(< "$TEST_ROOT/log")"

starts=$(grep -c "starting build hook '" "$TEST_ROOT/log")
[[ $starts -eq 1 ]] || fail "expected one hook start, got $starts"
[[ $(grep -c "hook reply is 'decline'" "$TEST_ROOT/log") -eq 6 ]]
