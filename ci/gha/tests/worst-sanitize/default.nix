/**
  Builds Nix with the guards of the compiler ("sanitizers") and runs only the
  tests that matter for remote builds inside the worker.

  `guard`:
  - `asan`: AddressSanitizer and UndefinedBehaviorSanitizer, with clang, as in
    `ci/gha/tests/wrapper.nix`.
  - `tsan`: ThreadSanitizer, with gcc, as `buildWithTSan` in
    `packaging/hydra.nix`.

  `fibers`, how Boost switches between the stacks of our coroutines:
  - `production`: as in a normal build. Boost does not tell the guard about it.
  - `annotated`: with `ucontext`, which tells the guard about each switch. All
    stacks of a thread then share the state of C++ exceptions, as on macOS.

  The results succeed even if a test failed. They only collect what was printed,
  and `report.py` next to this file decides.

  All arguments are strings, for `--argstr`.
*/
{
  nixFlake ? builtins.getFlake ("git+file://" + toString ../../../..),
  system ? builtins.currentSystem,
  pkgs ? nixFlake.inputs.nixpkgs.legacyPackages.${system},
  guard ? "asan",
  fibers ? "production",
  # Names of functional tests, with wildcards and with spaces between them. By
  # default the tests of remote builds and of the build hook.
  tests ? "",
  # How many functional tests run at the same time.
  processes ? if guard == "asan" then "4" else "2",
  # The functional tests are stopped after this time. What ran so far is kept.
  minutes ? "25",
}:

