#!/usr/bin/env bash

# A lock file, or the folder of the lock files, cannot be written. This happens when somebody has used `sudo` once: the
# lock files belong to root then, and nobody else can open them. Either the build works anyway, or the message says
# which file it is and why. After the repair everything works again.

source common.sh

TODO_NixOS
source worst-locks-common.sh

echo "system-features = a b" >> "$test_nix_conf"
restartDaemon
trap cleanUp EXIT

cat > "$TEST_ROOT/unwritable.nix" <<'NIX'
{ configNix, builds }:
with import configNix;
map ({ name, features ? [ ] }: mkDerivation {
  name = "worst-locks-${name}";
  requiredSystemFeatures = features;
  buildCommand = "echo ${name} > $out";
}) builds
NIX

# The parameter gives the second machine locks of its own.
remote=(--store "$clientStore" -j0
    --builders "ssh-ng://localhost - - 1 1 a ; ssh-ng://localhost?compress=true - - 1 1 b")

# block FILE: make a lock file that the client cannot open
block() {
    rm -rf "$1"
    if [[ $(id -u) -eq 0 ]]; then
        # Permissions do not stop root.
        mkdir "$1"
    else
        : > "$1"
        chmod 000 "$1"
    fi
}

unblock() {
    rm -rf "$1"
}

# tryBuild BUILDS ARGUMENT...: run the client to its end. Sets `status` and `took`. Its messages are in $log.
tryBuild() {
    local begin builds="$1"
    shift
    begin=$(now)
    status=0
    timeout -k 10 60 nix-build "$TEST_ROOT/unwritable.nix" --argstr configNix "$config_nix" --arg builds "$builds" \
        --no-out-link "$@" < /dev/null > "$TEST_ROOT/out" 2> "$log" || status=$?
    took=$(($(now) - begin))
}

# What the user sees from the first error on
messages() {
    sed -n '/error/,$p' "$log" | command grep . || true
}

namesBuild() {
    messages | grepQuiet -e "-worst-locks-.*\.drv"
}

# clearError WHAT PATH: check the messages of a client that has failed
clearError() {
    [[ $status -lt 124 ]] || fail "$1: the client ended with status $status"
    grepQuietInverse "Nix crashed" "$log" || fail "$1: the client has crashed"
    messages | command grep -F -e "$2" | grepQuiet -e "Permission denied" -e "Is a directory" -e "Not a directory" \
        || fail "$1: no message says which file it is, and why"
}

# broken WHAT PATH BUILDS ARGUMENT...: build while PATH cannot be used
broken() {
    local what="$1" path="$2" line
    shift 2
    tryBuild "$@"
    if [[ $status -eq 0 ]]; then
        result "$what: it was built anyway, in $took ms"
        return
    fi
    result "$what: status $status after $took ms, the user sees:"
    while IFS= read -r line; do
        result "    $line"
    done < <(messages)
    result "$what: the message names the build: $(yesNo namesBuild)"
    clearError "$what" "$path"
}

# works WHAT BUILDS ARGUMENT...: build after the repair, or something that does not need the broken file
works() {
    local what="$1"
    shift
    tryBuild "$@"
    [[ $status -eq 0 ]] || fail "$what: nix-build failed with status $status"
    result "$what: works"
}

result "running as root: $(yesNo test "$(id -u)" -eq 0)"

echo "=== 1: the folder is read-only and empty"
if [[ $(id -u) -eq 0 ]]; then
    result "1 read-only folder: not tried, root can write everywhere"
else
    rm -rf "$load"
    mkdir "$load"
    chmod 555 "$load"
    broken "1 read-only folder" "$load" '[ { name = "folder"; } ]' "${remote[@]}"
    chmod 755 "$load"
    works "1 repaired" '[ { name = "folder"; } ]' "${remote[@]}"
fi

echo "=== 2: a file is in the place of the folder"
rm -rf "$load"
: > "$load"
broken "2 file instead of folder" "$load" '[ { name = "file"; } ]' "${remote[@]}"
rm "$load"
works "2 repaired" '[ { name = "file"; } ]' "${remote[@]}"

echo "=== 3: main-lock"
block "$load/main-lock"
broken "3 main-lock" "$load/main-lock" '[ { name = "main"; } ]' "${remote[@]}"
unblock "$load/main-lock"
works "3 repaired" '[ { name = "main"; } ]' "${remote[@]}"

echo "=== 4: the slot file of one machine, the other machine is free"
slot="$load/ssh-ng:__localhost-0"
[[ -e $slot ]] || fail "the slot files have other names: $(ls "$load")"
block "$slot"
broken "4 slot file of machine A, a build for A or B" "$slot" '[ { name = "slot"; } ]' "${remote[@]}"
works "4 meanwhile, a build for B only" '[ { name = "slot-b"; features = [ "b" ]; } ]' "${remote[@]}"
unblock "$slot"
works "4 repaired" '[ { name = "slot"; } ]' "${remote[@]}"

