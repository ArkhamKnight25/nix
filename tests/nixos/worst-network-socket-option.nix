# The user opened a shared ssh connection by hand and names its socket in
# `NIX_SSHOPTS`. ssh can be told so with `-S` or with `-o ControlPath`.
{ config, ... }:

{
  imports = [ ./worst-network-common.nix ];

  name = "worst-network-socket-option";

  nodes.client.programs.ssh.extraConfig = "ConnectTimeout 30";

  testScript =
    config.prelude
    + ''

      socket = "/root/.ssh/by-hand"


      # 1. `-S`, but nobody has opened the connection: ssh logs in as usual.
      run = Build("socket-not-open", [remote("builder")], limit=60, count=2, ssh_opts=f"-S {socket}")
      run.wait()
      run.check_worked()
      check_nothing_left("socket-not-open")


      # From here on the connection is open.
      client.succeed(f"timeout 30 ssh -f -N -M -S {socket} root@builder > /dev/null 2>&1 < /dev/null")
      client.succeed(f"timeout 10 ssh -S {socket} -O check root@builder")

      # Nix lets ssh print `started` when the login is done. Does ssh print it?
      for how, opts in [("a new login", ""), ("the open connection", f"-S {socket}")]:
          out = client.succeed(
              f"timeout 30 ssh -n {opts} -oPermitLocalCommand=yes '-oLocalCommand=echo started' root@builder true"
          )
          result(f"ssh through {how} prints started: {'started' in out}")


      # 2. `-o ControlPath`, the other way to name the socket.
      before = logins()
      run = Build("socket-control-path", [remote("builder")], limit=60, count=2, ssh_opts=f"-o ControlPath={socket}")
      run.wait()
      run.check_worked()
      result(f"socket-control-path: new logins: {logins() - before}")
      check_nothing_left("socket-control-path")


      # 3. `-S`. The builds take no time, so after 30 seconds something is wrong.
      before = logins()
      run = Build("socket-open", [remote("builder")], limit=60, count=2, ssh_opts=f"-S {socket}")
      for _ in range(30):
          if run.ended():
              break
          time.sleep(1)
      else:
          # Who waits for whom?
          ssh = client.execute("pgrep -fc 'LocalCommand=echo [s]tarted'")[1].strip()
          daemons = builder.execute("pgrep -fc '[n]ix-daemon --stdio'")[1].strip()
          result(f"socket-open: still running after 30 s, with {ssh} ssh on the client and {daemons} daemon on the builder")
          result(f"socket-open: the last thing the user sees: {client.succeed('tail -n 1 /root/socket-open.log').strip()}")
      run.wait()
      run.check_worked()
      result(f"socket-open: new logins: {logins() - before}")
      check_nothing_left("socket-open")


      # 4. Nothing is broken for the next build, which does not use the option.
      run = Build("socket-after", [remote("builder")], limit=60, count=1)
      run.wait()
      run.check_worked()

      # Not `succeed`: it must not hide what `finish` has to say.
      client.execute(f"timeout 10 ssh -S {socket} -O exit root@builder > /dev/null 2>&1")
      finish()
    '';
}
