#!/usr/bin/env bash

# Two hundred tiny builds on machines with twenty slots together: how long they take,
# how much memory the client needs and how many programs it starts. No time is
# promised. Only missing builds and more builds than slots are a failure.

source worst-busy-common.sh

[[ -r /proc/stat ]] || skipTest "The numbers come from /proc"

builds=200
machines=4
slots=5

cat > "$TEST_ROOT/many.nix" <<'NIX'
{ configNix, events, round, builds }:
with import configNix;
map (k: mkDerivation {
  name = "worst-busy-${round}-${k}";
  buildCommand = ''
    echo "$(date +%s%3N) 1 ${k}" >> ${events}
    echo ${k} > $out
    echo "$(date +%s%3N) -1 ${k}" >> ${events}
  '';
}) (builtins.genList (k: toString (k + 1)) builds)
NIX

# The different `priority` only gives every machine slots of its own.
builders=
for ((m = 1; m <= machines; m++)); do
    builders+="ssh-ng://localhost?priority=$m&remote-program=$bin/nix-daemon - - $slots 1 ; "
done

# $1: directory. $2: limit for the time in seconds. $3...: more options.
realise() {
    local - dir=$1 limit=$2 drvs
    set +x
    shift 2
    mapfile -t drvs < "$dir/drvs"
    "$BASH" worst-busy-measure.sh "$dir" "$limit" \
      nix-store --store "$clientStore" --realise "${drvs[@]}" --builders "$builders" -j0 "$@"
}

# $1: name of the round. $2: limit for the time in seconds. $3...: more options.
measure() {
    local round=$1 limit=$2 dir="$TEST_ROOT/$1" status=0
    local start most onOne ran different known waiting perSecond
    shift 2

    mkdir "$dir"
    touch "$dir/events"
    nix-instantiate "$TEST_ROOT/many.nix" \
      --argstr configNix "$config_nix" --argstr events "$dir/events" \
      --argstr round "$round" --arg builds "$builds" \
      --store "$clientStore" > "$dir/drvs" 2> "$dir/instantiate.log"
    [[ $(wc -l < "$dir/drvs") -eq $builds ]]

    : > "$TEST_ROOT/started"
    start=$(now)
    realise "$dir" "$limit" "$@" || status=$?

    most=$(mostAtOnce "$dir/events")
    ran=$(howManyStarts "$dir/events")
    different=$(awk '$2 == 1 { print $3 }' "$dir/events" | sort -u | wc -l)
    waiting=$(command grep -c 'waiting for a machine to build' "$dir/client.log" || true)

    # The client's log says which build went to which machine.
    sed -n "s/^building '.*-\([0-9]*\)\.drv' on '.*[?]priority=\([0-9]*\)&.*/\1 \2/p" \
        "$dir/client.log" > "$dir/machines"
    known=$(cut -d ' ' -f 1 "$dir/machines" | sort -u | wc -l)
    onOne=$(inOrder "$dir/events" | awk -v machines="$dir/machines" '
        BEGIN { while ((getline line < machines) > 0) { split(line, part, " "); machine[part[1]] = part[2] } }
        { m = machine[$3]; n[m] += $2; if (m != "" && n[m] > most) most = n[m] }
        END { print most + 0 }')

    perSecond=$(awk -v start="$start" '
        $2 == 1 { s = int(($1 - start) / 1000); n[s]++; if (s > last) last = s }
        END { for (s = 0; s <= last; s++) if (s in n) printf "%d:%d ", s, n[s] }' "$dir/events")

    result "$round: code=$(whichCode) exit=$status $(< "$dir/measured")"
    result "$round: helper-programs=$(howOften nix) connections=$(howOften nix-daemon) lines-about-waiting=$waiting"
    result "$round: most-at-once=$most slots=$((machines * slots)) most-on-one-machine=$onOne slots-of-one=$slots builds-with-known-machine=$known"
    result "$round: builds started in each second (second:builds) $perSecond"

    [[ $status -ne 124 && $status -ne 137 ]] || fail "$round: not done after $limit seconds, $ran of $builds builds were started"
    [[ $status -eq 0 ]] || fail "$round: the client ended with status $status"
    [[ $most -le $((machines * slots)) ]] || fail "$round: $most builds ran at once on $((machines * slots)) slots"
    [[ $onOne -le $slots ]] || fail "$round: $onOne builds ran at once on a machine with $slots slots"
    [[ $ran -eq $builds && $different -eq $builds ]] || fail "$round: $ran builds were started, $different different ones"
    # Without the machines, the check of the slots of one machine would say nothing.
    [[ $known -eq $builds ]] || fail "$round: the log names the machine of only $known of $builds builds"
    checkOutputs "$dir/client.out" "$builds"
}

# As everybody uses it: a build that finds no free slot looks again after 5 seconds.
measure poll5 300
# The same with 1 second.
measure poll1 200 --option build-poll-interval 1