echo "=== 5: the upload lock of one machine, with --keep-going"
uploadLock="$load/ssh-ng:__localhost.upload-lock"
[[ -e $uploadLock ]] || fail "the upload lock has another name: $(ls "$load")"
block "$uploadLock"
builds='[ { name = "upload-a"; features = [ "a" ]; } { name = "upload-b"; features = [ "b" ]; } ]'
broken "5 upload lock of machine A" "$uploadLock" "$builds" "${remote[@]}" --keep-going
grepQuiet "copying path '[^']*-worst-locks-upload-b'.* from 'ssh-ng://localhost" "$log" \
    || fail "5: --keep-going, but the build on the other machine was not finished"
result "5 meanwhile, the build on machine B: works"
unblock "$uploadLock"
works "5 repaired" "$builds" "${remote[@]}"

echo "=== 6: the client could build it without any machine"
if [[ $NIX_REMOTE == daemon ]]; then
    result "6 main-lock, but a local build is possible: not tried with a daemon"
else
    # The usual store of the test this time. It is also the store of the machine, so nothing may be built there.
    mkdir -p "$NIX_STATE_DIR/current-load"
    block "$NIX_STATE_DIR/current-load/main-lock"
    broken "6 main-lock, but a local build is possible" "$NIX_STATE_DIR/current-load/main-lock" \
        '[ { name = "local"; } ]' --builders "ssh-ng://localhost - - 1 1" --max-jobs 1
    works "6 meanwhile, with --builders ''" '[ { name = "local"; } ]' --builders "" --max-jobs 1
    unblock "$NIX_STATE_DIR/current-load/main-lock"
fi

echo "=== 7: main-lock breaks while a long build runs"

cat > "$TEST_ROOT/running.nix" <<'NIX'
{ configNix, sync, round }:
with import configNix;
let
  build = machine: name: attrs: mkDerivation ({
    name = "worst-locks-${round}-${name}";
    requiredSystemFeatures = [ machine ];
  } // attrs);

  waitFor = file: ''
    i=0
    while [ ! -e ${sync}/${round}-${file} ]; do
      i=$((i + 1))
      [ $i -lt 1200 ] || exit 1
      sleep 0.1
    done
  '';

  long = build "b" "long" {
    buildCommand = ''
      echo $$ > ${sync}/${round}-long
      ${waitFor "end"}
      echo done > $out
    '';
  };
  early = build "a" "early" {
    buildCommand = ''
      touch ${sync}/${round}-early
      ${waitFor "go"}
      echo done > $out
    '';
  };
  # Needs a machine when `early` is done.
  late = build "a" "late" {
    inherit early;
    buildCommand = "echo done > $out";
  };
in
[ long late ]
NIX

# running ROUND ARGUMENT...: start the long build, then break main-lock and make the client need it. Sets `builder`.
running() {
    local round="$1"
    shift
    startClient nix-build "$TEST_ROOT/running.nix" --argstr configNix "$config_nix" --argstr sync "$sync" \
        --argstr round "$round" --no-out-link "${remote[@]}" "$@"
    waitFor 60 test -s "$sync/$round-long" || fail "the long build did not start"
    waitFor 60 test -e "$sync/$round-early" || fail "the early build did not start"
    builder=$(< "$sync/$round-long")
    runs "$builder" || fail "the builder of the long build does not run"
    block "$load/main-lock"
    broke=$(now)
    touch "$sync/$round-go"
}

builderEnded() {
    ! runs "$builder"
}

running stop
waitClient 60 || fail "the client did not end"
result "7 without --keep-going: the client gave up $(($(now) - broke)) ms later with status $status"
[[ $status -ne 0 ]] || fail "7: the client says that everything was built"
clearError "7 without --keep-going" "$load/main-lock"
waitFor 30 builderEnded || fail "7: the long build still runs on the machine"
result "7 without --keep-going: the long build on the other machine was stopped, its work is lost"
unblock "$load/main-lock"

running keep --keep-going
waitFor 60 atLeast 1 "copying path '[^']*-worst-locks-keep-early'.* from 'ssh-ng://localhost" \
    || fail "the early build did not end"
sleep 3
result "7 with --keep-going: 3 s later the user has been told about it: $(yesNo atLeast 1 "main-lock")"
runs "$builder" || fail "7: --keep-going, but the long build was stopped"
touch "$sync/keep-end"
waitClient 60 || fail "the client did not end"
result "7 with --keep-going: the long build went on. The client ended with status $status, the user sees:"
while IFS= read -r line; do
    result "    $line"
done < <(messages)
[[ $status -ne 0 ]] || fail "7: the client says that everything was built"
clearError "7 with --keep-going" "$load/main-lock"
longPath=$(sed -n "s/^copying path '\([^']*-worst-locks-keep-long\)'.* from .*/\1/p" "$log")
[[ $longPath ]] || fail "7: the output of the long build was not copied"
nix path-info --store "$clientStore" "$longPath" > /dev/null || fail "7: the output of the long build is missing"
result "7 with --keep-going: the output of the long build is there"
unblock "$load/main-lock"

waitFor 30 noMachineDaemon || fail "$(machineDaemons | wc -l) daemons still run on the machine"
