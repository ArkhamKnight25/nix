# The builds of the worst-bigdata tests.
#
# In the folder `sync` the builders and the test tell each other how far they are. Every builder
# ends by itself, also when nobody answers.
{
  configNix,
  sync,
  # Part of most names, so that a test can do the same build again.
  kind ? "x",
  # Store paths of big files.
  input ? null,
  inputs ? [ ],
  # A big file outside of the store, and its hash.
  data ? null,
  dataHash ? null,
}:

with import configNix;

let
  # The time in microseconds, in bash.
  now = "\${EPOCHREALTIME/[^0-9]/}";

  # Waits until the ticker and the gate run, but not for ever. Also in bash.
  waitForBoth = ''
    for ((i = 0; i < 1200; i++)); do
      if [[ -e ${sync}/ticker-runs && -e ${sync}/gate-runs ]]; then break; fi
      sleep 0.05
    done
  '';
in
rec {

  small = mkDerivation {
    name = "worst-bigdata-small";
    requiredSystemFeatures = [ "other" ];
    buildCommand = "sleep 1; echo > $out";
  };

  # Prints the time 20 times a second. The test sees how late the lines arrive.
  ticker = mkDerivation {
    name = "worst-bigdata-ticker-${kind}";
    requiredSystemFeatures = [ "other" ];
    buildCommand = ''
      touch ${sync}/ticker-runs
      for ((i = 0; i < 4000; i++)); do
        if [[ -e ${sync}/stop ]]; then break; fi
        echo "tick ${now}"
        sleep 0.05
      done
      echo > $out
    '';
  };

  # Ends when the file `open` is there. What needs it becomes ready in that moment.
  gate = mkDerivation {
    name = "worst-bigdata-gate-${kind}";
    requiredSystemFeatures = [ "other" ];
    buildCommand = ''
      touch ${sync}/gate-runs
      for ((i = 0; i < 4000; i++)); do
        if [[ -e ${sync}/open ]]; then break; fi
        sleep 0.05
      done
      echo > $out
    '';
  };

  # On the machine that is not busy with the big build.
  other = mkDerivation {
    name = "worst-bigdata-other-${kind}";
    requiredSystemFeatures = [ "other" ];
    buildCommand = "cat ${gate} > $out";
  };

  # On the machine that is busy with the big build.
  same = mkDerivation {
    name = "worst-bigdata-same-${kind}";
    requiredSystemFeatures = [ "big" ];
    buildCommand = "cat ${gate} > $out";
  };

  # Ends when the ticker and the gate run.
  begin = mkDerivation {
    name = "worst-bigdata-begin-${kind}";
    requiredSystemFeatures = [ "other" ];
    buildCommand = ''
      ${waitForBoth}
      echo > $out
    '';
  };

  # Reads all of its big input and makes a result of 500 MiB. The upload of the input starts when
  # `begin` has ended.
  big = mkDerivation {
    name = "worst-bigdata-big-${kind}";
    requiredSystemFeatures = [ "big" ];
    input = builtins.storePath input;
    buildCommand = ''
      cat ${begin}
      echo "${now}" > ${sync}/big_started
      sha256sum < "$input" > ${sync}/input-sum
      sleep 5
      head -c 500M /dev/urandom > $out
      sha256sum < $out > ${sync}/result-sum
      echo "${now}" > ${sync}/big_built
    '';
  };

  # Prints at least 300,000 lines, and goes on until the file `enough` is there, but not for ever.
  # Starts when the ticker and the gate run.
  noisy = mkDerivation {
    name = "worst-bigdata-noisy-${kind}";
    requiredSystemFeatures = [ "big" ];
    buildCommand = ''
      ${waitForBoth}
      echo "${now}" > ${sync}/noisy_started
      SECONDS=0
      n=0
      while ((n < 3000000 && SECONDS < 100)); do
        seq -f 'noise %.0f src/libstore/build/derivation-building-goal.cc:1234:note:this-is-only-noise' $((n + 1)) $((n + 10000))
        n=$((n + 10000))
        if ((n == 20000)); then echo "${now}" > ${sync}/open; fi
        if ((n >= 300000)) && [[ -e ${sync}/enough ]]; then break; fi
      done
      echo $n > ${sync}/noisy-lines
      echo > $out
    '';
  };

  # A result of the size of `data`. With the kind `hash` its hash is known before, like a download.
  result = mkDerivation (
    {
      name = "worst-bigdata-result-${kind}";
      requiredSystemFeatures = [ "big" ];
      buildCommand = ''
        sleep 2
        cat ${data} > $out
        echo "${now}" > ${sync}/result_built
      '';
    }
    // (
      if kind == "hash" then
        {
          outputHashMode = "flat";
          outputHashAlgo = "sha256";
          outputHash = dataHash;
        }
      else
        { }
    )
  );

  # One build for each of three machines. The results are made at the same time.
  three = builtins.genList (
    i:
    let
      n = toString i;
    in
    mkDerivation {
      name = "worst-bigdata-three-${n}";
      requiredSystemFeatures = [ "m${n}" ];
      input = builtins.storePath (builtins.elemAt inputs i);
      buildCommand = ''
        touch ${sync}/started_${n}
        for ((i = 0; i < 1200; i++)); do
          if [[ -e ${sync}/started_0 && -e ${sync}/started_1 && -e ${sync}/started_2 ]]; then break; fi
          sleep 0.05
        done
        sleep 1
        cat "$input" > $out
      '';
    }
  ) 3;
}
