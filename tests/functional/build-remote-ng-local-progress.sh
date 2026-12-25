#!/usr/bin/env bash

# While a remote build is running, the client does local builds, and the remote
# one does not count for `--max-jobs`.

source common.sh

requireSandboxSupport
requiresUnprivilegedUserNamespaces
[[ "${busybox-}" =~ busybox ]] || skipTest "no busybox"

source build-remote-ng-common.sh

# Avoid store dir being inside sandbox build-dir.
unset NIX_STORE_DIR
store="$TEST_ROOT/client"
echo "extra-sandbox-paths = $sync" >> "$test_nix_conf"
mkfifo "$sync/remote-started" "$sync/local-done"

# The remote build ends only after two local ones in a row. They use nothing but
# what is built into the shell, as there are no other programs in the sandbox.
cat > "$TEST_ROOT/test.nix" <<'NIX'
{ busybox }:
let
  inherit (import ./config.nix) system;
  sync = toString ./sync;
  mk = name: args: script: derivation ({
    name = "remote-ng-local-progress-${name}";
    inherit system;
    builder = busybox;
    args = [ "sh" "-e" "-c" script ];
  } // args);
  remote = mk "remote" { requiredSystemFeatures = [ "remote-only" ]; } ''
    echo started > ${sync}/remote-started
    read x < ${sync}/local-done
    echo $x > $out
  '';
  local1 = mk "local-1" { preferLocalBuild = true; } ''
    read x < ${sync}/remote-started
    echo $x > $out
  '';
  local2 = mk "local-2" { preferLocalBuild = true; } ''
    read x < ${local1}
    echo finished > ${sync}/local-done
    echo $x > $out
  '';
in
mk "top" { preferLocalBuild = true; } ''
  read a < ${remote}
  read b < ${local2}
  echo $a $b > $out
''
NIX

runClient 0 --argstr busybox "$busybox" --max-jobs 1 \
    --builders "ssh-ng://localhost?remote-store=$TEST_ROOT/machine?system-features=remote-only - - 1 1 remote-only"
checkOutputs 1
[[ $(nix store cat --store "$store" "$(< "$outPaths")") == "finished started" ]]
[[ $(grep -c "building '.*' on 'ssh-ng://localhost" "$log") -eq 1 ]]
grepQuiet "building '.*-remote-ng-local-progress-remote.drv' on 'ssh-ng://localhost" "$log"
noHelper
