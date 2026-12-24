# Many remote builds over real ssh: how much they cost, two programs that use the same
# machine, a program that is killed, builds that fail, and many programs that log in at
# the same moment. What the test sees is printed as lines that start with `RESULT `.
# A step that fails does not stop the others.
{
  config,
  lib,
  hostPkgs,
  ...
}:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  builderNames = [
    "builder1"
    "builder2"
  ];

  # Every build writes down when it ran, and on which machine.
  expr = pkgs.writeText "worst-busy.nix" ''
    { name, count, seconds ? "0", half ? false, both ? 0 }:
    let
      utils = builtins.storePath ${utils};
      build = name: n: derivation {
        name = "busy-''${name}-''${toString n}";
        system = "i686-linux";
        PATH = "''${utils}/bin";
        builder = "''${utils}/bin/sh";
        args = [ "-c" (builtins.concatStringsSep "; " [
          "read -r start rest < /proc/uptime"
          "echo marker-''${name}"
          "sleep ''${seconds}"
          (if half && builtins.bitAnd n 1 == 1 then "exit 1" else "true")
          "read -r end rest < /proc/uptime"
          "read -r boot < /proc/sys/kernel/random/boot_id"
          "echo $start $end $boot > $out"
        ]) ];
      };
      builds = name: count: builtins.genList (n: build name (n + 1)) count;
    in
    builds name count ++ builds "both" both
  '';

  # One `nix-build` that leaves its outputs, its messages and its exit status in files.
  # Usage: program NAME DIRECTORY ARGUMENTS...
  program = pkgs.writeShellScript "program" ''
    name=$1 dir=$2
    shift 2
    status=0
    timeout -k 10 300 nix-build ${expr} --no-out-link --argstr name "$name" "$@" \
      > "$dir/$name.out" 2> "$dir/$name.log" || status=$?
    echo "$status" > "$dir/$name.exit"
  '';

  # First in the PATH, these count how often Nix starts its helper program and `ssh`.
  countStarts =
    name:
    pkgs.writeShellScriptBin name ''
      echo ${name} >> /tmp/started
      exec /run/current-system/sw/bin/${name} "$@"
    '';

  counting = pkgs.symlinkJoin {
    name = "counting";
    paths = [
      (countStarts "nix")
      (countStarts "ssh")
    ];
  };

  measure = ../functional/worst-busy-measure.sh;

  machine = {
    services.openssh.enable = true;
    virtualisation.writableStore = true;
    virtualisation.memorySize = 2048;
    virtualisation.cores = 2;
    nix.settings.sandbox = true;
    nix.settings.substituters = lib.mkForce [ ];
  };
in

