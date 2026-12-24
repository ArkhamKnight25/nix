#!/usr/bin/env bash

# The inputs of a remote build are sorted before they are copied, and the sort
# calls itself once for each path of the longest chain. Inside the client this
# runs on the build's own stack of 8 MiB. Long chains of store paths must still
# be copied: 3,000 paths that a Nix expression makes, then 20,000 in the worst
# order.

source worst-limits-common.sh

result "stack limit of this shell, a hook gets the same: $(ulimit -Ss) KiB (hard limit: $(ulimit -Hs))"
findRoutes

# Part 1: a build without a chain, to know what a remote build needs anyway.

declare -A plainDepth
for name in "${routes[@]}"; do
    useRoute "$name"
    newRun "$route-plain"
    startBuilds 200 "" 1 1 -v "${routeArgs[@]}"
    waitForBuilders 1 60
    sleep 1
    measureRemoteStack
    plainDepth[$route]=$stackDepth
    result "$route: a build without a chain has used $stackDepth KiB of its stack$stackNote"
    touch "$sync/release"
    endClient
    if (( status != 0 )); then
        mistake "$route: a build without a chain failed with status $status"
        showErrors "$log"
    fi
done

# Part 2: 3,000 files, each names the one before it.

cat > "$TEST_ROOT/chain.nix" <<'NIX'
{ configNix, sync, n, name }:
with import configNix;
let
  top = builtins.foldl'
    (previous: k: builtins.toFile "worst-${name}-${toString k}" "${previous}\n")
    ""
    (builtins.genList (k: k + 1) n);
in
mkDerivation {
  name = "worst-${name}-result";
  inherit sync top;
  buildCommand = ''
    found=0
    file=$top
    while [ -n "$file" ]; do
      found=$((found + 1))
      read -r file < $file
    done
    echo started > $sync/started-0
    i=0
    while [ ! -e $sync/release ]; do
      i=$((i + 1))
      if [ $i -ge 300 ]; then exit 1; fi
      sleep 1
    done
    echo $found > $out
  '';
}
NIX

n=3000
for name in "${routes[@]}"; do
    useRoute "$name"
    newRun "$route-chain"
    startClient 400 "" "$TEST_ROOT/chain.nix" \
        --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr name "$runName" --arg n "$n" \
        --store "$client" --builders "$machine - - 1 1" -v "${routeArgs[@]}"
    waitForBuilders 1 250
    copied=$((SECONDS - clientStart))
    sleep 1
    measureRemoteStack
    touch "$sync/release"
    endClient
    found=
    if (( status == 0 )); then
        found=$(nix store cat --store "$client" "$(< "$run/out")")
    fi
    result "$route: a chain of $n files: the builder found ${found:-none} of them, $copied seconds to make and copy them, exit status $status"
    result "$route: a chain of $n files: $stackDepth KiB of the stack were used$stackNote"
    if [[ $found != "$n" ]]; then
        mistake "$route: a chain of $n files cannot be copied"
        showErrors "$log"
    fi
done

# Part 3: 20,000 paths, 20,000 levels deep.

cat > "$TEST_ROOT/deep.nix" <<'NIX'
{ configNix, sync, top, name }:
with import configNix;
mkDerivation {
  name = "worst-${name}-result";
  inherit sync;
  top = builtins.storePath top;
  buildCommand = ''
    set -- "$NIX_STORE"/*-worst-${name}
    found=$#
    echo started > $sync/started-0
    i=0
    while [ ! -e $sync/release ]; do
      i=$((i + 1))
      if [ $i -ge 300 ]; then exit 1; fi
      sleep 1
    done
    echo $found > $out
  '';
}
NIX

# deepChain ROUTE N BASE: let a build need the top of a chain of N paths. Sets
# `deepWorks` to yes or no.
deepChain() {
    local n=$2 base=$3 cache copied found='' perLevel
    useRoute "$1"
    newRun "$route-deep-$n"
    cache="$run/cache"
    makeChain "$cache" "worst-$runName" "$n" "$base"
    startClient 500 "" "$TEST_ROOT/deep.nix" \
        --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr name "$runName" --argstr top "$chainTop" \
        --store "file://$cache" --builders "$machine - - 1 1" "${routeArgs[@]}"
    waitForBuilders 1 400
    copied=$((SECONDS - clientStart))
    sleep 1
    measureRemoteStack
    touch "$sync/release"
    endClient
    if (( status == 0 )); then
        found=$(nix store cat --store "file://$cache" "$(< "$run/out")")
    fi
    result "$route: a chain of $n paths in the worst order: the builder found ${found:-none} of them, $copied seconds to copy them, exit status $status"
    result "$route: a chain of $n paths in the worst order: $stackDepth KiB of the stack were used$stackNote"
    perLevel=$(((stackDepth - ${plainDepth[$route]}) * 1024 / n))
    if (( perLevel >= 16 )); then
        result "$route: that is $perLevel bytes for one level, so a stack of 8 MiB ends at a depth of about $(((8192 - ${plainDepth[$route]}) * 1024 / perLevel)) paths"
    else
        result "$route: the stack could not be measured"
    fi
    if [[ $found == "$n" ]]; then
        deepWorks=yes
    else
        deepWorks=no
        showErrors "$log"
    fi
}

deepChain "${routes[0]}" 20000 900000
if [[ $deepWorks == no ]]; then
    if [[ $route == in-process ]]; then
        # Is that new, or could the hook not do it either?
        deepChain hook 20000 800000
        if [[ $deepWorks == yes ]]; then
            mistake "a chain of 20,000 paths can be copied through the hook, but not inside the client"
        else
            weakPoint "a chain of 20,000 paths cannot be copied, not through the hook either"
        fi
    else
        weakPoint "a chain of 20,000 paths cannot be copied"
    fi
elif [[ $route == in-process ]]; then
    # The hook, to compare. A shorter chain is enough to see what it needs.
    deepChain hook 5000 800000
    if [[ $deepWorks == no ]]; then
        mistake "a chain of 5,000 paths cannot be copied through the hook"
    fi
fi

endOfTest
