#!/usr/bin/env bash

# All machines but one are broken, each in another way. Everything is built on the one that
# works, and each broken machine is tried only once.

source common.sh
source worst-strange-common.sh

machine greeting <<'EOF'
echo "Welcome to strange. Have a nice day."
exec nix-daemon "$@"
EOF
machine no-account <<'EOF'
echo "This account is currently not available."
exit 1
EOF
machine disk-full <<'EOF'
echo "strange-machine: the disk is full" >&2
exit 3
EOF
machine zeros <<'EOF'
head -c 64 /dev/zero
EOF
machine cut <<'EOF'
exec > >(exec dd bs=1 count="$((10#${0##*-}))" status=none)
exec nix-daemon "$@"
EOF
ln -s cut "$machines/cut-00000"
ln -s cut "$machines/cut-00012"
ln -s cut "$machines/cut-00100"
machine prompt <<'EOF'
printf 'Password: '
cat > /dev/null
EOF
# Many builds wait for this one, and it needs some time to fail.
machine slow-to-fail <<'EOF'
sleep 4
EOF

broken=(greeting no-account disk-full zeros cut-00000 cut-00012 cut-00100 prompt slow-to-fail)
builders="$(uri not-there) - - 1 5 ; $(uri slow-to-fail) - - 4 100 ; $(uri good) - - 2 1"
for name in "${broken[@]}"; do
    [[ $name == slow-to-fail ]] || builders+=" ; $(uri "$name") - - 1 5"
done
builds=()
for i in $(seq 10 29); do
    builds+=("cluster-$i")
done
build 200 "${builds[@]}"
result "20 builds, 10 broken machines, one that works: status $status, $seconds s," \
    "built on the one that works: $(timesUsed good)"
checkClient cluster
[[ $status -eq 0 ]] || wrong "cluster: status $status"
for name in "${builds[@]}"; do
    isBuilt "$name" || wrong "cluster: $name is not built"
done
for name in "${broken[@]}"; do
    result "$name: tried $(timesUsed "$name") times, $(reason "$name")"
    [[ $(timesUsed "$name") -le 1 ]] || wrong "$name: tried more than once"
done
result "not-there: $(reason not-there)"

endTest
