#!/usr/bin/env bash

# The log limit of a build is reached at the same moment as the Ctrl-C.

source common.sh
source worst-ctrlc-common.sh

# One round per line: how both meet, the milliseconds in between, and what the
# other builds do when one fails.
#
# In `ctrlc-first` and `limit-first` the client is stopped (SIGSTOP) until the
# builders have filled all pipes. When it goes on, its next read crosses the
# limit, and the Ctrl-C is already there or comes this much later.
# In `free-running` nobody is stopped: the builders begin to print, and the
# Ctrl-C comes this much later.
plan=(
    ctrlc-first:0:keep-going
    limit-first:0:keep-going
    limit-first:5:keep-going
    limit-first:15:keep-going
    limit-first:30:keep-going
    limit-first:60:keep-going
    limit-first:120:keep-going
    limit-first:400:keep-going
    free-running:20:keep-going
    free-running:40:keep-going
    ctrlc-first:0:stop
    limit-first:0:stop
    limit-first:15:stop
    limit-first:50:stop
    free-running:30:stop
)

makeMachine machine-fast
builders=$(machine machine-fast 4)

cat > "$TEST_ROOT/log-limit.nix" <<'NIX'
{ configNix, sync, rounds }:
with import configNix;
let
  build =
    name: buildCommand:
    mkDerivation {
      inherit buildCommand;
      name = "worst-ctrlc-${name}";
      WORST_CTRLC_BUILDER = sync;
    };
  # Waits for a sign and then prints as fast as it can. A line has 65 bytes, so
  # line 31 crosses a limit of 2000 bytes.
  noisy =
    round: k:
    build "r${round}-noisy-${k}" ''
      touch ${sync}/r${round}-started-${k}
      i=0
      while [ ! -e ${sync}/r${round}-go ]; do
        i=$((i + 1))
        if [ $i -ge 6000 ]; then exit 1; fi
        sleep 0.01
      done
      i=0
      while [ $i -lt 1000000 ]; do
        echo "noisy-${k} noisy noisy noisy noisy noisy noisy noisy noisy noisy..."
        i=$((i + 1))
        echo $i > ${sync}/r${round}-count-${k}
      done
      exit 1
    '';
  quiet =
    round:
    build "r${round}-quiet" ''
      touch ${sync}/r${round}-started-quiet
      sleep 60
      echo quiet > $out
    '';
  quick = round: build "r${round}-quick" "echo quick > $out";
in
builtins.concatMap (
  i:
  let
    round = toString i;
  in
  [
    (noisy round "1")
    (noisy round "2")
    (noisy round "3")
    (quiet round)
    (quick round)
  ]
) (builtins.genList (i: i) (rounds + 1))
NIX

instantiate "$TEST_ROOT/log-limit.nix" --arg rounds "${#plan[@]}"

# Round 0 is only this one build.
warmUp r0-quick

allStarted() {
    [[ -e $sync/r$round-started-1 && -e $sync/r$round-started-2 \
        && -e $sync/r$round-started-3 && -e $sync/r$round-started-quiet ]]
}

# Wait until the builders cannot print any more, because all pipes are full.
waitUntilFull() {
    local before='' counts i
    for (( i = 0; i < 100; i++ )); do
        sleep 0.2
        counts=$(cat "$sync/r$round-count-1" "$sync/r$round-count-2" "$sync/r$round-count-3" 2> /dev/null | tr '\n' ' ') || true
        if [[ $counts == [0-9]*' '[0-9]*' '[0-9]*' ' && $counts == "$before" ]]; then
            return 0
        fi
        before=$counts
    done
    return 1
}

roundsWithLimit=0
roundsWithBoth=0

