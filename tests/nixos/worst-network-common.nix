# What the `worst-network-*` tests share: a client that builds nothing itself,
# a builder, and the first part of their test scripts.
#
# A case never stops the test. It prints lines that start with `RESULT`, and
# `finish` fails the test if one of them was a `PROBLEM`.
{
  config,
  lib,
  hostPkgs,
  ...
}:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  # The derivations do not depend on each other, so all are ready at once.
  # Every case has its own `name`, so none of its outputs exists yet.
  expr = pkgs.writeText "worst-network.nix" ''
    { name, count, seconds }:
    let
      utils = builtins.storePath ${utils};
    in
    builtins.genList (n: derivation {
      name = "''${name}-''${toString n}";
      system = "i686-linux";
      PATH = "''${utils}/bin";
      builder = "''${utils}/bin/sh";
      args = [ "-c" "sleep ''${toString seconds}; mkdir $out" ];
    }) count
  '';
in

{
  options = {
    prelude = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      description = ''
        The first part of the test script. It sets up both machines and
        defines the helpers.
      '';
    };
  };

  config = {
    nodes = {
      builder =
        { lib, ... }:
        {
          services.openssh.enable = true;
          virtualisation.writableStore = true;
          virtualisation.memorySize = 2048;
          nix.settings.sandbox = true;
          nix.settings.substituters = lib.mkForce [ ];
        };

      client =
        { lib, ... }:
        {
          nix.settings.max-jobs = 0; # force remote building
          virtualisation.writableStore = true;
          virtualisation.memorySize = 2048;
          virtualisation.additionalPaths = [ utils ];
          nix.settings.substituters = lib.mkForce [ ];
          programs.ssh.extraConfig = "StrictHostKeyChecking no";
        };
    };

    # Every case has its own time limit. This is only the last resort.
    globalTimeout = 30 * 60;

    prelude = ''
      # fmt: off
      import datetime as dt
      import shlex
      import subprocess
      import time

      problems: list[str] = []


      def result(text: str) -> None:
          print(f"RESULT {text}", flush=True)


      def problem(text: str) -> None:
          """A user would call this broken. The other cases still run, then the test fails."""
          problems.append(text)
          result(f"PROBLEM {text}")


      def weak_point(text: str) -> None:
          """It works as it was written, but a user may not like it. Only printed."""
          result(f"WEAK-POINT {text}")


      def sec(seconds: int) -> dt.timedelta:
          return dt.timedelta(seconds=seconds)


      def remote(host: str, speed: int = 1, system: str = "i686-linux") -> str:
          """One machine of the `builders` setting. It takes up to 16 builds at once."""
          return f"ssh-ng://root@{host} {system} /root/.ssh/id_ed25519 16 {speed}"


      class Build:
          """A `nix-build` on the client, in the background. It is stopped after `limit` seconds."""

          def __init__(
              self,
              case: str,
              builders: list[str],
              limit: int,
              count: int,
              seconds: int = 0,
              file: str = "${expr}",
              ssh_opts: str = "",
              verbosity: str = "-v",
          ) -> None:
              self.case = case
              self.limit = limit
              self.count = count
              self.command = (
                  f"NIX_SSHOPTS={shlex.quote(ssh_opts)} timeout -k 15 {limit} nix-build {file}"
                  f" --argstr name {case} --arg count {count} --arg seconds {seconds}"
                  f" --no-out-link --keep-going {verbosity} --builders {shlex.quote('; '.join(builders))}"
              )
              # `wait` sets these.
              self.status = -1
              self.outs: list[str] = []
              self.log = ""
              client.succeed(
                  f"rm -f /root/{case}.done",
                  f"( begin=$(date +%s%3N); status=0;"
                  f" {self.command} > /root/{case}.outs 2> /root/{case}.log < /dev/null || status=$?;"
                  f" echo $status $begin $(date +%s%3N) > /root/{case}.done ) > /dev/null 2>&1 &",
              )

          def ended(self) -> bool:
              return client.execute(f"test -s /root/{self.case}.done")[0] == 0

          def wait(self) -> None:
              """Wait until it has ended, and print how it went."""
              client.wait_until_succeeds(f"test -s /root/{self.case}.done", timeout=sec(self.limit + 60))
              status, begin, end = [int(n) for n in client.succeed(f"cat /root/{self.case}.done").split()]
              self.status = status
              self.outs = client.succeed(f"cat /root/{self.case}.outs").split()
              self.log = client.succeed(f"cat /root/{self.case}.log")
              # `nix-build` prints no output at all if one build failed, so look in the store.
              # The time is when the output got there.
              times = client.succeed(
                  f"find /nix/store -maxdepth 1 -name '*-{self.case}-*' ! -name '*.*' -printf '%C@\\n'"
              ).split()
              after = sorted(round(float(t) - begin / 1000, 1) for t in times)
              result(
                  f"{self.case}: exit={status} after {(end - begin) / 1000:.1f} s,"
                  f" built {len(after)} of {self.count}, seconds until each was there: {after}"
              )

          def stopped(self) -> bool:
              """`timeout` had to stop it: 124 after SIGTERM, 137 if only SIGKILL helped."""
              return self.status in (124, 137)

          def lines(self, text: str) -> int:
              """How many lines of the log contain `text`."""
              return sum(text in line for line in self.log.splitlines())

          def show_log(self) -> None:
              print("\n".join(self.log.splitlines()[-60:]), flush=True)

          def check_worked(self) -> None:
              """All builds must have worked, and every output must be on both machines."""
              before = len(problems)
              if self.stopped():
                  problem(f"{self.case}: nix-build hung, it was stopped after {self.limit} s")
              elif self.status != 0:
                  problem(f"{self.case}: nix-build failed with exit status {self.status}")
              elif len(self.outs) != self.count:
                  problem(f"{self.case}: nix-build printed {len(self.outs)} outputs instead of {self.count}")
              else:
                  for host in [client, builder]:
                      if host.execute(f"ls -d {' '.join(self.outs)} > /dev/null")[0] != 0:
                          problem(f"{self.case}: an output is missing on {host.name}")
              if len(problems) > before:
                  self.show_log()


      def logins() -> int:
          """How many logins the builder's sshd has accepted so far."""
          return int(builder.succeed(
              "journalctl --sync; journalctl --no-pager -o cat | grep -c 'Accepted publickey for root' || true"
          ))


      def check_nothing_left(case: str) -> None:
          """A `nix-build` that has ended leaves no ssh, no daemon and no used machine slot behind."""
          for host, what, command in [
              (client, "an ssh that Nix started", "! pgrep -af 'LocalCommand=echo [s]tarted'"),
              (builder, "a daemon", "! pgrep -af '[n]ix-daemon --stdio'"),
              (client, "a lock on a machine", 'for f in /nix/var/nix/current-load/*; do flock -n "$f" true || { echo "$f"; exit 1; }; done'),
          ]:
              left = ""
              for _ in range(30):
                  status, left = host.execute(command)
                  if status == 0:
                      break
                  time.sleep(1)
              else:
                  problem(f"{case}: after the end, {what} is still there on {host.name}: {left.strip()}")


      def finish() -> None:
          result(f"problems: {len(problems)}")
          assert not problems, "; ".join(problems)


      start_all()

      # An ssh key for the client. The builder accepts it.
      subprocess.run([
          "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
      ], capture_output=True, check=True)
      client.succeed("mkdir -p -m 700 /root/.ssh")
      client.copy_from_host("key", "/root/.ssh/id_ed25519")
      client.succeed("chmod 600 /root/.ssh/id_ed25519")
      client.wait_for_unit("network-addresses-eth1.service")
      builder.succeed("mkdir -p -m 700 /root/.ssh")
      builder.copy_from_host("key.pub", "/root/.ssh/authorized_keys")
      builder.wait_for_unit("sshd")
      builder.wait_for_unit("multi-user.target")
      builder.wait_for_unit("network-addresses-eth1.service")
      # `-n` keeps ssh off the driver's stdin. The timeout and retries stop
      # a stuck first connection from hanging the test.
      client.wait_until_succeeds("timeout 30 ssh -n root@builder true", timeout=sec(180))

      # Which code is this? Only the old one starts a hook for an ssh-ng machine.
      probe = Build("probe", [remote("builder")], limit=120, count=1, verbosity="-vvv")
      probe.wait()
      probe.check_worked()
      assert not problems, "a plain remote build does not work"
      new_code = probe.lines("starting build hook") == 0
      assert new_code == (probe.lines("remote build done") > 0), "cannot tell which code this is"
      result(f"code: {'new, in the worker' if new_code else 'old, with the build hook'}; {client.succeed('nix --version').strip()}")
    '';
  };
}
