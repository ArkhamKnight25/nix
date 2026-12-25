#!/usr/bin/env bash

# Every byte of a build's output gets into the log: very long and empty lines,
# many lines, and text that is not ASCII or not even valid.

source common.sh
source build-remote-ng-common.sh

# Not the test's store, where the machine writes its own copy of the log.
store="$TEST_ROOT/client"

{
    printf 'gr\303\274n, \346\274\242\345\255\227, \360\237\214\215\n'
    printf 'not UTF-8: \377\376\200\n'
    printf '\n\n  indented\ttext  \n'
    printf '%%s %%d \\n "quoted" {"json": true}\n'
    head -c 1000000 /dev/zero | tr '\0' x
    echo
    seq 20000
} > "$TEST_ROOT/lines"
# This last line has no end.
printf 'the last line' > "$TEST_ROOT/last-line"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-log-lines";
  lines = ./lines;
  last = ./last-line;
  buildCommand = "cat $lines $last; echo > $out";
}
NIX

runClient 0 --builders "ssh-ng://localhost - - 1 1"
checkOutputs 1
noHelper

nix log --store "$store" "$(nix-instantiate "$TEST_ROOT/test.nix" --store "$store")" > "$TEST_ROOT/build-log"
{ cat "$TEST_ROOT/lines" "$TEST_ROOT/last-line"; echo; } | cmp - "$TEST_ROOT/build-log"

# The client has shown it too.
[[ $(LC_ALL=C tr -cd x < "$log" | wc -c) -ge 1000000 ]]
grepQuiet -a "^20000$" "$log"
grepQuiet -a "^the last line$" "$log"
