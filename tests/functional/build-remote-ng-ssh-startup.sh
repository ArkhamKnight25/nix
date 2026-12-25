#!/usr/bin/env bash

# With a real host name, the client starts `ssh` and waits for its login. A slow
# login does not hold up other builds, and a refused one is passed over.

source common.sh
source build-remote-ng-common.sh

# Stands in for `ssh`. Nix also asks it with `-O` for a running master.
makeMachine ssh <<'SH'
if [ "$1" = -O ]; then exit 255; fi
host=$1
printf '%s\n' "$@" > "$sync/args-$host"
env > "$sync/env-$host"
touch "$sync/started-$host"
case $host in
    refuses)
        echo "Permission denied (publickey)." >&2
        exit 255
        ;;
    slow)
        waitFor release
        ;;
esac
while [ "$1" != -- ]; do shift; done
shift
echo started
exec "$@"
SH

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
map (k: mkDerivation {
  name = "remote-ng-ssh-startup-${k}";
  buildCommand = "echo ${k} > $out";
}) [ "a" "b" ]
NIX

export DISPLAY=:99 SSH_ASKPASS="$TEST_ROOT/no-such-askpass" NIX_SSHOPTS="-oSendEnv=FROM_THE_TEST"

# The better machines come first: one build ends up at `slow`, one at `fast`.
startClient --builders "ssh-ng://refuses - - 1 3 ; ssh-ng://slow - - 1 2 ; ssh-ng://fast - - 1 1"
waitUntil logged 1 "building derivation '.*-remote-ng-ssh-startup-[ab].drv': done"
waitUntil marked 1 started-slow
grepQuiet "building '.*' on 'ssh-ng://fast'" "$log"
grepQuietInverse "building '.*' on 'ssh-ng://slow'" "$log"

touch "$sync/release"
finishClient 0
checkOutputs 2
grepQuiet "building '.*' on 'ssh-ng://slow'" "$log"
grepQuiet "cannot build on 'ssh-ng://refuses'" "$log"
grepQuiet "failed to start SSH connection to 'refuses'" "$log"
grepQuiet "Permission denied (publickey)." "$log"
noHelper

# No window may pop up to ask for a password while other builds go on.
grepQuietInverse "^DISPLAY=" "$sync/env-fast"
grepQuietInverse "^SSH_ASKPASS=" "$sync/env-fast"
grepQuiet -x -e "-oSendEnv=FROM_THE_TEST" "$sync/args-fast"
grepQuiet -x -e "--stdio" "$sync/args-fast"

# If all of them refuse, there is no machine.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
mkDerivation {
  name = "remote-ng-ssh-startup-refused";
  buildCommand = "echo > $out";
}
NIX
runClient 100 --builders "ssh-ng://refuses - - 1 1"
grepQuiet "failed to start SSH connection to 'refuses'" "$log"
noHelper