for (( round = 1; round <= ${#plan[@]}; round++ )); do
    mark="round-$round"
    IFS=: read -r order pause others <<< "${plan[round - 1]}"
    roundFits || continue

    extra=()
    [[ $others != keep-going ]] || extra=(--keep-going)
    drvsOf "r$round-noisy-1" "r$round-noisy-2" "r$round-noisy-3" "r$round-quiet"
    startClient nix-store --realise "${drvs[@]}" "${options[@]}" "${extra[@]}" \
        --max-build-log-size 2000 --builders "$builders"
    waitFor 30 allStarted || wrong "the builds did not start"

    if [[ $order != free-running ]]; then
        kill -STOP "$client" || true
        touch "$sync/r$round-go"
        waitUntilFull || wrong "the builders never filled the pipes"
    fi
    tooLate=no
    clock
    wentOnAt=$now
    case $order in
        ctrlc-first)
            ctrlC || tooLate=yes
            kill -CONT "$client" || true
            when=already-there
            ;;
        limit-first)
            kill -CONT "$client" || true
            sleepMs "$pause"
            ctrlC || tooLate=yes
            when=$(( pressedAt - wentOnAt ))ms-later
            ;;
        free-running)
            touch "$sync/r$round-go"
            sleepMs "$pause"
            ctrlC || tooLate=yes
            when=$(( pressedAt - wentOnAt ))ms-later
            ;;
    esac
    waitForClient 15

    # The builds whose limit was noticed. The client says it only with `-vvv`.
    limitHit=$(command grep -o "r$round-noisy-[0-9]*\.drv' killed after writing more than 2000 bytes of log output" "$log" \
        | sort -u | wc -l) || true
    if command grep '^ *error' "$log" | tail -n 1 | grepQuiet "interrupted by the user"; then
        lastWords=interrupted
    else
        lastWords=build-failed
    fi

    if [[ $others == keep-going ]]; then
        # The quiet build still runs, so only the Ctrl-C can have ended the client.
        [[ $tooLate == no ]] || wrong "the client ended before the Ctrl-C, although one build takes a minute"
        checkInterrupted
    elif [[ $exitStatus -ne 1 ]]; then
        # Here the first failure ends the client too, perhaps before the Ctrl-C.
        wrong "exit status $exitStatus instead of 1"
    fi

    # What is shown and what is in the log file stays below the limit.
    mostShown=0
    mostKept=0
    for k in 1 2 3; do
        shown=$(command grep -c "^noisy-$k noisy" "$log") || true
        (( shown <= mostShown )) || mostShown=$shown
        atMost 30
        if kept=$(timeout -k 5 "$limit" nix-store --read-log "${drvOf[r$round-noisy-$k]}" --store "$cstore" 2> "$TEST_ROOT/read-log" | wc -l); then
            (( kept <= mostKept )) || mostKept=$kept
        elif (( shown > 0 )); then
            wrong "the client showed $shown lines of the noisy build $k, but its log cannot be read: $(tail -n 1 "$TEST_ROOT/read-log" | cut -c 1-200)"
        fi
    done
    if [[ $code == in-process ]] && (( mostShown > 40 || mostKept > 40 )); then
        wrong "the limit did not hold: $mostShown lines shown, $mostKept lines kept, 31 lines cross the limit"
    fi

    checkLeftovers
    nextBuild "r$round-quick"
    checkOutputs "r$round-quiet" "r$round-quick"

    result "$mark $order others=$others ctrl-c=$when too-late=$tooLate" \
        "limit-hit=$limitHit-of-3 last-words=$lastWords lines-shown=$mostShown lines-kept=$mostKept $after $next"
    if (( limitHit > 0 )); then
        roundsWithLimit=$(( roundsWithLimit + 1 ))
        [[ $lastWords != interrupted ]] || roundsWithBoth=$(( roundsWithBoth + 1 ))
    fi
done

mark=end
result "rounds where the limit was noticed: $roundsWithLimit, and the Ctrl-C ended the client: $roundsWithBoth"
if [[ $code == hook ]]; then
    result "the hook does not count the log of ssh-ng builds, so no round can notice the limit"
elif (( roundsWithBoth == 0 )); then
    wrong "no round had both, so this test showed nothing"
fi

finish
