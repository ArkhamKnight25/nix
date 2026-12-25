#!/usr/bin/env bash

source common.sh

requireDaemonNewerThan "2.37.0pre20261225"
TODO_NixOS

cat > "$TEST_ROOT/hook.sh" <<EOF
#!/bin/sh
printf "# decline-" | tee "$TEST_ROOT/asked"
timeout 60 sh -c 'until [ -e "$TEST_ROOT/marker" ]; do sleep 1; done' && echo permanently
EOF
chmod +x "$TEST_ROOT/hook.sh"

# shellcheck disable=SC2016
nix-build --no-out-link --option build-hook "$TEST_ROOT/hook.sh" -E '
  with import '"${config_nix}"';
  let dep = mkDerivation { name = "dep"; preferLocalBuild = true; buildCommand = "echo > $out"; }; in
  [
    (mkDerivation { name = "asks"; buildCommand = "echo > $out"; })
    (mkDerivation { name = "queued"; buildCommand = "echo > $out"; })
    (mkDerivation { name = "local"; preferLocalBuild = true; inherit dep; buildCommand = "touch '"$TEST_ROOT/marker"'; echo > $out"; })
  ]
'
[[ -e "$TEST_ROOT/asked" ]]

# A machine that never answers.
cat > "$TEST_ROOT/hangs.sh" <<EOF
#!/bin/sh
touch "$TEST_ROOT/connecting.\$\$"
exec sleep 1000
EOF
chmod +x "$TEST_ROOT/hangs.sh"

# Both remote builds log in at once, other builds go on meanwhile, and a
# failure stops the remote ones.
status=0
# shellcheck disable=SC2016
timeout 60 nix-build -vvv --no-out-link --builders "ssh-ng://localhost?remote-program=$TEST_ROOT/hangs.sh - - 2" -E '
  with import '"${config_nix}"';
  [
    (mkDerivation { name = "remote-1"; buildCommand = "echo > $out"; })
    (mkDerivation { name = "remote-2"; buildCommand = "echo > $out"; })
    (mkDerivation { name = "fails"; preferLocalBuild = true; buildCommand = "until set -- '"$TEST_ROOT/connecting"'.*; [ $# = 2 ]; do sleep 1; done; exit 1"; })
  ]
' 2> "$TEST_ROOT/log" || status=$?
[[ $status == 1 || $status == 100 ]]
grepQuiet "connecting to 'ssh-ng://localhost" "$TEST_ROOT/log"
grepQuietInverse "starting build hook" "$TEST_ROOT/log"
