#!/usr/bin/env bash

# One of two programs is killed while its builds have all slots of the machine. Its
# builds stop, its slots go to the other program, and the same builds work again
# later.

source worst-busy-common.sh

slots=3
dir="$TEST_ROOT/killed"
mkdir "$dir"
touch "$dir/events"

# The builds of program `a` keep their slots until the file `release` exists.
cat > "$TEST_ROOT/killed-client.nix" <<'NIX'
{ configNix, dir, who }:
with import configNix;
map (k: mkDerivation {
  name = "worst-busy-killed-${who}-${k}";
  buildCommand = ''
    echo $$ > ${dir}/pid-${who}-${k}
    echo "$(date +%s%3N) 1 ${who}-${k}" >> ${dir}/events
    i=0
    while [ ${who} = a ] && [ ! -e ${dir}/release ]; do
      i=$((i + 1))
      if [ $i -ge 1200 ]; then exit 1; fi
      sleep 0.1
    done
    echo ${who}-${k} > $out
    echo "$(date +%s%3N) -1 ${who}-${k}" >> ${dir}/events
  '';
}) [ "1" "2" "3" ]
NIX

startProgram() {
    local who=$1
    timeout -k 10 100 nix-build "$TEST_ROOT/killed-client.nix" \
      --argstr configNix "$config_nix" --argstr dir "$dir" --argstr who "$who" \
      --store "$clientStore" --builders "ssh-ng://localhost - - $slots 1" -j0 \
      --no-out-link > "$dir/$who.out" 2> "$dir/$who.log" &
    client=$!
    clients+=("$client")
}

hasLines() {
    [[ $(command grep -c "$1" "$2" || true) -ge $3 ]]
}

startProgram a
a=$client
waitUntil 60 hasLines ' 1 a-' "$dir/events" 3 || fail "the builds of the first program did not start"
startProgram b
b=$client
waitUntil 60 hasLines "waiting for a machine to build" "$dir/b.log" 3 \
    || fail "the builds of the second program do not wait for a slot"

killed=$(now)
kill -KILL -- "-$a"
wait "$a" || true

# A build that was killed cannot write down its own end.
noteTheDead() {
    local k alive=0
    for k in 1 2 3; do
        [[ ! -e $dir/dead-$k ]] || continue
        if kill -0 "$(< "$dir/pid-a-$k")" 2> /dev/null; then
            alive=$((alive + 1))
        else
            touch "$dir/dead-$k"
            echo "$(now) -1 a-$k" >> "$dir/events"
        fi
    done
    [[ $alive -eq 0 ]]
}
stopped=yes
waitUntil 60 noteTheDead || stopped=no

status=0
wait "$b" || status=$?
clients=()

result "code=$(whichCode) builds-of-the-killed-program-stopped=$stopped other-program: exit=$status"
result "most-at-once=$(mostAtOnce "$dir/events") slots=$slots (more is possible for a moment, right after the kill)"
inOrder "$dir/events" | awk -v killed="$killed" '
    $2 == -1 && $3 ~ /^a-/ { gone = $1 }
    $2 == 1 && $3 ~ /^b-/ && !first { first = $1 }
    END {
        if (gone) printf "the builds of the killed program were gone after %.1f s\n", (gone - killed) / 1000
        if (first) printf "the other program got its first slot after %.1f s\n", (first - killed) / 1000
    }' > "$dir/summary"
while read -r line; do
    result "$line"
done < "$dir/summary"

[[ $stopped == yes ]] || fail "builds of the killed program still run on the machine after a minute"
[[ $status -eq 0 ]] || fail "the other program ended with status $status"
checkOutputs "$dir/b.out" 3

# The killed program left no lock behind that stops the same builds.
touch "$dir/release"
startProgram a
status=0
wait "$client" || status=$?
clients=()
result "the builds of the killed program, started again: exit=$status"
[[ $status -eq 0 ]] || fail "the builds of the killed program do not work any more"
checkOutputs "$dir/a.out" 3
