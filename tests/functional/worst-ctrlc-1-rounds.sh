#!/usr/bin/env bash

# Ctrl-C at 15 different moments, while 12 builds on two machines with four
# slots each are in all stages at once.

source common.sh
source worst-ctrlc-common.sh

# When Ctrl-C is pressed, in milliseconds after the start of the client.
delays=(100 300 500 800 1100 1400 1800 2200 2600 3000 3500 4000 4600 5300 6000)
rounds=${#delays[@]}

# A login to the first machine takes 0.4 seconds, so its builds queue for it.
# The upload lock of the second machine is held by somebody else for the first
# two seconds of a round, so its builds queue for that.
makeMachine machine-a "sleep 0.4"
makeMachine machine-b
builders="$(machine machine-a 4) ; $(machine machine-b 4)"
holdUntil=2000

names=(01 02 03 04 05 06 07 08 09 10 11 12)

# Every build has an input of its own, so that each has something to upload.
mkdir "$TEST_ROOT/inputs"
for name in "${names[@]}" 13; do
    head -c 24000000 /dev/urandom > "$TEST_ROOT/inputs/$name"
done

cat > "$TEST_ROOT/rounds.nix" <<'NIX'
{ configNix, sync, inputs, rounds }:
with import configNix;
let
  # How long the builds take. 13 is only for the build after the Ctrl-C.
  seconds = {
    "01" = "0.4";
    "02" = "0.4";
    "03" = "1.2";
    "04" = "1.2";
    "05" = "2.4";
    "06" = "2.4";
    "07" = "60";
    "08" = "60";
    "09" = "0.3";
    "10" = "0.3";
    "11" = "0.3";
    "12" = "60";
    "13" = "0.1";
  };
  bigInput = builtins.mapAttrs (
    k: _:
    builtins.path {
      path = "${inputs}/${k}";
      name = "worst-ctrlc-input-${k}";
    }
  ) seconds;
  build =
    round: k:
    mkDerivation {
      name = "worst-ctrlc-r${round}-${k}";
      WORST_CTRLC_BUILDER = sync;
      input = bigInput.${k};
      buildCommand = ''
        touch ${sync}/r${round}-started-${k}
        sleep ${seconds.${k}}
        cat $input > $out
        echo build ${k} of round ${round} >> $out
        touch ${sync}/r${round}-ended-${k}
      '';
    };
in
builtins.concatMap (round: map (build (toString round)) (builtins.attrNames seconds)) (
  builtins.genList (i: i) (rounds + 1)
)
NIX

instantiate "$TEST_ROOT/rounds.nix" --argstr inputs "$TEST_ROOT/inputs" --arg rounds "$rounds"

# Round 0 is only this one build.
warmUp r0-13

# Sets `n`.
countFiles() { # PREFIX
    local file
    n=0
    for file in "$1"*; do
        [[ ! -e $file ]] || n=$(( n + 1 ))
    done
}

stageNames=(not-started waits-for-slot waits-for-login logs-in waits-for-upload-lock uploads
    builds registers copies-back finished)
declare -A inStage roundsWith
for stage in "${stageNames[@]}"; do
    roundsWith[$stage]=0
done

# In which stage was each of the 12 builds? From what the client had said when
# Ctrl-C was pressed. The old code logs in first and says `building` then.
# Sets `stages` and `underWay`.
countStages() { # STARTED ENDED
    local waiting accepted connecting locking uploading copying finished stage
    waiting=$(seen "^waiting for a machine to build ")
    accepted=$(seen "^building '.*' on 'ssh-ng:")
    connecting=$(seen "^connecting to 'ssh-ng:")
    locking=$(seen "^waiting for the upload lock to 'ssh-ng:")
    uploading=$(seen "^copying dependencies to 'ssh-ng:")
    copying=$(seen "^copying outputs from 'ssh-ng:")
    finished=$(seen "\(remote\|hook\) build done$")

    inStage[not-started]=$(( ${#names[@]} - (accepted > connecting ? accepted : connecting) ))
    inStage[waits-for-slot]=$(( waiting < inStage[not-started] ? waiting : inStage[not-started] ))
    inStage[not-started]=$(( inStage[not-started] - inStage[waits-for-slot] ))
    inStage[waits-for-login]=$(( accepted - connecting ))
    inStage[logs-in]=$(( connecting - locking ))
    inStage[waits-for-upload-lock]=$(( locking - uploading ))
    inStage[uploads]=$(( uploading - $1 ))
    inStage[builds]=$(( $1 - $2 ))
    inStage[registers]=$(( $2 - copying ))
    inStage[copies-back]=$(( copying - finished ))
    inStage[finished]=$finished

    stages=
    for stage in "${stageNames[@]}"; do
        (( inStage[$stage] >= 0 )) || inStage[$stage]=0
        (( inStage[$stage] == 0 )) || roundsWith[$stage]=$(( roundsWith[$stage] + 1 ))
        stages+=" $stage=${inStage[$stage]}"
    done
    underWay=$(( ${#names[@]} - inStage[not-started] - inStage[waits-for-slot] - finished ))
}

doneRounds=0
busyRounds=0
slowest=0
slowestRound=

for (( round = 1; round <= rounds; round++ )); do
    mark="round-$round"
    delay=${delays[round - 1]}
    roundFits || continue

    cleanMachines
    holdLock "$(lockFile machine-b).upload-lock"
    drvsOf "${names[@]/#/r$round-}"
    startClient nix-store --realise "${drvs[@]}" "${options[@]}" --builders "$builders"
    if (( delay > holdUntil )); then
        sleepUntil "$holdUntil"
        releaseLock
    fi
    sleepUntil "$delay"

    countFiles "$sync/r$round-started-"
    started=$n
    countFiles "$sync/r$round-ended-"
    ended=$n
    ctrlC || wrong "the client ended before the Ctrl-C, although some builds take a minute"
    if (( round % 3 == 0 )); then
        waitForClient 15 100
    else
        waitForClient 15
    fi
    releaseLock
    checkInterrupted
    checkLeftovers
    countStages "$started" "$ended"

    checkOutputs "${names[@]/#/r$round-}"
    complete=$valid

    # Two of the interrupted builds and a new one.
    again=("r$round-01" "r$round-02" "r$round-13")
    nextBuild "${again[@]}"
    checkOutputs "${again[@]}"

    result "$mark ctrl-c-at=${delay}ms $after complete-outputs=$complete $next |$stages"
    doneRounds=$(( doneRounds + 1 ))
    (( underWay == 0 )) || busyRounds=$(( busyRounds + 1 ))
    if (( endedAfter > slowest )); then
        slowest=$endedAfter
        slowestRound=$round
    fi
done

mark=end
summary=
for stage in "${stageNames[@]}"; do
    summary+=" $stage=${roundsWith[$stage]}"
done
result "rounds=$doneRounds of $rounds, slowest end: ${slowest}ms in round $slowestRound"
result "rounds with at least one build in this stage:$summary"

# Otherwise the rounds say nothing.
(( busyRounds >= 3 )) || wrong "only $busyRounds rounds had a build under way when Ctrl-C was pressed"

finish
