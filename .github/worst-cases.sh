#!/usr/bin/env bash
# Temporary: run one group of the worst-case tests, and print what they saw.
#
#   .github/worst-cases.sh GROUP CODE      CODE is branch, before or no-fix
set -euo pipefail

group=$1
code=$2
log=${RUNNER_TEMP:-/tmp}/worst-$group.log
: > "$log"
status=0

# Every `worst-GROUP-*.sh` is a test, except for the parts they share.
tests=()
for file in tests/functional/worst-"$group"-*.sh; do
    case $file in
    *'*'* | *-common.sh | *-measure.sh) ;;
    *) tests+=("$(basename "$file" .sh)") ;;
    esac
done

if [[ ${#tests[@]} -gt 0 ]]; then
    # The list in the repository stays as it is, so that the normal CI does not run them.
    printf "      '%s.sh',\n" "${tests[@]}" > "${RUNNER_TEMP:-/tmp}/list"
    sed -i "/^ *'why-depends\.sh',\$/r ${RUNNER_TEMP:-/tmp}/list" tests/functional/meson.build
    git add tests/functional
    [[ $(grep -c "'worst-$group-" tests/functional/meson.build) -eq ${#tests[@]} ]]

    names=$(printf '"%s" ' "${tests[@]}")
    nix build -L --no-link --impure --expr '
      let
        flake = builtins.getFlake ("git+file://" + toString ./.);
      in
      flake.packages.x86_64-linux.nix-functional-tests.overrideAttrs (old: {
        dontAddTimeoutMultiplier = true;
        mesonCheckFlags = (old.mesonCheckFlags or [ ]) ++ [
          "--verbose"
          "--num-processes" "1"
          "--timeout-multiplier" "4"
          '"$names"'
        ];
      })' 2>&1 | tee -a "$log" || status=$?
fi

suffix=
if [[ $group == disk && $code == before ]]; then suffix=_before; fi
case $group in
busy) nixos=(worstBusy) ;;
ctrlc) nixos=(worstCtrlC) ;;
dies) nixos=(worstDies worstDies_noAlive) ;;
disk) nixos=("worstDiskFull$suffix" "worstDiskDaemon$suffix") ;;
network) nixos=(worstNetworkDeadMachines worstNetworkSharedConnection worstNetworkSocketOption) ;;
*) nixos=() ;;
esac

for name in "${nixos[@]}"; do
    nix build -L --no-link ".#hydraJobs.tests.$name" 2>&1 | tee -a "$log" || status=$?
done

echo "=== All results: $group, $code"
grep -o 'RESULT .*' "$log" | awk '!seen[$0]++' | tee "${RUNNER_TEMP:-/tmp}/results.txt" || true
{
    echo "### $group, $code: exit status $status"
    echo '```'
    cat "${RUNNER_TEMP:-/tmp}/results.txt"
    echo '```'
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

# A skipped test is green for Meson, but it has no result.
if [[ ! -s ${RUNNER_TEMP:-/tmp}/results.txt ]]; then
    echo "no results at all"
    status=1
fi
exit "$status"
