#!/usr/bin/env bash

# Ctrl-C exactly when a stage of a remote build begins, or a moment later.

source common.sh
source worst-ctrlc-common.sh

makeMachine machine-fast
makeMachine machine-slow-login "sleep 30"

head -c 200000000 /dev/urandom > "$TEST_ROOT/big"

cat > "$TEST_ROOT/stages.nix" <<'NIX'
{ configNix, sync, big }:
with import configNix;
let
  build =
    name: args:
    mkDerivation (
      {
        name = "worst-ctrlc-${name}";
        WORST_CTRLC_BUILDER = sync;
      }
      // args
    );
  quick = name: build name { buildCommand = "echo ${name} > $out"; };
  long =
    name:
    build name {
      buildCommand = ''
        touch ${sync}/${name}-started
        sleep 60
        echo ${name} > $out
      '';
    };
  # 200 MB to the machine.
  upload =
    name:
    build name {
      input = builtins.path {
        path = big;
        name = "worst-ctrlc-big-${name}";
      };
      buildCommand = ''
        touch ${sync}/${name}-started
        sleep 60
        ls $input > $out
      '';
    };
  # 200 MB back from the machine.
  download =
    name:
    build name {
      buildCommand = ''
        head -c 200000000 /dev/zero > $out
        touch ${sync}/${name}-built
      '';
    };
  # Does not care about signals, and has a child that does not either.
  stubborn =
    name:
    build name {
      buildCommand = ''
        trap "" INT TERM HUP
        sleep 60 &
        touch ${sync}/${name}-started
        sleep 60
        echo ${name} > $out
      '';
    };
  # For another client. Without the mark, so that it does not count as left over.
  other = mkDerivation {
    name = "worst-ctrlc-other";
    buildCommand = "echo other > $out";
  };
in
map long [
  "long-1"
  "long-2"
  "long-3"
  "long-4"
]
++ map upload [
  "upload-1"
  "upload-2"
]
++ map stubborn [
  "stubborn-1"
  "stubborn-2"
]
++ [
  (download "download")
  (quick "last")
  other
]
++ builtins.genList (i: quick "quick-${toString i}") 50
NIX

instantiate "$TEST_ROOT/stages.nix" --argstr big "$TEST_ROOT/big"

builders=$(machine machine-fast 2)
warmUp quick-0

