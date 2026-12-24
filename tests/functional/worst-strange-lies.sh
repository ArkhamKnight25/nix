#!/usr/bin/env bash

# A machine gives all its answers in the right form, but what it says about the output is
# wrong. The build fails with a clear error, and nothing of the output is in the store.

source common.sh
source worst-strange-common.sh

# This kind of store checks what it gets.
store="$TEST_ROOT/client"

# A build that needs no other path, so that nothing has to be copied to the machine.
cat > "$TEST_ROOT/alone.nix" <<'NIX'
{ configNix, names }:
with import configNix;
[
  (derivation {
    inherit system;
    name = names;
    builder = shell;
    args = [ "-c" "echo ${names} > $out" ];
  })
]
NIX
expr="$TEST_ROOT/alone.nix"

# There is no daemon in it. It gives all answers at once, and then it only listens.
machine liar <<'EOF'
cat "$sync/${0##*/}"
exec cat > /dev/null
EOF

# A store path as it is sent, here a file with this text in it.
file() {
    str nix-archive-1; str "("; str type; str regular; str contents; str "$1"; str ")"
}

checksum() {
    sha256sum | cut -d' ' -f1
}

# answers NAME [WHAT=VALUE]...: all that a machine says when it has built NAME. A value that
# is given takes the place of the right one.
answers() {
    local path=${outPath[$1]} last=$((0x616c7473)) code=0 valid=1 reference='' address='' output="$sync/output"
    local hash size
    file "$1"$'\n' > "$output"
    hash=$(checksum < "$output")
    size=$(wc -c < "$output")
    shift
    [[ $# -eq 0 ]] || local "$@"

    # The hello: the magic number, the version, no features, a name, "I trust you".
    num $((0x6478696f)); num $((1 << 8 | 38)); num 0; str strange; num 1; num "$last"
    # Which of these 0 paths do you have? None.
    num "$last"; num 0
    # The build: built, no error text, once, always the same, two times, no processor times
    # and no list of outputs.
    num "$last"; num "$code"; str ''; num 1; num 0; num 0; num 0; num 0; num 0; num 0
    # The output: it is there, from an unknown derivation, its hash, its references, a time,
    # its size, not built here, no signatures, its content address.
    num "$last"; num "$valid"; str ''; str "$hash"
    if [[ -z $reference ]]; then
        num 0
    else
        num 1; str "${reference/itself/$path}"
    fi
    num 0; num "$size"; num 0; num 0; str "$address"
    num "$last"; cat "$output"
}

tell() {
    local name=$1
    findOutPaths "strange-$name"
    answers "strange-$name" "${@:2}" > "$sync/$name"
    ln -s liar "$machines/$name"
    builders="$(uri "$name") - - 1 1"
    build 60 "strange-$name"
    why=$(reason "$name")
    result "$name: status $status, $seconds s, crashed $(yesNo crashed), ${why:-no error}"
    checkClient "$name"
}

lie() {
    tell "$@"
    if ! crashed; then
        [[ $status -ne 0 ]] || wrong "$1: status 0, but the machine lied"
        [[ -n $why ]] || wrong "$1: no error that names the machine"
        [[ ! -e $TEST_ROOT/client/nix/store/${outPath[strange-$1]##*/} ]] || wrong "$1: an output is in the store"
    fi
}

# If this one does not work, then `answers` does not fit to this Nix any more.
tell truth
{ [[ $status -eq 0 ]] && isBuilt strange-truth; } || fail "the truth is not believed, so the lies would show nothing"

lie odd-code code=99
lie not-there valid=0
lie wrong-hash hash="$(checksum < /dev/null)"
lie wrong-size size=12345
lie odd-hash hash=strange
lie odd-reference reference=/etc/passwd
# The content address of an empty text file, so of another path.
lie odd-address address="text:sha256:$(checksum < /dev/null)"

seq -f 'strange garbage %g' 200 > "$sync/garbage"
lie no-archive output="$sync/garbage"

# A file name that leads out of the output.
{
    str nix-archive-1; str "("; str type; str directory
    str entry; str "("; str name; str ../../strange; str node
    str "("; str type; str regular; str contents; str strange; str ")"; str ")"; str ")"
} > "$sync/leads-out-output"
lie leads-out output="$sync/leads-out-output"

# A file of 2^62 bytes, but then nothing more comes.
{ str nix-archive-1; str "("; str type; str regular; str contents; num $((1 << 62)); } > "$sync/huge-output"
lie huge output="$sync/huge-output"

# A text file that has itself as a reference, and one with an MD5 sum as its content address.
# Both cannot be, so no honest machine says it.
lie names-itself reference=itself address="text:sha256:$(echo strange-names-itself | checksum)"
lie md5-address address="text:md5:$(echo strange-md5-address | md5sum | cut -d' ' -f1)"

builders="$(uri good) - - 1 1"
for name in wrong-hash leads-out names-itself md5-address; do
    build 60 "strange-$name"
    { [[ $status -eq 0 ]] && isBuilt "strange-$name"; } || wrong "$name: the next build does not work, status $status"
done
result "next builds: status $status"

endTest
