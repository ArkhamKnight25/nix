#!/usr/bin/env bash

# Two programs want the same machine, which has three slots. It never runs more than
# three builds at once, what both programs want is built once, and both finish.

source worst-busy-common.sh

slots=3

cat > "$TEST_ROOT/two-clients.nix" <<'NIX'
{ configNix, events, round, who, own }:
with import configNix;
let
  build = name: mkDerivation {
    name = "worst-busy-${round}-${name}";
    buildCommand = ''
      echo "$(date +%s%3N) 1 ${name}" >> ${events}
      sleep 1
      echo ${name} > $out
      echo "$(date +%s%3N) -1 ${name}" >> ${events}
    '';
  };
in
[ (build "both-1") ]
++ builtins.genList (k: build "${who}-${toString (k + 1)}") own
++ [ (build "both-2") ]
NIX

# $1: name of the round. $2: how many builds only one of the programs wants, for each
# of them; two more are wanted by both. $3: seconds between the starts of the two.
twoPrograms() {
    local round=$1 own=$2 delay=$3 dir="$TEST_ROOT/$1"
    local start who client status line statuses=() most ran total=$((2 * $2 + 2))

    mkdir "$dir"
    touch "$dir/events"

    start=$(now)
    for who in a b; do
        timeout -k 10 120 nix-build "$TEST_ROOT/two-clients.nix" \
          --argstr configNix "$config_nix" --argstr events "$dir/events" \
          --argstr round "$round" --argstr who "$who" --arg own "$own" \
          --store "$clientStore" --builders "ssh-ng://localhost - - $slots 1" -j0 \
          --no-out-link > "$dir/$who.out" 2> "$dir/$who.log" &
        clients+=("$!")
        sleep "$delay"
    done
    for client in "${clients[@]}"; do
        status=0
        wait "$client" || status=$?
        statuses+=("$status")
    done
    clients=()

    most=$(mostAtOnce "$dir/events")
    ran=$(howManyStarts "$dir/events")
    result "$round: code=$(whichCode) exit=${statuses[*]} most-at-once=$most slots=$slots builds=$total started=$ran"

    # How the two programs shared the machine. Being slow or unfair is no failure.
    inOrder "$dir/events" | awk -v start="$start" -v slots="$slots" '
        { split($3, part, "-"); who = part[1] }
        $2 == 1 {
            begin[$3] = $1
            starts[who, ++count[who]] = $1
            if (!(who in first)) first[who] = $1
            if (!firstOfAll) firstOfAll = $1
        }
        $2 == -1 { busy += $1 - begin[$3]; last[who] = $1; lastOfAll = $1 }
        END {
            split("a b", programs, " ")
            for (i = 1; i <= 2; i++) {
                who = programs[i]
                printf "program %s: first own build after %.1f s, last one done after %.1f s\n", \
                    who, (first[who] - start) / 1000, (last[who] - start) / 1000
            }
            for (k = 1; k <= count["b"]; k++)
                if (starts["b", k] < starts["a", count["a"]]) early++
            printf "%d of the %d own builds of b started before the last one of a\n", early, count["b"]
            if (lastOfAll > firstOfAll)
                printf "the slots were in use for %d%% of the time\n", 100 * busy / (slots * (lastOfAll - firstOfAll))
        }' > "$dir/summary"
    while read -r line; do
        result "$round: $line"
    done < "$dir/summary"

    [[ ${statuses[*]} == "0 0" ]] || fail "$round: the two programs ended with the statuses ${statuses[*]}"
    [[ $most -le $slots ]] || fail "$round: $most builds ran at once on a machine with $slots slots"
    [[ $ran -eq $total ]] || fail "$round: $ran builds were started instead of $total"
    checkOutputs "$dir/a.out" $((own + 2))
    checkOutputs "$dir/b.out" $((own + 2))
}

twoPrograms together 8 0
twoPrograms later 6 1
