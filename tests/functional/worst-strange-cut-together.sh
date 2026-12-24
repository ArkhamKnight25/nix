#!/usr/bin/env bash

# Many machines die in the same client, each after another number of bytes. Each build has
# its own end, and the builds on a healthy machine do not notice.

source common.sh
source worst-strange-common.sh

recordAnswers strange-cut-99999

# Here the whole machine dies: `$$` is the number of the daemon.
machine cut <<'EOF'
exec > >(dd bs=1 count="$((10#${0##*-}))" status=none; kill -KILL $$ 2> /dev/null)
exec nix-daemon "$@"
EOF

# Spread over all answers, and each time at another place inside a number. A machine only
# gets the build that asks for it, so that every one of them is used.
count=48
numbers=()
builds=(healthy-1@healthy@10 healthy-2@healthy@10 healthy-3@healthy@10)
features=(healthy)
for i in $(seq 0 $((count - 1))); do
    number=$(printf '%05d' $((i * total / count / 8 * 8 + i % 8)))
    numbers+=("$number")
    builds+=("strange-cut-$number@cut-$number")
    features+=("cut-$number")
    ln -s cut "$machines/cut-$number"
    echo "$(uri "cut-$number") - - 1 2 cut-$number" >> "$TEST_ROOT/builders"
done
# The healthy machine can build everything, but it is slower.
echo "$(uri good) - - 8 1 $(IFS=,; echo "${features[*]}")" >> "$TEST_ROOT/builders"
useFeatures "${features[@]}"

builders="@$TEST_ROOT/builders"
buildArgs=(-k)
build 200 "${builds[@]}"
result "$count machines died in one client: status $status, $seconds s"
checkClient "$count machines died"

builtCount=0
for i in 1 2 3; do
    isBuilt "healthy-$i" || wrong "healthy-$i is not built, although its machine is healthy"
done
for number in "${numbers[@]}"; do
    name=strange-cut-$number
    built=$(yesNo isBuilt "$name")
    why=$(reason "cut-$number")
    result "N=$number: built $built, ${why:-no error}"
    if [[ $built == yes ]]; then
        builtCount=$((builtCount + 1))
    else
        [[ $((10#$number)) -ge $hello ]] || wrong "N=$number: not built on the other machine"
        [[ -n $why ]] || wrong "N=$number: no error that names the machine"
    fi
done
result "$builtCount of $count are built, the others have their own error"
[[ $builtCount -lt $count || $status -eq 0 ]] || wrong "everything is built, but the status is $status"
[[ $builtCount -eq $count || $status -ne 0 ]] || wrong "status 0, but not everything is built"

# As a user would, try the same again, on the healthy machine.
builders="$(uri good) - - 8 1 $(IFS=,; echo "${features[*]}")"
build 200 "${builds[@]}"
checkClient "next build"
[[ $status -eq 0 ]] || wrong "the next build does not work, status $status"
for number in "${numbers[@]}"; do
    isBuilt "strange-cut-$number" || wrong "N=$number: not built by the next build"
done
result "the same again on the healthy machine: status $status, $seconds s"

endTest