let
  inherit (pkgs) lib;

  # A pattern that fits no test is an error in Meson, and the code before the
  # change has no `build-hook-*` test.
  testNames =
    if tests != "" then
      tests
    else if builtins.pathExists ../../../../tests/functional/build-hook-async.sh then
      "build-remote* build-hook-*"
    else
      "build-remote-*";

  isASan =
    assert lib.assertOneOf "guard" guard [
      "asan"
      "tsan"
    ];
    guard == "asan";

  isAnnotated =
    assert lib.assertOneOf "fibers" fibers [
      "production"
      "annotated"
    ];
    fibers == "annotated";

  guardFlags =
    if isASan then
      [
        "-fsanitize=address,undefined"
        "-shared-libasan"
      ]
    else
      [ "-fsanitize=thread" ];

  guardDefine = if isASan then "BOOST_USE_ASAN" else "BOOST_USE_TSAN";

  # Boost and everything that includes its headers must agree on these.
  fiberFlags = lib.optionals isAnnotated [
    "-DBOOST_USE_UCONTEXT"
    "-D${guardDefine}"
  ];

  base = nixFlake.lib.makeComponents {
    inherit pkgs;
    getStdenv = p: if isASan then p.clangStdenv else p.stdenv;
  };

  inherit
    (base.callPackage (
      { boost }:
      {
        inherit boost;
      }
    ) { })
    boost
    ;

  annotatedBoost =
    (boost.override (old: {
      extraB2Args = old.extraB2Args ++ [
        "context-impl=ucontext"
        "define=${guardDefine}"
      ];
    })).overrideAttrs
      (old: {
        # With `ucontext`, Boost leaves out `make_fcontext`, which its old
        # `boost_coroutine` library still needs.
        postPatch = (old.postPatch or "") + ''
          sed -i '/^# ucontext_t/,/^# WinFiber/ s/: continuation.cpp/: asm_sources fcontext.cpp continuation.cpp/' \
            libs/context/build/Jamfile.v2
          grep -q 'asm_sources fcontext.cpp continuation.cpp' libs/context/build/Jamfile.v2
        '';
      });

  components = base.overrideScope (
    final: prev:
    {
      withASan = isASan;
      withUBSan = isASan;
      withTSan = !isASan;

      # The garbage collector of the evaluator does not work with the guards.
      nix-expr = prev.nix-expr.override { enableGC = false; };
      # The guards bring their own `malloc`.
      nix-cli = prev.nix-cli.override { withMimalloc = false; };

      mesonComponentOverrides = finalAttrs: prevAttrs: {
        # Keep the line numbers inside the binaries, where the guards look.
        separateDebugInfo = false;
        dontStrip = true;

        env = (prevAttrs.env or { }) // {
          CFLAGS = "-g1";
          CXXFLAGS = toString ([ "-g1" ] ++ fiberFlags);
        };

        # `boost/context/detail/exception.hpp` and the `ucontext` header both
        # define `forced_unwind`. Some unit tests include the first one.
        postPatch =
          (prevAttrs.postPatch or "")
          + lib.optionalString isAnnotated ''
            find . -type f -name '*.cc' -exec \
              sed -i 's,boost/context/detail/exception.hpp,boost/context/fiber.hpp,' {} +
          '';
      };
    }
    // lib.optionalAttrs isAnnotated {
      boost = annotatedBoost;
    }
  );

  # Runs a program with the options of the guard. Every process writes its alarms
  # to its own file, `$ALARMS/$TEST_NAME/alarm.<process id>`. Otherwise nobody
  # sees the alarms of a daemon in the background.
  withGuard = pkgs.writeShellScript "with-guard" (
    ''
      mkdir -p "$ALARMS/$TEST_NAME"
      log=$ALARMS/$TEST_NAME/alarm
    ''
    + (
      if isASan then
        ''
          export ASAN_SYMBOLIZER_PATH=${lib.getBin pkgs.llvmPackages.libllvm}/bin/llvm-symbolizer
          # The functional tests set `ASAN_OPTIONS` too. The last value wins.
          options=detect_leaks=0:abort_on_error=1:print_summary=1
          options+=:handle_segv=2:handle_sigbus=2:handle_abort=1:log_path=$log
          export ASAN_OPTIONS=''${ASAN_OPTIONS-}:$options
          export UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=0:log_path=$log
        ''
      else
        ''
          # Go on after an alarm, so that one alarm does not hide the next one.
          # The daemon starts threads after a fork, hence `die_after_fork`.
          options=halt_on_error=0:exitcode=0:abort_on_error=1:die_after_fork=0
          options+=:atexit_sleep_ms=0:second_deadlock_stack=1:history_size=7
          options+=:handle_segv=2:handle_sigbus=2:handle_abort=1:log_path=$log
          export TSAN_OPTIONS=$options
        ''
    )
    + ''
      exec "$@"
    ''
  );

  /**
    Does the guard work inside our two kinds of coroutines at all?
  */
  guardCheck = components.callPackage (
    { stdenv, boost }:
    stdenv.mkDerivation {
      name = "worst-sanitize-guard-check";
      __structuredAttrs = true;
      strictDeps = true;
      buildInputs = [ boost ];
      buildCommand = ''
        export ALARMS=$out/alarms
        mkdir -p "$ALARMS"

        $CXX -std=c++23 -O2 -g1 -fno-omit-frame-pointer \
          ${toString (guardFlags ++ fiberFlags)} \
          ${./guard-check.cc} -o guard-check -lboost_context

        for mode in clean clean-threads clean-exception clean-many-errors \
          ${if isASan then "use-after-free overflow" else "race race-after-fork"}; do
          status=0
          TEST_NAME=guard-$mode timeout --kill-after=10 120 \
            ${withGuard} ./guard-check "$mode" &> "$out/guard-$mode.txt" || status=$?
          echo "$status" > "$out/guard-$mode.status"
        done
      '';
    }
  ) { };

  # The data that `src/libstore-tests/package.nix` gives to its unit tests.
  storeTestData = lib.fileset.toSource {
    root = ../../../..;
    fileset = lib.fileset.unions [
      ../../../../src/libstore-tests/data
      ../../../../tests/functional/derivation
    ];
  };

  /**
    The unit tests of the code that the change touches.
  */
  unitTests =
    pkgs.runCommand "worst-sanitize-unit-tests"
      {
        __structuredAttrs = true;
        strictDeps = true;
        nativeBuildInputs = [
          pkgs.writableTmpDirAsHomeHook
          pkgs.openssl
          pkgs.python3
        ];
      }
      ''
        export ALARMS=$out/alarms
        mkdir -p "$ALARMS"

        # One process for each group, so that a crash ends only its own group.
        run() {
          local program=$1 group status
          shift
          for group in "$@"; do
            status=0
            TEST_NAME=unit-$group timeout --kill-after=10 120 ${withGuard} "$program" \
              --gtest_filter="$group.*" --gtest_output="json:$out/unit-$group.json" \
              &> "$out/unit-$group.txt" || status=$?
            echo "$status" > "$out/unit-$group.status"
          done
        }

        export _NIX_TEST_UNIT_DATA=${../../../../src/libutil-tests/data}
        run ${lib.getExe components.nix-util-tests} \
          AsyncFdTest sourceToSink SpawnTest spawnProgram runProgram runProgram2 \
          MonitorFdHup SignalCallbacks Pool MessageWithFds BufferedSourceReadLine \
          ReadLine FdSource closeExtraFDs

        export _NIX_TEST_UNIT_DATA=${storeTestData}/src/libstore-tests/data
        export NIX_REMOTE=$HOME/store
        run ${lib.getExe components.nix-store-tests} \
          machineRunsInProcess machineSelection MachineSlotTest serveBuildHook \
          WorkerProtoTest SSHStore MountedSSHStore WorkerSubstitutionTest
      '';

  /**
    The functional tests.
  */
  functionalTests = components.nix-functional-tests.overrideAttrs {
    checkPhase = ''
      runHook preCheck

      export ALARMS=$NIX_BUILD_TOP/alarms
      mkdir "$ALARMS"
      # Meson puts the name of the wrapper into the names of its log files.
      ln -s ${withGuard} with-guard
      read -ra tests <<< ${lib.escapeShellArg testNames}

      ninja -j"$NIX_BUILD_CORES" meson-test-prereq
      meson test --no-rebuild --list --suite main "''${tests[@]}" > chosen.txt

      run() {
        local log=$1 minutes=$2 processes=$3
        shift 3
        timeout --kill-after=60 "$minutes"m \
          meson test --no-rebuild --suite main --print-errorlogs \
          --wrapper "$PWD/with-guard" --logbase "$log" \
          --timeout-multiplier 2 --num-processes "$processes" "$@" || true
      }

      run first ${minutes} ${processes} "''${tests[@]}"

      # Once more and alone, to tell a test that was only slow from a broken one.
      jq -rR 'fromjson? | select(.is_fail) | .name | sub(".*[:/ ]"; "")' \
        meson-logs/first-with-guard.json > failed.txt
      readarray -t failed < failed.txt
      if [ ''${#failed[@]} -gt 0 ]; then
        run again 10 1 "''${failed[@]}"
      fi

      runHook postCheck
    '';
    installPhase = ''
      mkdir "$out"
      cp -r "$ALARMS" "$out/alarms"
      cp chosen.txt meson-logs/*-with-guard.* "$out/"
    '';
    dontFixup = true;
  };
in

{
  inherit
    components
    guardCheck
    unitTests
    functionalTests
    ;
}
