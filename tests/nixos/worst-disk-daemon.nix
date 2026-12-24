# `nix-daemon` restarts or dies, on the builder or on the client, while remote
# builds run. A restart must not matter. A dead daemon may cost the builds that
# went through it, but the user must hear of it, nothing may go on running or
# keep a lock, and the next build must work.
#
# `nix-daemon --stdio` opens the store itself for root, and goes through the
# real daemon for everybody else. So some builds log in to the builder as root
# and some as the normal user `nixremote`.
{
  config,
  lib,
  ...
}:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  builds = pkgs.writeText "builds.nix" ''
    let
      utils = builtins.storePath ${utils};
      drv = name: seconds: {
        inherit name;
        value = derivation {
          name = "wdisk-''${name}";
          system = "i686-linux";
          PATH = "''${utils}/bin";
          builder = "''${utils}/bin/sh";
          args = [ "-e" "-c" ": marker-''${name}; sleep ''${toString seconds}; echo end-of-''${name}; echo ''${name} > $out" ];
        };
      };
    in
    builtins.listToAttrs [
      (drv "warm1" 1)
      (drv "warm2" 1)
      (drv "restart1" 40)
      (drv "restart2" 40)
      (drv "kill1" 20)
      (drv "kill2" 20)
      (drv "kill3" 30)
      (drv "term1" 20)
      (drv "stopped1" 1)
      (drv "own1" 40)
      (drv "own2" 1)
      # These must not get to their end.
      (drv "lost1" 300)
      (drv "lost2" 300)
      (drv "lost3" 300)
      (drv "next1" 1)
      (drv "next2" 1)
      (drv "next3" 1)
    ]
  '';
in

