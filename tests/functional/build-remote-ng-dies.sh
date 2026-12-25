#!/usr/bin/env bash

# A machine that dies during the upload, the build or the download fails the
# build, but neither hangs the client nor leaves something behind that is in the
# way of the next one.

source common.sh
source build-remote-ng-common.sh

# Each of them dies only the first time, after some of the 4 MB have been sent.
# `dd` passes on every byte at once, while `head` would keep the greeting.
makeMachine dies-upload "system-features = upload" <<'SH'
if mkdir "$sync/upload-died" 2> /dev/null; then
    dd bs=1 count=300000 2> /dev/null | nix-daemon "$@"
    exit
fi
exec nix-daemon "$@"
SH
# The build kills it.
makeMachine dies-build "system-features = build" <<'SH'
echo $$ > "$sync/build-pid"
exec nix-daemon "$@"
SH
makeMachine dies-download "system-features = download" <<'SH'
if mkdir "$sync/download-died" 2> /dev/null; then
    nix-daemon "$@" | dd bs=1 count=300000 2> /dev/null
    exit
fi
exec nix-daemon "$@"
SH

head -c 4000000 /dev/urandom > "$TEST_ROOT/big"

cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  upload = mkDerivation {
    name = "remote-ng-dies-upload";
    requiredSystemFeatures = [ "upload" ];
    big = ./big;
    buildCommand = "cp $big $out";
  };
  build = mkDerivation {
    name = "remote-ng-dies-build";
    requiredSystemFeatures = [ "build" ];
    buildCommand = ''
      if mkdir ${sync}/build-died 2> /dev/null; then
        read -r pid < ${sync}/build-pid
        kill -KILL $pid
        exec sleep 100
      fi
      echo built > $out
    '';
  };
  download = mkDerivation {
    name = "remote-ng-dies-download";
    requiredSystemFeatures = [ "download" ];
    buildCommand = "head -c 4000000 /dev/urandom > $out";
  };
}
NIX

machines=
for stage in upload build download; do
    machines+="ssh-ng://localhost?remote-program=dies-$stage - - 1 1 $stage $stage ; "
done

for stage in upload build download; do
    runClient 1 -A "$stage" --builders "$machines"
    [[ -d $sync/$stage-died ]]
    grepQuiet "Cannot build '.*-remote-ng-dies-$stage.drv'" "$log"
    noHelper
    waitUntil gone "$sync/pids-dies-$stage"
done
[[ ! -s $outPaths ]]
grepQuiet "copying outputs from" "$log"

# Now with machines that live, and with the same locks.
runClient 0 --builders "$machines"
checkOutputs 3
noHelper
while read -r outPath; do
    nix store cat --store "$store" "$outPath" > "$TEST_ROOT/output"
    case $outPath in
        *-upload) cmp "$TEST_ROOT/big" "$TEST_ROOT/output" ;;
        *-build) [[ $(< "$TEST_ROOT/output") == built ]] ;;
        *-download) [[ $(wc -c < "$TEST_ROOT/output") -eq 4000000 ]] ;;
    esac
done < "$outPaths"

# A build on another machine is not affected.
cat > "$TEST_ROOT/test.nix" <<'NIX'
with import ./lib.nix;
{
  dies = mkDerivation {
    name = "remote-ng-dies-one";
    requiredSystemFeatures = [ "build" ];
    buildCommand = ''
      ${waitFor "${sync}/other-started"}
      read -r pid < ${sync}/build-pid
      kill -KILL $pid
      exec sleep 100
    '';
  };
  lives = mkDerivation {
    name = "remote-ng-dies-other";
    requiredSystemFeatures = [ "upload" ];
    buildCommand = ''
      echo $out > ${sync}/other-started
      ${waitFor "${sync}/release"}
      echo > $out
    '';
  };
}
NIX
startClient --keep-going --builders "$machines"
waitUntil logged 1 "building derivation '.*-remote-ng-dies-one.drv': done"
touch "$sync/release"
finishClient 1
grepQuiet "Cannot build '.*-remote-ng-dies-one.drv'" "$log"
grepQuietInverse "Cannot build '.*-remote-ng-dies-other.drv'" "$log"
nix path-info --store "$store" "$(< "$sync/other-started")"