{
  config = {
    name = lib.mkDefault "worst-busy";

    nodes = {
      builder1 = machine;
      builder2 = machine;

      # Refuses every login beyond two that are in progress.
      strict = {
        imports = [ machine ];
        services.openssh.settings.MaxStartups = "2:100:2";
      };

      client = {
        nix.settings.max-jobs = 0; # force remote building
        nix.settings.substituters = lib.mkForce [ ];
        nix.settings.trusted-users = [ "alice" ];
        nix.distributedBuilds = true;
        nix.buildMachines = map (hostName: {
          inherit hostName;
          sshUser = "root";
          sshKey = "/root/.ssh/id_ed25519";
          system = "i686-linux";
          maxJobs = 10;
          protocol = "ssh-ng";
        }) builderNames;
        users.users.alice.isNormalUser = true;
        virtualisation.writableStore = true;
        virtualisation.additionalPaths = [ utils ];
        virtualisation.memorySize = 3072;
        virtualisation.cores = 2;
        programs.ssh.extraConfig = "ConnectTimeout 30";
      };
    };

    testScript = ''
      # fmt: off
      import re
      import subprocess
      import time

      expr = "${expr}"
      program = "${program}"
      builders = [${lib.concatStringsSep ", " builderNames}]

      start_all()

      # Create an SSH key on the client, and install it on the machines.
      subprocess.run([
        "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
      ], capture_output=True, check=True)
      client.succeed("mkdir -p -m 700 /root/.ssh")
      client.copy_from_host("key", "/root/.ssh/id_ed25519")
      client.succeed("chmod 600 /root/.ssh/id_ed25519")
      client.wait_for_unit("network-addresses-eth1.service")

      for b in builders + [strict]:
          b.succeed("mkdir -p -m 700 /root/.ssh")
          b.copy_from_host("key.pub", "/root/.ssh/authorized_keys")
          b.wait_for_unit("sshd")
          b.wait_for_unit("multi-user.target")
          b.wait_for_unit("network-addresses-eth1.service")
          # `-n` keeps ssh off the driver's stdin. The timeout and retries
          # stop a stuck first connection from hanging the test.
          client.wait_until_succeeds(
              f"timeout 30 ssh -n -o StrictHostKeyChecking=no {b.name} 'echo hello world'", timeout=180
          )

      # Every build writes this number into its output.
      boots = {b.succeed("cat /proc/sys/kernel/random/boot_id").strip(): b.name for b in builders}

      results: list[str] = []
      failed: list[str] = []

      def result(text):
          """Print a line now, and once more at the end."""
          results.append(f"RESULT {text}")
          print(results[-1], flush=True)

      def lines(machine, command):
          """How many lines a command prints. It may print none."""
          return int(machine.execute(f"{command} | wc -l")[1])

      def logins():
          return sum(lines(b, "journalctl --no-pager | grep 'Accepted publickey'") for b in builders)

      def only(host, slots):
          """Use one machine instead of the two from the configuration."""
          return f"--builders 'ssh-ng://root@{host} i686-linux /root/.ssh/id_ed25519 {slots} 1'"

      def as_alice(command):
          """She is a normal user, so the daemon does the work for her."""
          return f'su --login alice -c "{command}"'

      def runs_of(files):
          """What the builds wrote into their outputs, as (path, start, end, machine)."""
          paths = client.succeed(f"sort -u {files}").split()
          assert paths, f"there are no outputs in {files}"
          texts = client.succeed(f"cat $(sort -u {files})").splitlines()
          assert len(texts) == len(paths), f"{len(paths)} outputs, but {len(texts)} lines in them"
          runs = []
          for path, text in zip(paths, texts):
              start, end, boot = text.split()
              runs.append((path, float(start), float(end), boots[boot]))
          return runs

      def most_at_once(runs):
          """The most builds that ran at the same time, for each machine."""
          most = {}
          for name in sorted({run[3] for run in runs}):
              events = []
              for _, start, end, machine in runs:
                  if machine == name:
                      # The clock moves in steps of 0.01 seconds. When one build ends
                      # and another one starts in the same step, they did not overlap.
                      events += [(start, 1), (max(end, start + 0.01), -1)]
              running = 0
              most[name] = 0
              for _, change in sorted(events):
                  running += change
                  most[name] = max(most[name], running)
          return most

      # 200 tiny builds at once on two machines with 10 slots each.
      def many():
          count = 200
          client.succeed(
              f"nix-instantiate {expr} --argstr name many --arg count {count} > /tmp/many/drvs 2> /tmp/many/instantiate.log"
          )
          client.succeed("rm -f /tmp/started; touch /tmp/started")
          logins_before = logins()
          status, _ = client.execute(
              'env "PATH=${counting}/bin:$PATH" NIX_BIN_DIR=${counting}/bin bash ${measure}'
              " /tmp/many 500 nix-store --realise $(cat /tmp/many/drvs)"
          )
          helpers = lines(client, "grep -x nix /tmp/started")
          code = "hook" if helpers else "in-process"
          measured = client.succeed("cat /tmp/many/measured").strip()
          result(f"many: code={code} exit={status} {measured}")
          programs = lines(client, "grep -x ssh /tmp/started")
          waiting = lines(client, "grep 'waiting for a machine to build' /tmp/many/client.log")
          result(
              f"many: helper-programs={helpers} ssh-programs={programs}"
              f" logins={logins() - logins_before} lines-about-waiting={waiting}"
          )
          assert status == 0, f"the client ended with status {status}"

          runs = runs_of("/tmp/many/client.out")
          most = most_at_once(runs)
          result(f"many: builds={count} finished={len(runs)} most-at-once={most} slots-of-one=10")
          first = {name: min(run[1] for run in runs if run[3] == name) for name in most}
          seconds = [int(run[1] - first[run[3]]) for run in runs]
          per_second = " ".join(f"{s}:{seconds.count(s)}" for s in sorted(set(seconds)))
          result(f"many: builds started in each second (second:builds) {per_second}")
          assert len(runs) == count, f"only {len(runs)} of {count} builds have an output"
          assert max(most.values()) <= 10, f"too many builds at once: {most}"

      # Root and a user want the same machine, which has three slots.
      def two():
          own, both, slots = 6, 2, 3
          args = f"--arg count {own} --arg both {both} --argstr seconds 2 {only('builder1', slots)}"
          client.succeed(
              f"{program} root /tmp/two {args} & "
              + as_alice(f"{program} alice /tmp/two {args}")
              + "; wait"
          )
          root, alice = client.succeed("cat /tmp/two/root.exit /tmp/two/alice.exit").split()
          result(f"two: exit-of-root={root} exit-of-alice={alice}")
          assert root == "0" and alice == "0", "one of the two programs failed"

          runs = runs_of("/tmp/two/root.out /tmp/two/alice.out")
          most = most_at_once(runs)
          result(f"two: builds={2 * own + both} finished={len(runs)} most-at-once={most} slots={slots}")
          last_of_root = max(run[1] for run in runs if "-busy-root-" in run[0])
          early = [run for run in runs if "-busy-alice-" in run[0] and run[1] < last_of_root]
          result(f"two: {len(early)} of the {own} own builds of alice started before the last one of root")
          span = max(run[2] for run in runs) - min(run[1] for run in runs)
          busy = sum(run[2] - run[1] for run in runs)
          result(f"two: the slots were in use for {100 * busy / (slots * span):.0f}% of {span:.0f} seconds")
          assert len(runs) == 2 * own + both, f"there are {len(runs)} different outputs"
          assert max(most.values()) <= slots, f"too many builds at once: {most}"

      # A program is killed while its builds have all slots, and another one starts.
      def kill():
          slots = only("builder1", 3)
          client.execute(
              f"{program} killed /tmp/kill --arg count 3 --argstr seconds 60 {slots} > /dev/null 2>&1 &"
          )
          builder1.wait_until_succeeds("test $(pgrep -fc 'marker-kill[e]d') -ge 3", timeout=60)
          client.succeed("pkill -KILL -f 'name kill[e]d'")
          killed_at = time.monotonic()
          client.execute(
              f"{program} after /tmp/kill --arg count 3 --argstr seconds 5 {slots} > /dev/null 2>&1 &"
          )

          most = 0
          gone_after = 0.0
          while time.monotonic() < killed_at + 120:
              counts = builder1.execute(
                  "pgrep -fc 'marker-kill[e]d' || true; pgrep -fc 'marker-aft[e]r' || true"
              )[1].split()
              most = max(most, int(counts[0]) + int(counts[1]))
              if counts[0] == "0" and not gone_after:
                  gone_after = time.monotonic() - killed_at
              if gone_after and client.execute("test -e /tmp/kill/after.exit")[0] == 0:
                  break
              time.sleep(0.2)
          result(f"kill: the builds of the killed program were gone after {gone_after:.1f} of their 60 seconds")
          result(f"kill: most-at-once={most} slots=3 (more is possible for a moment, right after the kill)")
          status = client.succeed("cat /tmp/kill/after.exit").strip()
          result(f"kill: the next program: exit={status}")
          assert gone_after, "builds of the killed program still run on the machine"
          assert status == "0", f"the next program ended with status {status}"

      # Half of forty builds fail.
      def half():
          args = "--arg count 40 --arg half true --argstr seconds 1"
          drvs = client.succeed(f"nix-instantiate {expr} --argstr name half {args} 2> /dev/null").split()
          good = [drv for drv in drvs if int(drv.removesuffix(".drv").rsplit("-", 1)[1]) % 2 == 0]
          bad = [drv for drv in drvs if drv not in good]
          client.succeed(as_alice(f"{program} half /tmp/half {args} --keep-going"))
          status = client.succeed("cat /tmp/half/half.exit").strip()
          log = client.succeed("cat /tmp/half/half.log")

          named = [drv for drv in bad if f"Cannot build '{drv}'." in log]
          twice = [drv for drv in bad if log.count(f"Cannot build '{drv}'.") > 1]
          wrong = [drv for drv in good if f"Cannot build '{drv}'." in log]
          # With the machine: `while building` is from the new code, `build of` from the old one.
          with_machine = r"(?:while building|build of) '(\S+)' on '"
          where = set(re.findall(with_machine, log)) & set(bad)
          finished = [
              drv
              for drv in good
              if client.execute(f"nix-store --check-validity $(nix-store --query --outputs {drv})")[0] == 0
          ]
          result(
              f"half: exit={status} failed-builds={len(bad)} named={len(named)}"
              f" named-more-than-once={len(twice)} named-with-their-machine={len(where)}"
          )
          result(f"half: good-builds={len(good)} finished={len(finished)} wrongly-named-as-failed={len(wrong)}")

          # The same with the new command line, which gets the errors in another way.
          client.execute(
              as_alice(
                  "timeout -k 10 120 nix --extra-experimental-features nix-command build --no-link --keep-going"
                  f" -f {expr} --argstr name again --arg count 4 --arg half true > /tmp/half/again.log 2>&1"
              )
          )
          again = client.succeed("cat /tmp/half/again.log")
          errors = set(re.findall(r"Cannot build '(\S+)'\.", again))
          where = set(re.findall(with_machine, again)) & errors
          result(f"half: nix build: failed-builds=2 named={len(errors)} named-with-their-machine={len(where)}")

          assert len(good) == 20 and len(bad) == 20, "the test itself is wrong"
          # Over the daemon, the exit status does not say that a build failed.
          assert status in ["1", "100"], f"the client ended with status {status}"
          assert len(named) == 20, f"only {len(named)} of 20 failed builds are named in the errors"
          assert not wrong, f"these builds are wrongly named as failed: {wrong}"
          assert len(finished) == 20, f"only {len(finished)} of 20 good builds are in the store"

      # Many programs with one build each start at the same moment. A login that is
      # refused can make a program fail, but none of them may hang.
      def gate():
          count = 12
          args = f"--arg count 1 {only('strict', count)}"
          client.succeed(f"for i in $(seq {count}); do {program} gate-$i /tmp/gate {args} & done; wait")
          statuses = client.succeed("cat /tmp/gate/*.exit").split()
          refused = lines(client, "grep -h 'cannot build on' /tmp/gate/*.log")
          result(
              f"gate: programs={count} failed={count - statuses.count('0')} refused-logins={refused}"
              f" statuses={' '.join(sorted(statuses))}"
          )
          print(client.execute("grep -hE 'cannot build on|error:' /tmp/gate/*.log | sort | uniq -c | head -n 30")[1])
          print(strict.execute("journalctl --no-pager | grep MaxStartups | head -n 10")[1])
          assert len(statuses) == count, f"only {len(statuses)} of {count} programs ended"
          assert "124" not in statuses and "137" not in statuses, "a program did not end by itself"

      # Nothing is left behind on either side.
      def rest():
          client.wait_until_fails("pgrep -x ssh", timeout=60)
          for b in builders + [strict]:
              b.wait_until_fails("pgrep -f '[n]ix-daemon --stdio'", timeout=60)
          result("rest: no ssh is left on the client, and no daemon for it on the machines")

      for step in [many, two, kill, half, gate, rest]:
          name = step.__name__
          print(f"--- step {name}", flush=True)
          client.succeed(f"mkdir -m 777 /tmp/{name}")
          try:
              step()
          except Exception as error:
              failed.append(name)
              result(f"{name}: FAILED: {error}")
              print(client.execute(f"tail -n 40 /tmp/{name}/*.log")[1], flush=True)

      print("--- all results")
      print("\n".join(results), flush=True)
      assert not failed, f"these steps failed: {', '.join(failed)}"
    '';
  };
}
