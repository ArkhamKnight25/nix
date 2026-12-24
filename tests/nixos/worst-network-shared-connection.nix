# The user shares ssh connections in `~/.ssh/config`: the first login stays
# open, and every later ssh to this machine goes through it.
{ config, ... }:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  sharing = pkgs.writeText "ssh-config" ''
    Host builder
      ControlMaster auto
      ControlPath /root/.ssh/shared-%C
      ControlPersist 120
  '';
in

{
  imports = [ ./worst-network-common.nix ];

  name = "worst-network-shared-connection";

  nodes.client.programs.ssh.extraConfig = "ConnectTimeout 30";

  testScript =
    config.prelude
    + ''

      def close_shared() -> None:
          client.execute("timeout 10 ssh -O exit root@builder > /dev/null 2>&1")
          client.wait_until_fails("ls /root/.ssh/shared-* > /dev/null 2>&1", timeout=sec(30))


      client.succeed("install -m 600 ${sharing} /root/.ssh/config")


      # 1. Eight builds. They must work, and one login would be enough for all of them.
      before = logins()
      run = Build("shared-8-builds", [remote("builder")], limit=120, count=8)
      run.wait()
      run.check_worked()
      used = logins() - before
      result(f"shared-8-builds: logins on the server: {used}")
      if used > 1:
          weak_point(f"shared-8-builds: the user shares one connection, but Nix logged in {used} times")
      if used > 8:
          problem(f"shared-8-builds: more logins than builds: {used}")
      check_nothing_left("shared-8-builds")


      # 2. Twelve builds that run at the same time. sshd allows only ten sessions in one
      # connection (`MaxSessions`), so not all of them fit into a shared one.
      before = logins()
      run = Build("shared-12-at-once", [remote("builder")], limit=120, count=12, seconds=15)
      run.wait()
      result(f"shared-12-at-once: logins on the server: {logins() - before}")
      if new_code:
          run.check_worked()
      elif run.status != 0:
          result("shared-12-at-once: the old code fails here")
          run.show_log()
      check_nothing_left("shared-12-at-once")


      # 3. The user logs in by hand, with a password or a token that Nix does not have, and
      # expects Nix to use this connection. Here the builder no longer accepts the key.
      close_shared()
      client.succeed("timeout 30 ssh -n root@builder true > /dev/null 2>&1")
      builder.succeed("mv /root/.ssh/authorized_keys /root/.ssh/authorized_keys.off")
      client.succeed("timeout 30 ssh -n -o BatchMode=yes root@builder true")
      client.fail("timeout 30 ssh -n -o BatchMode=yes -o ControlPath=none root@builder true")
      run = Build("shared-only-way-in", [remote("builder")], limit=120, count=3)
      run.wait()
      if run.stopped():
          problem("shared-only-way-in: nix-build hung")
      elif run.status != 0:
          weak_point("shared-only-way-in: `ssh builder` works, but Nix does not use that connection and no build works")
          run.show_log()
          if run.lines("cannot build on 'ssh-ng://root@builder'") == 0:
              problem("shared-only-way-in: the user is not told which machine cannot be reached")
      check_nothing_left("shared-only-way-in")

      finish()
    '';
}
