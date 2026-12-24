# Runs only some functional tests, and prints what they saw also when all is well:
#
#   nix build -L --file tests/functional/worst-strange.nix
#   nix build -L --file tests/functional/worst-strange.nix --argstr tests worst-strange-cut
#
# The tests must be in the list in `meson.build`.
{
  tests ? "worst-strange-*",
}:

let
  # The files of this checkout that git knows, also with changes that are not committed.
  flake = builtins.getFlake ("git+file://" + toString ../..);
in

flake.packages.${builtins.currentSystem}.nix-functional-tests.overrideAttrs (_: {
  checkPhase = ''
    runHook preCheck

    status=0
    meson test --no-rebuild --num-processes "$NIX_BUILD_CORES" --timeout-multiplier 5 \
      --print-errorlogs --max-lines 300 "${tests}" || status=$?

    echo "=== What the tests saw"
    LC_ALL=C awk '/^test: / { print "--- " $NF } /^result: / || /^RESULT /' meson-logs/testlog.txt
    (exit "$status")

    runHook postCheck
  '';
})
