#!/usr/bin/env bash

# Another program holds the upload lock of a machine for a long time. What do the waiting builds do, what does the user
# see, do builds for another machine go on, and does Ctrl-C work?

source common.sh

TODO_NixOS
source worst-locks-common.sh

echo "system-features = held free" >> "$test_nix_conf"
restartDaemon
trap cleanUp EXIT

cat > "$TEST_ROOT/held.nix" <<'NIX'
{ configNix, sync, round, n }:
with import configNix;
let
  build = machine: name: mkDerivation {
    name = "worst-locks-${round}-${name}";
    requiredSystemFeatures = [ machine ];
    buildCommand = ''
      date +%s%3N > ${sync}/${round}-${name}
      echo ${name} > $out
    '';
  };
in
builtins.genList (k: build "held" (toString k)) n ++ [ (build "free" "free") ]
NIX

# The parameter gives the second machine locks of its own.
held="ssh-ng://localhost"
uploadLock="$load/ssh-ng:__localhost.upload-lock"
slots=("$load/ssh-ng:__localhost-0" "$load/ssh-ng:__localhost-1" "$load/ssh-ng:__localhost-2")
waiting="waiting for the upload lock to '$held'"

# arguments ROUND NUMBER: sets `args` to the arguments of nix-build. NUMBER is how many builds the first machine gets.
arguments() {
    args=("$TEST_ROOT/held.nix"
        --argstr configNix "$config_nix" --argstr sync "$sync" --argstr round "$1" --arg n "$2"
        --store "$clientStore" -j0 --no-out-link
        --builders "$held - - 3 1 held ; ssh-ng://localhost?compress=true - - 1 1 free")
}

# starts ROUND: sets `starts` to the times at which the builds of a round started on the first machine, in order
starts() {
    mapfile -t starts < <(sort -n "$sync/$1"-[0-9]*)
}

checkInterrupted() {
    [[ $status -ne 0 && $status -lt 124 ]] || fail "the client ended with status $status"
    grepQuiet -a "interrupted by the user" "$1" || fail "the client does not say that it was interrupted"
    grepQuietInverse -a "Nix crashed" "$1" || fail "the client has crashed"
    grepQuietInverse -a "Cannot build" "$1" || fail "the client calls a build that was stopped a failed one"
    waitFor 30 noMachineDaemon || fail "$(machineDaemons | wc -l) daemons still run on the machine"
}

echo "=== round 1: the lock is free"

arguments control 1
begin=$(now)
startClient nix-build "${args[@]}"
waitClient 60 || fail "the client did not end"
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"
starts control
result "control: with a free lock the build starts $((starts[0] - begin)) ms after the start of nix-build"
[[ -e $uploadLock && -e ${slots[2]} ]] || fail "the lock files have other names: $(ls "$load")"

echo "=== round 2: the lock is held, no -v, Ctrl-C"

# Four builds for three slots
holdLock "$uploadLock" 250
arguments quiet 4
startClient nix-build "${args[@]}"
waitFor 60 atLeast 3 "building '[^']*-worst-locks-quiet-[0-9].drv' on '$held'" || fail "three builds did not start"
waitFor 60 atLeast 1 "waiting for a machine to build '" || fail "the fourth build does not wait for a machine"
free=no
waitFor 30 atLeast 1 "copying path '[^']*-worst-locks-quiet-free'.* from 'ssh-ng://localhost" && free=yes
result "no -v: a build for another machine was done meanwhile: $free"

before=$(cpuTime "$clientPid")
sleep 5
result "no -v: waiting costs the client $(($(cpuTime "$clientPid") - before)) ms of processor time in 5 s"
result "no -v: the builds that only wait take $(countHeld "${slots[@]}") of 3 slots," \
    "and $(machineDaemons | wc -l) daemons run on the machine for them"
while IFS= read -r line; do
    result "no -v: the user sees: $line"
done < "$log"
result "no -v: lines that name the upload lock: $(lines "upload lock")"
! anyFile "$sync/quiet-[0-9]" || fail "a build has started without the upload lock"
[[ $free == yes ]] || fail "the waiting builds held up another machine"

