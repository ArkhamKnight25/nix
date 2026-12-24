#!/usr/bin/env bash

# One build needs a chain of 60,000 store paths, 60,000 levels deep. Sorting
# them does not fit on a stack of 8 MiB. That build must fail. Another build,
# which has nothing to do with it and already runs on the machine, must not.

source worst-limits-common.sh

result "stack limit of this shell, a hook gets the same: $(ulimit -Ss) KiB (hard limit: $(ulimit -Hs))"
findRoutes

# Without the contents of the paths, so that the build also fails, and soon,
# where the sort works.
cache="$TEST_ROOT/cache"
makeChain "$cache" worst-overflow-chain 60000 900000
rm "$cache/nar"/*

cat > "$TEST_ROOT/overflow.nix" <<'NIX'
{ configNix, sync, top, name }:
with import configNix;
let
  waitFor = file: seconds: ''
    i=0
    while [ ! -e ${file} ]; do
      i=$((i + 1))
      if [ $i -ge ${toString seconds} ]; then exit 1; fi
      sleep 1
    done
  '';
in
rec {
  innocent = mkDerivation {
    name = "worst-${name}-innocent";
    buildCommand = ''
      echo started > ${sync}/started-innocent
      ${waitFor "${sync}/release" 500}
      echo innocent > $out
    '';
  };
  # Holds the deep build back until the innocent one runs.
  gate = mkDerivation {
    name = "worst-${name}-gate";
    buildCommand = ''
      ${waitFor "${sync}/started-innocent" 200}
      echo gate > $out
    '';
  };
  deep = mkDerivation {
    name = "worst-${name}-deep";
    inherit gate;
    top = builtins.storePath top;
    buildCommand = "echo deep > $out";
  };
}
NIX

# The machine has started a daemon for each of the three builds, and only the
# one of the innocent build is left.
onlyInnocentLeft() {
    (( $(wc -l < "$run/daemons") >= 3 && $(liveDaemons "$run" | wc -l) <= 1 ))
}

deepIsOver() {
    if ! clientRuns; then return 0; fi
    onlyInnocentLeft && sleep 1 && onlyInnocentLeft
}

innocentIsBuilt() {
    [[ -n $(find "$cache" -maxdepth 1 -name '*.narinfo' -newer "$run/pid" \
        -exec grep -l -e "-worst-$runName-innocent\$" {} + 2> /dev/null) ]]
}

# overflow STORE MACHINE [ARGUMENTS...]: run both builds, let the innocent one
# go on when the deep one is over, and print what became of them. Sets
# `innocent` to built or lost.
overflow() {
    local store=$1 machines=$2 over
    shift 2
    startClient 450 "" "$TEST_ROOT/overflow.nix" -A innocent -A deep \
        --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr name "$runName" --argstr top "$chainTop" \
        --store "$store" --builders "$machines - - 3 1" --keep-going "$@"
    over="ended"
    waitFor 300 deepIsOver || over="is still not over"
    if clientRuns; then
        result "$runName: the deep build $over after $((SECONDS - clientStart)) seconds, the client goes on"
    else
        result "$runName: the deep build $over after $((SECONDS - clientStart)) seconds, and the client with it"
    fi
    if [[ ! -e $sync/started-innocent ]]; then
        mistake "$runName: the innocent build never ran, so this run says nothing"
    fi
    touch "$sync/release"
    endClient
    if innocentIsBuilt; then innocent=built; else innocent=lost; fi
    result "$runName: the innocent build is $innocent, exit status $status. The reader sees:"
    showErrors "$log"
    if (( status == 0 )); then
        mistake "$runName: exit status 0, but the deep build cannot have worked"
    fi
}

for name in "${routes[@]}"; do
    useRoute "$name"
    newRun "$route-overflow"
    overflow "file://$cache" "$machine" "${routeArgs[@]}"
    if [[ $innocent == lost ]]; then
        if [[ $route == in-process ]]; then
            weakPoint "$route: one build with a chain that is too deep ends the whole client, and all its other builds with it"
        else
            mistake "$route: the innocent build is lost"
        fi
    fi

    # Nothing may be in the way of the innocent build now.
    log="$run/log-again"
    : > "$run/daemons"
    startClient 200 "" "$TEST_ROOT/overflow.nix" -A innocent \
        --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr name "$runName" --argstr top "$chainTop" \
        --store "file://$cache" --builders "$machine - - 3 1" "${routeArgs[@]}"
    endClient
    result "$route: afterwards the innocent build alone: exit status $status after $took seconds"
    if (( status != 0 )); then
        mistake "$route: after the overflow the innocent build cannot be built"
        showErrors "$log"
    fi
done

# The same through a daemon, as on most installations. Its worker has the
# builds, so the question is what the client's reader gets to know.

useRoute "${routes[0]}"
newRun "$route-overflow-daemon"
socket="$TEST_ROOT/limits.sock"
NIX_REMOTE='' TMPDIR="$run/tmp" nix --extra-experimental-features nix-command daemon \
    --store "file://$cache" --socket-path "$socket" > "$run/log-of-the-daemon" 2>&1 &
socketDaemon=$!
waitFor 30 test -S "$socket" || fail "the daemon did not start"
# The daemon's worker passes its own store on to the machine, so say which one
# the machine has.
overflow "unix://$socket" "$machine&remote-store=local" "${routeArgs[@]}"
{ command grep -E "stack overflow|crashed|status = " "$run/log-of-the-daemon" || true; } \
    | tail -n 5 | cut -c1-200 | sed 's/^/RESULT     only in the log of the daemon: /'
if [[ $innocent == lost ]]; then
    if grepQuiet "stack overflow" "$log"; then
        weakPoint "through a daemon: the innocent build is lost"
    else
        weakPoint "through a daemon: the innocent build is lost, and the reader is not told why"
    fi
fi
kill -KILL "$socketDaemon" 2> /dev/null || true
wait "$socketDaemon" || true
socketDaemon=

endOfTest
