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
