# Machines that never answer: every packet to them is dropped, so each login
# to one of them takes the whole `ConnectTimeout` of 5 seconds.
{ config, lib, ... }:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  # Only `first` can run on an x86_64-linux machine, the others need an
  # i686-linux one. `late` is not ready before `first` is done.
  comesBack = pkgs.writeText "comes-back.nix" ''
    { name, seconds, ... }:
    let
      utils = builtins.storePath ${utils};
      build = which: system: script: derivation {
        inherit system;
        name = "''${name}-''${which}";
        PATH = "''${utils}/bin";
        builder = "''${utils}/bin/sh";
        args = [ "-c" script ];
      };
      early = build "early" "i686-linux" "mkdir $out";
      first = build "first" "x86_64-linux" "sleep ''${toString seconds}; mkdir $out";
      late = build "late" "i686-linux" "test -d ''${first} && mkdir $out";
    in
    [ early first late ]
  '';
in

{
  imports = [ ./worst-network-common.nix ];

  name = "worst-network-dead-machines";

  nodes.client = {
    # The good machine gets more time, so that it never looks dead when the
    # virtual machines are slow.
    programs.ssh.extraConfig = ''
      Host dead*
        ConnectTimeout 5
      Host *
        ConnectTimeout 30
    '';
    networking.hosts = lib.listToAttrs (
      map (n: lib.nameValuePair "10.99.0.${toString n}" [ "dead${toString n}" ]) (lib.range 1 6)
    );
  };

  testScript =
    { nodes }:
    config.prelude
    + ''

      dead = [f"dead{n}" for n in range(1, 7)]


      def tries(build: Build) -> list[int]:
          """How often each dead machine was tried."""
          return [build.lines(f"connecting to 'ssh-ng://root@{host}'") for host in dead]


      # The builder gets the packets for these addresses. It is not a router, so it drops them.
      client.succeed("ip route add 10.99.0.0/24 via ${nodes.builder.networking.primaryIPAddress} dev eth1")
      begin = time.monotonic()
      status, out = client.execute("timeout 30 ssh -n -o BatchMode=yes root@dead1 true 2>&1", timeout=sec(60))
      result(f"setup: a login to dead1 fails after {time.monotonic() - begin:.1f} s: {out.strip()}")
      assert "Connection timed out" in out, "dead1 is not a machine that never answers"


      # 1. The six dead machines look better than the only good one: they are listed first and
      # have a higher speed factor.
      run = Build(
          "six-dead-one-good",
          [remote(host, speed=2) for host in dead] + [remote("builder")],
          limit=400,
          count=5,
      )
      run.wait()
      run.check_worked()
      result(f"six-dead-one-good: tries of each dead machine: {tries(run)}")
      if min(tries(run)) == 0:
          problem("six-dead-one-good: not every dead machine was tried, so this case shows nothing")
      if new_code and max(tries(run)) > 1:
          problem(f"six-dead-one-good: a dead machine was tried again: {tries(run)}")
      check_nothing_left("six-dead-one-good")


      # 2. No machine answers. The builds must fail soon, and the user must see why.
      run = Build("only-dead", [remote(host) for host in dead], limit=200, count=5)
      run.wait()
      result(f"only-dead: tries of each dead machine: {tries(run)}")
      if run.stopped() or run.status == 0:
          problem(f"only-dead: nix-build must fail by itself, but its exit status is {run.status}")
      silent = [host for host in dead if run.lines(f"cannot build on 'ssh-ng://root@{host}'") == 0]
      if silent:
          problem(f"only-dead: the user is not told that these cannot be reached: {silent}")
      if run.lines("6 available machines:") > 0:
          weak_point("only-dead: the message still counts '6 available machines', but none of them answers")
      check_nothing_left("only-dead")


      # 3. `dead1` is down when the build starts and is back long before `late` needs it.
      run = Build(
          "comes-back",
          [remote("dead1"), remote("builder", system="x86_64-linux")],
          limit=150,
          count=3,
          seconds=25,
          file="${comesBack}",
      )
      client.wait_until_succeeds("grep -q 'cannot build on .ssh-ng://root@dead1' /root/comes-back.log", timeout=sec(60))
      builder.succeed("ip addr add 10.99.0.1/32 dev eth1")
      client.succeed("timeout 30 ssh -n -o BatchMode=yes root@dead1 true")
      result(f"comes-back: dead1 answers again, and nix-build is {'over' if run.ended() else 'still running'}")
      run.wait()
      late = client.execute("ls -d /nix/store/*-comes-back-late 2> /dev/null")[0] == 0
      result(f"comes-back: tries of dead1: {tries(run)[0]}, late was built: {late}")
      if run.stopped():
          problem("comes-back: nix-build hung")
      if not late:
          weak_point("comes-back: dead1 was back in time for `late`, but this nix-build did not try it again")
      check_nothing_left("comes-back")

      # The same command once more, now that the machine is back.
      status, out = client.execute(f"{run.command} 2> /root/again.log < /dev/null", timeout=sec(300))
      result(f"comes-back: the same command again: exit={status}, {len(out.split())} of 3 outputs")
      if status != 0:
          problem("comes-back: a new nix-build does not use the machine that is back either")
          print(client.succeed("tail -n 25 /root/again.log"), flush=True)
      builder.succeed("ip addr del 10.99.0.1/32 dev eth1")

      finish()
    '';
}