{
  imports = [ ./worst-disk-common.nix ];

  name = lib.mkDefault "worst-disk-daemon";

  slots = 1;

  nodes.builder = {
    users.users.nixremote.isNormalUser = true;
    nix.settings.trusted-users = [
      "root"
      "nixremote"
    ];
  };

  testScript =
    { nodes }:
    ''
      ${config.helpers}

      builder.succeed(
          "install -d -m 700 -o nixremote -g users /home/nixremote/.ssh",
          "install -m 600 -o nixremote -g users /root/.ssh/authorized_keys /home/nixremote/.ssh/authorized_keys",
          timeout=30,
      )
      client.wait_until_succeeds("timeout 30 ssh -n nixremote@builder nix-daemon --version", timeout=120)
      instantiate("${builds}")

      # Builds of root that go through the real daemon of the builder.
      through_daemon = "--option builders 'ssh-ng://nixremote@builder i686-linux /root/.ssh/id_ed25519 1 1'"
      disconnected = "disconnected unexpectedly"


      def main_pid(machine) -> str:
          return machine.get_unit_property("nix-daemon.service", "MainPID")


      def restart_daemon(machine, what: str) -> None:
          before = main_pid(machine)
          machine.succeed("systemctl restart nix-daemon.service", timeout=60)
          after = main_pid(machine)
          check(before != "0" and after not in ("0", before), f"{what}: the daemon was restarted ({before}, {after})")


      def kill_daemon(machine, signal: str) -> None:
          """Sends a signal to all processes of the daemon, also to those of its builds."""
          machine.succeed(f"systemctl kill --signal={signal} nix-daemon.service", timeout=60)


      def wait_for_builds(*names: str) -> None:
          for name in names:
              check(wait_until(lambda: running(name), 60) is not None, f"{name} runs on the builder")


      def stops_on_builder(name: str) -> None:
          """Nobody waits for this build any more, so it must not go on."""
          seconds = wait_until(lambda: not running(name), 60)
          check(seconds is not None, f"{name} stops on the builder")
          if seconds is not None:
              result(f"{name} stopped on the builder after {seconds:.0f} seconds")


      def no_trouble_yet() -> None:
          check(run("warm-root", as_root("warm1", f"-vvv {through_daemon}")) == 0, "a build through nixremote@builder works")
          in_the_worker("warm-root", 1)
          check(run("warm-alice", as_alice("warm2", "--debug")) == 0, "a build as alice works")
          in_the_worker("warm-alice", 1)


      def builder_restarts() -> None:
          start("r1-root", as_root("restart1"))
          start("r1-user", as_root("restart2", through_daemon))
          wait_for_builds("restart1", "restart2")
          restart_daemon(builder, "R1")
          check(running("restart1") and running("restart2"), "R1: both builds still run after the restart")
          check(finish("r1-root", 120) == 0, "R1: the build through root@builder works")
          check(finish("r1-user", 120) == 0, "R1: the build through nixremote@builder works")
          show("r1-root")
          show("r1-user")
          all_quiet("R1")


      def builder_daemon_killed() -> None:
          start("r2-root", as_root("kill3"))
          start("r2-user", as_root("kill1 kill2", through_daemon))
          wait_for_builds("kill3")
          check(wait_until(lambda: running("kill1") or running("kill2"), 60) is not None, "R2: one of the two builds runs")
          lost, other = ("kill1", "kill2") if running("kill1") else ("kill2", "kill1")
          kill_daemon(builder, "KILL")
          status = finish("r2-user", 180)
          text = show("r2-user")
          check(failed(status), "R2: the run ends with an error")
          check(disconnected in text and drv[lost] in text, "R2: the user is told what happened")
          check(not valid(client, out[lost]), f"R2: {lost} is not valid")
          check(valid(client, out[other]), f"R2: {other}, which waited, worked in the same run")
          check(finish("r2-root", 120) == 0, "R2: the build through root@builder did not notice")
          check(run("r2-again", as_root(lost, through_daemon)) == 0, f"R2: {lost} works in a new run")
          result(f"R2: left in the store of the builder: {leftovers(builder)}")
          all_quiet("R2")


      def builder_daemon_terminated() -> None:
          # The build and its daemon get the signal at the same time, so the words can differ.
          start("r3", as_root("term1", through_daemon))
          wait_for_builds("term1")
          kill_daemon(builder, "TERM")
          check(failed(finish("r3", 120)), "R3: the run ends with an error")
          show("r3")
          check(run("r3-again", as_root("term1", through_daemon)) == 0, "R3: it works in a new run")
          all_quiet("R3")


      def builder_daemon_stopped() -> None:
          builder.succeed("systemctl stop nix-daemon.socket nix-daemon.service", timeout=60)
          begin = time.monotonic()
          status = run("r4", as_root("stopped1", through_daemon))
          seconds = time.monotonic() - begin
          text = show("r4")
          check(failed(status), "R4: the run ends with an error")
          check("cannot build on 'ssh-ng://nixremote@builder'" in text, "R4: the user is told which machine it is")
          check(seconds < 60, f"R4: the error comes soon ({seconds:.0f} seconds)")
          all_quiet("R4")
          builder.succeed("systemctl start nix-daemon.socket", timeout=60)
          check(run("r4-again", as_root("stopped1", through_daemon)) == 0, "R4: it works when the daemon is back")


      def client_restarts() -> None:
          start("r5-first", as_alice("own1"))
          wait_for_builds("own1")
          restart_daemon(client, "R5")
          # The only slot is held by a process that the new daemon does not know.
          start("r5-second", as_alice("own2"))
          check(finish("r5-first", 120) == 0, "R5: the running build of alice works")
          check(finish("r5-second", 120) == 0, "R5: the build that alice started after the restart works")
          for to in ["r5-first", "r5-second"]:
              show(to)
          check(count("r5-first", "end-of-own1") > 0, "R5: alice still saw the log after the restart")
          all_quiet("R5")


      def client_daemon_dies(to: str, kill: Callable[[], None], lost: str, following: str) -> None:
          start(to, as_alice(lost))
          wait_for_builds(lost)
          kill()
          check(failed(finish(to, 60)), f"{to}: alice gets an error")
          show(to)
          stops_on_builder(lost)
          check(not valid(client, out[lost]), f"{to}: the lost build is not valid")
          all_quiet(to)
          check(run(f"{to}-next", as_alice(following)) == 0, f"{to}: the next build of alice works")


      def client_daemon_killed() -> None:
          client_daemon_dies("R6", lambda: kill_daemon(client, "KILL"), "lost1", "next1")
          check(count("R6", disconnected) > 0, "R6: alice is told what happened")


      def client_worker_killed() -> None:
          def kill() -> None:
              # As when the system runs out of memory. The ssh process of the build survives this.
              client.succeed("pkill -KILL -f '^nix-daemon[.]worker'", timeout=30)
              result(f"R7: ssh processes right after that: {client.execute('pgrep -c -x ssh || true', timeout=30)[1].strip()}")

          client_daemon_dies("R7", kill, "lost2", "next2")
          check(count("R7", disconnected) > 0, "R7: alice is told what happened")


      def client_daemon_terminated() -> None:
          # As in R3 the words can differ.
          client_daemon_dies("R8", lambda: kill_daemon(client, "TERM"), "lost3", "next3")


      def tidy() -> None:
          for machine in [client, builder]:
              machine.succeed(
                  "systemctl reset-failed nix-daemon.service nix-daemon.socket 2> /dev/null || true",
                  "systemctl start nix-daemon.socket",
                  timeout=60,
              )


      try_case("R0: builds work, and inside the worker", no_trouble_yet, tidy)
      try_case("R1: the daemon of the builder restarts", builder_restarts, tidy)
      try_case("R2: the daemon of the builder dies", builder_daemon_killed, tidy)
      try_case("R3: the daemon of the builder is terminated", builder_daemon_terminated, tidy)
      try_case("R4: the daemon of the builder is not there", builder_daemon_stopped, tidy)
      try_case("R5: the daemon of the client restarts", client_restarts, tidy)
      try_case("R6: the daemon of the client dies", client_daemon_killed, tidy)
      try_case("R7: only the process for alice dies", client_worker_killed, tidy)
      try_case("R8: the daemon of the client is terminated", client_daemon_terminated, tidy)
      verdict()
    '';
}