pressed=$(now)
kill -INT "$clientPid"
waitClient 60 || fail "the client did not end after Ctrl-C"
result "no -v: Ctrl-C ended the client after $(($(now) - pressed)) ms with status $status"
checkInterrupted "$log"
slotsFree() {
    [[ $(countHeld "${slots[@]}") -eq 0 ]]
}
waitFor 10 slotsFree || fail "a slot is still taken after Ctrl-C"
result "no -v: after Ctrl-C all slots are free"
isHeld "$uploadLock" || fail "the other program has lost its lock"

echo "=== round 3: the lock is held, -v, then it gets free"

arguments loud 3
startClient nix-build "${args[@]}" -v
waitFor 60 atLeast 3 "$waiting" || fail "three builds did not ask for the upload lock"
result "with -v the log says $(lines "$waiting") times: $waiting"
sleep 2
! anyFile "$sync/loud-[0-9]" || fail "a build has started without the upload lock"
released=$(now)
letGo
waitClient 60 || fail "the client did not end"
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"
starts loud
result "the lock got free: the first waiting build started after $((starts[0] - released)) ms," \
    "the last one after $((starts[2] - released)) ms"

echo "=== round 4: a user at a terminal, with the key Ctrl-C"

if [[ $(type -p script) ]]; then
    holdLock "$uploadLock" 100
    mkfifo "$TEST_ROOT/keyboard"
    exec 8<> "$TEST_ROOT/keyboard"
    : > "$TEST_ROOT/screen"
    arguments terminal 2
    clientIn="$TEST_ROOT/keyboard"
    # Without these variables there would be no progress bar.
    startClient env -u NO_COLOR -u NOCOLOR TERM=xterm script -qefc \
        "stty cols 150 rows 50; exec $(printf '%q ' nix-build "${args[@]}" --log-format bar)" "$TEST_ROOT/screen"
    clientIn=
    shown=no
    waitFor 60 grepQuiet -a "waiting for the upload lock to" "$TEST_ROOT/screen" && shown=yes
    result "terminal: the progress bar shows that a build waits for the upload lock: $shown"
    sleep 2
    # The last thing on the screen. Each redraw starts with a carriage return.
    last=$(tr '\r' '\n' < "$TEST_ROOT/screen" | sed -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e '/^ *$/d' | tail -n 1)
    result "terminal: the user sees: $last"
    pressed=$(now)
    printf '\003' >&8
    waitClient 60 || fail "the client did not end after Ctrl-C at the terminal"
    exec 8>&-
    result "terminal: the key Ctrl-C ended the client after $(($(now) - pressed)) ms with status $status"
    checkInterrupted "$TEST_ROOT/screen"
    letGo
else
    result "terminal: not tried, there is no 'script' program"
fi

echo "=== round 5: other programs stand in line for the lock all the time"

# An older Nix waits inside `flock`. The kernel wakes it up as soon as the lock is free.
standInLine() {
    { set +x; } 2> /dev/null
    exec 9>> "$uploadLock"
    local end=$((SECONDS + 60))
    while [[ ! -e $sync/enough ]] && ((SECONDS < end)); do
        flock -x 9
        sleep 0.3
        flock -u 9
    done
}
standInLine &
helpers+=("$!")
standInLine &
helpers+=("$!")
sleep 1
arguments line 1
startClient nix-build "${args[@]}" -v
waitFor 60 atLeast 1 "$waiting" || fail "the build did not ask for the upload lock"
asked=$(now)
between=no
waitFor 12 anyFile "$sync/line-0" && between=yes
stopped=$(now)
touch "$sync/enough"
waitClient 60 || fail "the client did not end"
wait "${helpers[@]}"
helpers=()
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"
starts line
result "two other programs hand the lock to each other. Our build got it in between, within 12 s: $between"
result "our build started $((starts[0] - asked)) ms after it had asked for the lock"
if [[ $between == no ]]; then
    result "that was $((starts[0] - stopped)) ms after the other two had stopped"
fi
