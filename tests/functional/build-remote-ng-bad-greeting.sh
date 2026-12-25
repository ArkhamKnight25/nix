#!/usr/bin/env bash

# Whatever comes instead of a proper greeting, the client says so and goes on to
# the next machine.

source common.sh
source build-remote-ng-common.sh

# Numbers have eight bytes, with the lowest first. The greeting is a magic number
# and then the version, whose major part is in the second byte.
magic='oixd\0\0\0\0'

# These three end only after the client has sent its own greeting of two numbers.
makeMachine silent <<'SH'
dd bs=1 count=16 > /dev/null 2>&1
SH
# Shorter than a number.
makeMachine short <<'SH'
dd bs=1 count=16 > /dev/null 2>&1
printf hi
SH
makeMachine half <<SH
dd bs=1 count=16 > /dev/null 2>&1
printf '$magic'
SH
# Such as the message of the day.
makeMachine chatty <<'SH'
printf 'Welcome!\nHave a lot of fun.\n'
exec cat > /dev/null
SH
makeMachine wrong-magic <<'SH'
printf '\001\0\0\0\0\0\0\0'
exec cat > /dev/null
SH
makeMachine too-new <<SH
printf '$magic\\000\\002\\0\\0\\0\\0\\0\\0'
exec cat > /dev/null
SH
makeMachine too-old <<SH
printf '$magic\\005\\001\\0\\0\\0\\0\\0\\0'
exec cat > /dev/null
SH
# Greets like version 1.32 and then talks nonsense.
makeMachine confused <<SH
printf '$magic\\040\\001\\0\\0\\0\\0\\0\\0'
printf 'nonsense, and more nonsense'
exec cat > /dev/null
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
{ tag }:
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-bad-greeting-${tag}";
  buildCommand = "echo > $out";
}
NIX

names=(silent short chatty wrong-magic half too-new too-old confused)
machines=
for name in "${names[@]}"; do
    machines+="ssh-ng://localhost?remote-program=$name - - 1 2 ; "
done

checkErrors() {
    local name
    for name in "${names[@]}"; do
        [[ $(grep -c "cannot build on 'ssh-ng://localhost?remote-program=$name'" "$log") -eq 1 ]]
    done
    # From `silent`, `short` and `half`.
    [[ $(grep -c "Nix daemon disconnected unexpectedly" "$log") -eq 3 ]]
    grepQuiet "protocol mismatch, got 'Welcome!" "$log"
    grepQuiet "nix-daemon protocol mismatch from" "$log"
    grepQuiet "Nix daemon protocol version not supported" "$log"
    grepQuiet "the Nix daemon version is too old" "$log"
    grepQuiet "got unknown message type" "$log"
    noHelper
    cat "$sync"/pids-* > "$TEST_ROOT/all-pids"
    waitUntil gone "$TEST_ROOT/all-pids"
}

runClient 0 --argstr tag good --builders "${machines}ssh-ng://localhost - - 1 1"
checkErrors
checkOutputs 1
[[ $(grep -c "building '.*' on '" "$log") -eq 1 ]]
grepQuiet "building '.*' on 'ssh-ng://localhost'" "$log"

# Without a good machine, the build fails, but only after all have been tried.
runClient 100 --argstr tag bad --builders "$machines"
checkErrors
grepQuiet "Unable to build with a primary store that isn't a local store" "$log"
