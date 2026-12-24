#!/usr/bin/env bash

# The answers of a machine end after N bytes, for many N. If that is before the end of its
# hello, the build goes to another machine. Later it fails with a clear error. It never
# ends in a crash, a hang or half an output, and the next build works.

source common.sh
source worst-strange-common.sh

# On disk, to see what a cut copy leaves behind.
store="$TEST_ROOT/client"

recordAnswers strange-cut-99999

# What the daemon was answering when it was cut.
phaseNames=("hello" "temp roots" "known paths" "upload" "build" "result" "path info" "output")
phase() {
    local complete=0 end
    for end in "${answerEnds[@]}"; do
        [[ $1 -lt $end ]] || complete=$((complete + 1))
    done
    if [[ ${#answerEnds[@]} -eq 7 ]]; then
        echo "${phaseNames[complete]}"
    else
        echo "answer $complete"
    fi
}

# Is there anything at the place of this output?
isThere() {
    [[ -e $TEST_ROOT/client/nix/store/${outPath[$1]##*/} ]]
}

# The number in its name says after how many bytes the answers end. The daemon itself goes
# on. `head -c` would not do: it keeps small answers back until it ends.
machine cut <<'EOF'
exec > >(exec dd bs=1 count="$((10#${0##*-}))" status=none)
exec nix-daemon "$@"
EOF

cutPoints() {
    local end
    printf '%s\n' 0 1 7 8 16 40 100 200 400 800 1200 1600 2400 3200 6400
    for end in "${answerEnds[@]}" "$total"; do
        printf '%s\n' $((end - 1)) "$end"
    done
    echo $((total + 1000))
}

for bytes in $(cutPoints | sort -nu); do
    [[ $bytes -le $((total + 1000)) ]] || break
    if [[ $SECONDS -gt 200 ]]; then
        result "no time for N=$bytes and more"
        break
    fi

    number=$(printf '%05d' "$bytes")
    name=strange-cut-$number
    ln -s cut "$machines/cut-$number"
    builders="$(uri "cut-$number") - - 1 2 ; $(uri good) - - 1 1"
    build 60 "$name"
    built=$(yesNo isBuilt "$name")
    moved=$(yesNo wasUsed good)
    why=$(reason "cut-$number")
    line="N=$number during '$(phase "$bytes")': status $status, $seconds s, built $built, other machine $moved"
    checkClient "N=$number"

    if [[ $built == yes ]]; then
        [[ $status -eq 0 ]] || wrong "N=$number: status $status, but the output is there"
    else
        [[ $status -ne 0 ]] || wrong "N=$number: status 0, but the output is not there"
        [[ -n $why ]] || wrong "N=$number: no error that names the machine"
        ! isThere "$name" || wrong "N=$number: half an output is in the store"
    fi
    if [[ $bytes -lt $hello ]]; then
        [[ $built == yes && $moved == yes ]] || wrong "N=$number: not built on the other machine"
    elif [[ $bytes -ge $((total + 1000)) ]]; then
        [[ $built == yes && $moved == no ]] || wrong "N=$number: nothing is cut, but it does not work"
    fi

    # As a user would, try the same again.
    if [[ $built == no ]]; then
        builders="$(uri good) - - 1 1"
        build 60 "$name"
        if [[ $status -eq 0 ]] && isBuilt "$name"; then
            line+=", next build ok"
        else
            wrong "N=$number: the next build does not work, status $status"
        fi
    fi
    result "$line, ${why:-no error}"
done

# An output of 3 MB that ends in the middle. Behind the small answers `dd` takes pieces of
# at most 64 KB, so not more than 1.3 MB come through.
cat > "$TEST_ROOT/big.nix" <<'NIX'
{ configNix, names }:
with import configNix;
[
  (mkDerivation {
    name = names;
    buildCommand = ''
      mkdir $out
      for i in 1 2 3; do head -c 1000000 /dev/zero | tr '\0' $i > $out/$i; done
    '';
  })
]
NIX
expr="$TEST_ROOT/big.nix"
machine cut-big <<'EOF'
exec > >(dd bs=1 count=8192 status=none; exec dd bs=64k count=20 status=none)
exec nix-daemon "$@"
EOF
builders="$(uri cut-big) - - 1 1"
build 60 strange-cut-big-output
result "3 MB output, cut in the middle: status $status, $seconds s, $(reason cut-big)"
checkClient "3 MB output"
[[ $status -ne 0 ]] || wrong "3 MB output: status 0, but it was cut"
[[ -n $(reason cut-big) ]] || wrong "3 MB output: no error that names the machine"
! isThere strange-cut-big-output || wrong "3 MB output: half an output is in the store"

builders="$(uri good) - - 1 1"
build 60 strange-cut-big-output
[[ $status -eq 0 ]] || wrong "3 MB output: the next build does not work, status $status"
bytes=$(nix store cat --store "$store" "${outPath[strange-cut-big-output]}/3" | tr -dc 3 | wc -c) || true
[[ $bytes -eq 1000000 ]] || wrong "3 MB output: the next build gives a wrong output"

# Whatever is in the folder of the store, but not in its database.
stray=$(comm -23 \
    <(cd "$TEST_ROOT/client/nix/store" && printf '%s\n' * | sed '/\.lock$/d' | sort) \
    <(nix path-info --store "$store" --all | sed 's|.*/||' | sort))
result "left in the folder of the store without being valid: ${stray:-nothing}"
[[ -z $stray ]] || wrong "the cut copies left something in the store"

endTest
