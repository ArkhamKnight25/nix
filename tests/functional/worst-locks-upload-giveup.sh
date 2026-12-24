#!/usr/bin/env bash

# Four builds need the same big input, and the upload to the machine is slow: it takes more than 15 minutes. A build
# waits for the upload lock for at most 15 minutes. What happens then? So that nobody has to wait for that long, the
# clock of the client jumps 16 minutes ahead. The answer is printed. Only a failed build is an error here.

source common.sh

TODO_NixOS
source worst-locks-common.sh
[[ $(type -p cc) ]] || skipTest "no C compiler"

n=4
echo "system-features = giveup" >> "$test_nix_conf"
restartDaemon
trap cleanUp EXIT

# This library is loaded into the client. When the file $WORST_LOCKS_JUMP exists, 16 minutes have passed. The code
# before remote builds moved into the client uses `alarm` for the 15 minutes. That becomes 15 seconds.
cat > "$TEST_ROOT/jump.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

/* Make the file $WORST_LOCKS_JUMP.WHAT, so that the test knows that this was used. */
static void mark(const char * what)
{
    const char * jump = getenv("WORST_LOCKS_JUMP");
    char name[PATH_MAX];
    int fd;
    if (!jump)
        return;
    snprintf(name, sizeof(name), "%s.%s", jump, what);
    fd = open(name, O_WRONLY | O_CREAT | O_CLOEXEC, 0666);
    if (fd >= 0)
        close(fd);
}

__attribute__((constructor)) static void loaded(void)
{
    mark("loaded");
}

int clock_gettime(clockid_t id, struct timespec * ts)
{
    static int (*real)(clockid_t, struct timespec *);
    static int jumped;
    int result, savedErrno;
    if (!real)
        real = (int (*)(clockid_t, struct timespec *)) dlsym(RTLD_NEXT, "clock_gettime");
    result = real(id, ts);
    if (result != 0 || id != CLOCK_MONOTONIC)
        return result;
    savedErrno = errno;
    if (!jumped) {
        const char * jump = getenv("WORST_LOCKS_JUMP");
        if (jump && access(jump, F_OK) == 0) {
            jumped = 1;
            mark("clock");
        }
    }
    if (jumped)
        ts->tv_sec += 16 * 60;
    errno = savedErrno;
    return result;
}

unsigned int alarm(unsigned int seconds)
{
    static unsigned int (*real)(unsigned int);
    if (!real)
        real = (unsigned int (*)(unsigned int)) dlsym(RTLD_NEXT, "alarm");
    if (seconds == 15 * 60) {
        mark("alarm");
        seconds = 15;
    }
    return real(seconds);
}
EOF
# Older C libraries have `dlsym` in a library of its own, newer ones need no -ldl.
cc -O1 -shared -fPIC -o "$TEST_ROOT/jump.so" "$TEST_ROOT/jump.c" -ldl \
    || cc -O1 -shared -fPIC -o "$TEST_ROOT/jump.so" "$TEST_ROOT/jump.c" \
    || skipTest "cannot compile a library"
WORST_LOCKS_JUMP="$sync/probe" LD_PRELOAD="$TEST_ROOT/jump.so" nix --version || true
[[ -e $sync/probe.loaded ]] || skipTest "cannot load a library into nix"

cat > "$TEST_ROOT/giveup.nix" <<'NIX'
{ configNix, big, n }:
with import configNix;
let
  bigInput = builtins.path {
    name = "worst-locks-big";
    path = big;
  };
in
builtins.genList (k: mkDerivation {
  name = "worst-locks-giveup-${toString k}";
  requiredSystemFeatures = [ "giveup" ];
  inherit bigInput;
  buildCommand = ''
    [ -s $bigInput ]
    echo ${toString k} > $out
  '';
}) n
NIX

head -c 33554432 /dev/urandom > "$TEST_ROOT/big"
size=$(stat -c %s "$TEST_ROOT/big")

makeSlowMachine "$TEST_ROOT/slow-machine"
slow="ssh-ng://localhost?remote-program=$TEST_ROOT/slow-machine"
uploadLock="$load/${slow//\//_}.upload-lock"

waiting="waiting for the upload lock to '$slow'"
sending="copying dependencies to '$slow'"
copying="copying path '[^']*-worst-locks-big'.* to 'ssh-ng://localhost"
givingUp="somebody is hogging the upload lock for '$slow'"

startClient env LD_PRELOAD="$TEST_ROOT/jump.so" WORST_LOCKS_JUMP="$sync/jump" nix-build "$TEST_ROOT/giveup.nix" \
    --argstr configNix "$config_nix" --argstr big "$TEST_ROOT/big" --arg n "$n" \
    --store "$clientStore" --builders "$slow - - $n 1 giveup" -j0 --no-out-link -v

# The gate is closed: the first upload cannot end.
waitFor 90 atLeast "$n" "$waiting" || fail "only $(lines "$waiting") of $n builds asked for the upload lock"
waitFor 30 anyFile "$sync/at-gate.*" || fail "no upload has reached the gate"
sleep 3
result "before the 15 minutes are over: $(lines "$sending") of $n builds sends, the others wait"
[[ $(lines "$sending") -eq 1 ]] || fail "more than one build sends at the same time"

jumped=$(now)
touch "$sync/jump"
# With `alarm` it takes 15 seconds.
waitFor 40 atLeast "$((n - 1))" "$givingUp" || true
gaveUp=$(lines "$givingUp")
result "15 minutes are over. After $(($(now) - jumped)) ms $gaveUp of $((n - 1)) waiting builds have given up waiting"
result "the 15 minutes were measured with 'alarm', as before the change: $(yesNo anyFile "$sync/jump.alarm")"
waitFor 20 anyFile "$sync/jump.clock" || fail "the clock of the client did not jump"
waitFor 30 atLeast "$((gaveUp + 1))" "$copying" || true
result "15 minutes are over. So many builds send the same big input at the same time now: $(lines "$copying")"
while IFS= read -r line; do
    result "the user sees: $line"
done < <(command grep -m 1 -e "$givingUp" "$log")

opened=$(now)
touch "$sync/gate"
waitClient 90 || fail "the client did not end"
result "the client ended $(($(now) - opened)) ms after the upload could go on, with status $status"
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"

full=0
total=0
for sent in "$sync"/sent.*; do
    bytes=$(stat -c %s "$sent")
    total=$((total + bytes))
    if ((bytes >= size)); then
        full=$((full + 1))
    fi
done
result "how often the big input was sent: $(lines "$copying") times in the log, $full connections carried all of it"
result "the big input has $size bytes. All connections to the machine together got $total bytes"

[[ $(wc -l < "$TEST_ROOT/out") -eq $n ]] || fail "expected $n results"
while IFS= read -r outPath; do
    nix path-info --store "$clientStore" "$outPath" > /dev/null || fail "$outPath is missing"
done < "$TEST_ROOT/out"
[[ -e $uploadLock ]] || fail "there is no lock file $uploadLock, but: $(ls "$load")"
! isHeld "$uploadLock" || fail "the upload lock is still held at the end"