# Start a client with these builds on one machine.
startOn() { # MACHINE SLOTS NAME...
    builders=$(machine "$1" "$2")
    shift 2
    rm -f "${sync:?}"/*-started "${sync:?}"/*-built
    drvsOf "$@"
    startClient nix-store --realise "${drvs[@]}" "${options[@]}" "${extra[@]}" --builders "$builders"
}
extra=()

# Wait for the stage to begin. If it never does, Ctrl-C is pressed all the same.
reach() { # SECONDS COMMAND...
    waitFor "$@" || wrong "this stage was never reached"
}

quickCount=0

# Ctrl-C now, and look at everything. With `may-finish`, the client may also be
# done before it notices. Sets `outcome`.
press() { # [may-finish]
    local late=no
    ctrlC || late=yes
    waitForClient 15
    releaseLock
    if [[ ${1-} != may-finish || $exitStatus -ne 0 ]]; then
        [[ $late == no ]] || wrong "the client ended before the Ctrl-C"
        checkInterrupted
    fi
    checkLeftovers
    quickCount=$(( quickCount + 1 ))
    builders=$(machine machine-fast 2)
    nextBuild "quick-$quickCount"
    outcome="$after $next"
}

# Whether that many lines of the log match.
hasLines() { # NUMBER PATTERN
    local n
    n=$(command grep -c -- "$2" "$log") || true
    (( n >= $1 ))
}

bothStarted() { # NAME NAME
    [[ -e $sync/$1-started && -e $sync/$2-started ]]
}

# The first moments of the client, before and after it handles signals.
starting() {
    local pause killed=0
    for pause in 2 5 10 20 35 60 90; do
        mark="start+${pause}ms"
        roundFits || continue
        startOn machine-fast 1 long-1
        sleepMs "$pause"
        press
        (( exitStatus != 130 )) || killed=$(( killed + 1 ))
        result "$mark $outcome"
    done
    result "start: $killed times the signal came before Nix handles signals (status 130)"
}

# All slots are taken. With the default poll interval of 5 seconds.
waitingForSlot() {
    mark=wait-for-slot
    holdLock "$(lockFile machine-fast)-0"
    extra=(--option build-poll-interval 5)
    startOn machine-fast 1 long-1 long-2
    extra=()
    reach 20 hasLines 2 "^waiting for a machine to build "
    sleepMs 300
    press
    result "$mark accepted=$(seen "^building '.*' on '") $outcome"
}

# Another program holds the main lock, so the whole worker stands still.
waitingForMainLock() {
    mark=wait-for-main-lock
    holdLock "$currentLoad/main-lock"
    startOn machine-fast 1 long-1
    reach 20 logHas "will be built"
    sleepMs 1000
    press
    result "$mark got-the-lock=$(seen "^considering building on remote machine") $outcome"
}

# One build logs in, which takes 30 seconds, and two wait for their turn.
loggingIn() {
    mark=login
    startOn machine-slow-login 3 long-1 long-2 long-3
    reach 20 logHas "^connecting to '"
    sleepMs 500
    press
    result "$mark accepted=$(seen "^building '.*' on '") logging-in=$(seen "^connecting to '") $outcome"
}

# Another program holds the upload lock.
waitingForUploadLock() {
    mark=wait-for-upload-lock
    holdLock "$(lockFile machine-fast).upload-lock"
    startOn machine-fast 3 long-1 long-2 long-3
    reach 20 hasLines 3 "^waiting for the upload lock to '"
    sleepMs 300
    press
    result "$mark waiting=$(seen "^waiting for the upload lock to '") $outcome"
}

# In the middle of an upload, while a second build waits to upload.
uploading() {
    local pause still
    for pause in 0 60 150; do
        mark="upload+${pause}ms"
        roundFits || continue
        cleanMachines
        startOn machine-fast 2 upload-1 upload-2
        reach 30 logHas "^copying dependencies to '"
        sleepMs "$pause"
        still=yes
        [[ ! -e $sync/upload-1-started && ! -e $sync/upload-2-started ]] || still=no
        press
        result "$mark still-uploading=$still $outcome"
    done
}

# The builders ignore signals and have a child that does the same.
building() {
    mark=build
    startOn machine-fast 2 stubborn-1 stubborn-2
    reach 30 bothStarted stubborn-1 stubborn-2
    sleepMs 200
    press
    result "$mark $outcome"
}

# If the client says that all is well, the output must be there.
checkDownload() {
    checkOutputs download
    (( exitStatus != 0 || valid == 1 )) || wrong "the client ended with 0, but there is no output"
}

# The builder is done and the machine reads the 200 MB it made.
registering() {
    local pause
    for pause in 0 50; do
        mark="register+${pause}ms"
        roundFits || continue
        cleanMachines
        startOn machine-fast 1 download
        reach 60 test -e "$sync/download-built"
        sleepMs "$pause"
        press may-finish
        checkDownload
        result "$mark copying-back-began=$(seen "^copying outputs from '") complete-outputs=$valid $outcome"
    done
}

# In the middle of copying the result back.
copyingBack() {
    local pause
    for pause in 0 60 150; do
        mark="copy-back+${pause}ms"
        roundFits || continue
        cleanMachines
        startOn machine-fast 1 download
        reach 60 logHas "^copying outputs from '"
        sleepMs "$pause"
        press may-finish
        checkDownload
        result "$mark was-done=$(seen "\(remote\|hook\) build done$") complete-outputs=$valid $outcome"
    done
}

# The result is just arriving. The client may finish or not, but what it says
# must be true.
lastMoment() {
    local pause finished=0 interrupted=0 validAnyway=0
    for pause in 0 2 4 8 12 20; do
        mark="last-moment+${pause}ms"
        roundFits || continue
        startOn machine-fast 1 last
        reach 30 logHas "^copying outputs from '"
        sleepMs "$pause"
        ctrlC || true
        waitForClient 15
        checkLeftovers
        checkOutputs last
        if [[ $exitStatus -eq 0 ]]; then
            finished=$(( finished + 1 ))
            (( valid == 1 )) || wrong "the client says that all is well, but there is no output"
        else
            interrupted=$(( interrupted + 1 ))
            validAnyway=$(( validAnyway + valid ))
            checkInterrupted
        fi
    done
    mark=last-moment
    result "$mark finished=$finished interrupted=$interrupted (of these with a complete output: $validAnyway)"
}

# Another client waits for the only slot. It must get it after the Ctrl-C.
freeingTheSlot() {
    local status=0 since i
    mark=other-client
    startOn machine-fast 1 long-4
    reach 30 test -e "$sync/long-4-started"
    atMost 60
    timeout -k 5 "$limit" nix-store --realise "${drvOf[other]}" "${options[@]}" --builders "$builders" \
        < /dev/null > "$logs/other.out" 2> "$logs/other" &
    other=$!
    for (( i = 0; i < 200; i++ )); do
        ! command grep -q "^waiting for a machine to build " "$logs/other" || break
        sleep 0.1
    done
    command grep -q "^waiting for a machine to build " "$logs/other" \
        || wrong "the other client does not wait for a slot"
    ctrlC || wrong "the client ended before the Ctrl-C"
    waitForClient 15
    clock
    since=$now
    checkInterrupted
    wait "$other" || status=$?
    other=
    clock
    since=$(( now - since ))
    (( status == 0 )) || wrong "the other client failed with $status: $(tail -n 1 "$logs/other" | cut -c 1-200)"
    checkLeftovers
    result "$mark the-other-one-ended-with=$status after=${since}ms $after"
}

for stage in starting waitingForSlot waitingForMainLock loggingIn waitingForUploadLock \
    uploading building registering copyingBack lastMoment freeingTheSlot; do
    mark=$stage
    if roundFits; then
        "$stage"
    fi
done

mark=end
finish
