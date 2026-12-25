#!/usr/bin/env bash

# 24 builds share three machines with 4, 3 and 1 slots. No machine ever gets more
# builds than it has slots, and all slots are used.

source common.sh
source build-remote-ng-common.sh

for slots in 4 3 1; do
    mkdir -p "$sync/machine-$slots/running"
    # Tells the builds in `$NIX_BUILD_CORES` where they are.
    makeMachine "slots-$slots" "cores = $slots" <<'SH'
exec nix-daemon "$@"
SH
done

# A build only ends after its machine has been full.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
builtins.genList (k: mkDerivation {
  name = "remote-ng-slots-${toString k}";
  buildCommand = ''
    machine=${sync}/machine-$NIX_BUILD_CORES
    echo > $machine/running/$name
    i=0
    while true; do
      set -- $machine/running/*
      if [ $# -gt $NIX_BUILD_CORES ]; then echo "$*" >> $machine/overfull; fi
      if [ $# -eq $NIX_BUILD_CORES ]; then echo > $machine/full; fi
      if [ -e $machine/full ]; then break; fi
      i=$((i + 1))
      if [ $i -ge 1500 ]; then echo "$machine was never full"; exit 1; fi
      sleep 0.1
    done
    sleep 0.2
    rm $machine/running/$name
    echo ${toString k} > $out
  '';
}) 24
NIX

machine() {
    echo "ssh-ng://localhost?remote-program=slots-$1 - - $1 1"
}
runClient 0 --builders "$(machine 4) ; $(machine 3) ; $(machine 1)"
checkOutputs 24
for slots in 4 3 1; do
    [[ -e $sync/machine-$slots/full ]]
    [[ ! -e $sync/machine-$slots/overfull ]] || fail "too many at once: $(< "$sync/machine-$slots/overfull")"
    grepQuiet "building '.*' on 'ssh-ng://localhost?remote-program=slots-$slots'" "$log"
done
[[ $(grep -c "building '.*' on 'ssh-ng://localhost" "$log") -eq 24 ]]
noHelper
