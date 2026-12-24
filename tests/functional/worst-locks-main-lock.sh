#!/usr/bin/env bash

# Another program holds `main-lock` for 10 seconds. The client needs it for a moment each time a build looks for a
# machine, and it waits for it without letting its other builds go on. This test measures what that means for them. A
# slow client is not an error here. Lost output, a failed build or a client that Ctrl-C cannot stop is one.

source common.sh

TODO_NixOS
source worst-locks-common.sh

echo "system-features = new other" >> "$test_nix_conf"
restartDaemon
trap cleanUp EXIT

cat > "$TEST_ROOT/main-lock.nix" <<'NIX'
{ configNix, sync, round }:
with import configNix;
let
  build = machine: name: attrs: mkDerivation ({
    name = "worst-locks-${round}-${name}";
    requiredSystemFeatures = [ machine ];
  } // attrs);

  waitForGo = ''
    i=0
    while [ ! -e ${sync}/${round}-go ]; do
      i=$((i + 1))
      [ $i -lt 1200 ] || exit 1
      sleep 0.1
    done
  '';

  # Prints its own clock ten times a second.
  ticker = build "other" "ticker" {
    buildCommand = ''
      echo $$ > ${sync}/${round}-ticker
      i=0
      while [ ! -e ${sync}/${round}-stop ] && [ $i -lt 1200 ]; do
        i=$((i + 1))
        echo "tick $i $(date +%s%3N)"
        sleep 0.1
      done
      echo $i > ${sync}/${round}-ticks
      echo done > $out
    '';
  };

  # Prints 300 KB of text, once before and once while the lock is held, and measures how long that takes.
  burst = build "other" "burst" {
    line = builtins.concatStringsSep "" (builtins.genList (_: "x") 1000);
    buildCommand = ''
      burst() {
        begin=$(date +%s%3N)
        i=0
        while [ $i -lt 300 ]; do
          i=$((i + 1))
          echo "burst $line"
        done
        end=$(date +%s%3N)
        echo $((end - begin)) > ${sync}/${round}-burst-$1
      }
      burst before
      ${waitForGo}
      sleep 2
      burst during
      echo done > $out
    '';
  };

  # Ends while the lock is held.
  ender = build "other" "ender" {
    buildCommand = ''
      touch ${sync}/${round}-ender
      ${waitForGo}
      sleep 3
      echo done > $out
      date +%s%3N > ${sync}/${round}-ended
    '';
  };

  # When it ends, the newcomer needs a machine. For that the client needs `main-lock`.
  starter = build "new" "starter" {
    buildCommand = ''
      touch ${sync}/${round}-starter
      ${waitForGo}
      echo done > $out
    '';
  };
  newcomer = build "new" "newcomer" {
    inherit starter;
    buildCommand = ''
      date +%s%3N > ${sync}/${round}-newcomer
      echo done > $out
    '';
  };
in
{
  measure = [ ticker burst ender newcomer ];
  interrupt = [ ticker newcomer ];
}
NIX

# The parameter gives the second machine locks of its own.
machines="ssh-ng://localhost - - 1 1 new ; ssh-ng://localhost?compress=true - - 3 1 other"

# Write each line with the time at which it came, in milliseconds.
stamp() {
    { set +x; } 2> /dev/null
    local line time_us
    while IFS= read -r line; do
        time_us=${EPOCHREALTIME//[!0-9]/}
        printf '%s %s\n' "${time_us%???}" "$line"
    done
}

echo "=== round 1: measure"

# `stamp` is slow. If it had to read the 300 KB, too, it would hold up the client and spoil the numbers.
mkfifo "$TEST_ROOT/stderr"
{ tee "$TEST_ROOT/everything" | command grep --line-buffered -v "^burst " | stamp; } < "$TEST_ROOT/stderr" > "$log" &
helpers+=("$!")
clientErr="$TEST_ROOT/stderr"
startClient nix-build "$TEST_ROOT/main-lock.nix" -A measure \
    --argstr configNix "$config_nix" --argstr sync "$sync" --argstr round measure \
    --store "$clientStore" --builders "$machines" -j0 --no-out-link -v
clientErr=

for name in ticker burst-before ender starter; do
    waitFor 60 anyFile "$sync/measure-$name" || fail "the build $name did not start"
done
# Three quiet seconds to compare with
sleep 1
quiet=$(now)
sleep 3

holdLock "$load/main-lock" 60
taken=$(< "$TEST_ROOT/held")
go=$(now)
touch "$sync/measure-go"
sleep 10
waited=$(yesNo anyFile "$sync/measure-newcomer")
released=$(now)
letGo
result "another program held main-lock for $((released - taken)) ms"
result "the new build started while the lock was held: $waited"
[[ $waited == no ]] || fail "the client does not wait for main-lock"

waitFor 60 anyFile "$sync/measure-newcomer" || fail "the new build did not start"
waitFor 60 anyFile "$sync/measure-burst-during" || fail "the build that prints much did not end"
sleep 2
touch "$sync/measure-stop"
waitClient 60 || fail "the client did not end"
[[ $status -eq 0 ]] || fail "nix-build failed with status $status"
# The daemons have the same stderr as the client. The log is complete when they have ended, too.
waitFor 30 noMachineDaemon || fail "$(machineDaemons | wc -l) daemons still run on the machine"
wait "${helpers[@]}"
helpers=()

# The lines of the ticker are: time of arrival, "tick", number, clock of the builder.
awk -v quiet="$quiet" -v taken="$taken" '
    $2 == "tick" {
        ticks++
        during = $1 >= taken
        if (last && (during || last >= quiet) && $1 - last > gap[during])
            gap[during] = $1 - last
        if ($1 - $4 > late)
            late = $1 - $4
        if (clock && $4 - clock > pause)
            pause = $4 - clock
        last = $1
        clock = $4
    }
    END { printf "%d %d %d %d %d\n", ticks, gap[0], gap[1], late, pause }
' "$log" > "$TEST_ROOT/numbers"
read -r ticks gapBefore gapDuring late pause < "$TEST_ROOT/numbers"
result "a build on another machine prints ten lines a second:"
result "  longest silence before: $gapBefore ms, while the lock was held: $gapDuring ms"
result "  its lines came up to $late ms late, but the builder itself never stopped for more than $pause ms"
result "  $ticks of $(< "$sync/measure-ticks") lines arrived"
result "a build that prints 300 KB needed $(< "$sync/measure-burst-before") ms before," \
    "and $(< "$sync/measure-burst-during") ms while the lock was held"
# \047 is a single quote. Only the output has this name, not the build script that was sent to the machine.
noticed=$(awk '/copying path .*-worst-locks-measure-ender\047 from \047ssh-ng:/ { print $1; exit }' "$log")
[[ $noticed ]] || fail "the log does not say that the output of the ender was copied"
result "a build that ended meanwhile was noticed $((noticed - $(< "$sync/measure-ended"))) ms later"
result "the new build started $(($(< "$sync/measure-newcomer") - go)) ms after the build that it needs was told to end"

[[ $ticks -eq $(< "$sync/measure-ticks") ]] || fail "lines of a builder are lost"
[[ $(command grep -c "^burst x" "$TEST_ROOT/everything") -eq 600 ]] || fail "text of a builder is lost"

echo "=== round 2: Ctrl-C while the client stands still"

startClient nix-build "$TEST_ROOT/main-lock.nix" -A interrupt \
    --argstr configNix "$config_nix" --argstr sync "$sync" --argstr round interrupt \
    --store "$clientStore" --builders "$machines" -j0 --no-out-link -v
for name in ticker starter; do
    waitFor 60 anyFile "$sync/interrupt-$name" || fail "the build $name did not start"
done
waitFor 30 atLeast 10 "^tick " || fail "no output from the builder"
builder=$(< "$sync/interrupt-ticker")
runs "$builder" || fail "the builder does not run"

holdLock "$load/main-lock" 120
touch "$sync/interrupt-go"
sleep 3
before=$(lines "^tick ")
sleep 1
result "Ctrl-C: lines that arrive in one second while main-lock is held: $(($(lines "^tick ") - before))"

pressed=$(now)
kill -INT "$clientPid"
waitClient 60 || fail "the client did not end after Ctrl-C"
result "Ctrl-C: the client ended after $(($(now) - pressed)) ms with status $status, main-lock was still held"
[[ $status -ne 0 && $status -lt 124 ]] || fail "the client ended with status $status"
grepQuiet "interrupted by the user" "$log" || fail "the client does not say that it was interrupted"
grepQuietInverse "Nix crashed" "$log" || fail "the client has crashed"

builderEnded() {
    ! runs "$builder"
}
waitFor 30 builderEnded || fail "the builder on the machine still runs"
waitFor 30 noMachineDaemon || fail "$(machineDaemons | wc -l) daemons still run on the machine"
result "Ctrl-C: no builder and no daemon is left on the machine"
letGo
