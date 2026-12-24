# Shared by `worst-disk-full.nix` and `worst-disk-daemon.nix`: a client, a
# builder, and Python helpers. A failed check does not stop the test. All that
# the test saw is printed in lines that start with `RESULT `, and the verdict
# comes at the end.
{
  config,
  lib,
  hostPkgs,
  ...
}:

{
  options = {
    oldCode = lib.mkOption {
      type = lib.types.bool;
      description = ''
        The Nix under test is from before the change, so builds go through the
        build hook. Leaves out the checks that hold only inside the worker.
      '';
      default = false;
    };

    slots = lib.mkOption {
      type = lib.types.ints.positive;
      description = ''
        How many builds the builder takes at once.
      '';
    };

    helpers = lib.mkOption {
      type = lib.types.lines;
      description = ''
        Python code for the start of the test script.
      '';
    };
  };

  config = {
    nodes = {
      builder = {
        services.openssh.enable = true;
        virtualisation.writableStore = true;
        virtualisation.memorySize = 2048;
        nix.settings.sandbox = true;
        nix.settings.substituters = lib.mkForce [ ];
      };

      client = {
        users.users.alice.isNormalUser = true;
        nix.settings.max-jobs = 0; # force remote building
        nix.distributedBuilds = true;
        nix.buildMachines = [
          {
            hostName = "builder";
            sshUser = "root";
            sshKey = "/root/.ssh/id_ed25519";
            system = "i686-linux";
            maxJobs = config.slots;
            protocol = "ssh-ng";
          }
        ];
        virtualisation.writableStore = true;
        virtualisation.memorySize = 2048;
        virtualisation.additionalPaths = [ config.nodes.client.nixpkgs.pkgs.pkgsStatic.busybox ];
        nix.settings.substituters = lib.mkForce [ ];
        programs.ssh.extraConfig = "ConnectTimeout 30";
      };
    };

    helpers = ''
      # fmt: off
      import re
      import shlex
      import subprocess
      import time
      from typing import Callable

      old_code = ${if config.oldCode then "True" else "False"}

      # Where the client keeps what its builds print. Not in the store.
      work = "/root/worst"

      problems: list[str] = []
      drv: dict[str, str] = {}
      out: dict[str, str] = {}


      def result(text: str) -> None:
          print(f"RESULT {text}", flush=True)


      def check(ok: bool, what: str) -> None:
          result(f"{'ok' if ok else 'WRONG'}: {what}")
          if not ok:
              problems.append(what)


      def wait_until(seen: Callable[[], bool], seconds: int) -> float | None:
          """The seconds until `seen` was true, or None if it never was."""
          begin = time.monotonic()
          while time.monotonic() - begin < seconds:
              if seen():
                  return time.monotonic() - begin
              time.sleep(0.5)
          return None


      # Every build is called `wdisk-<name>`. The name of this test must not
      # contain that, as the store of the machines also shows the test itself.
      def instantiate(expr: str) -> None:
          for path in client.succeed(f"nix-instantiate {expr}", timeout=300).split():
              drv[path.split("-wdisk-", 1)[1].removesuffix(".drv")] = path
          for path in client.succeed(f"nix-store --query --outputs {' '.join(drv.values())}", timeout=60).split():
              out[path.split("-wdisk-", 1)[1]] = path


      def as_root(names: str, options: str = "") -> str:
          """The command that builds without the client's daemon."""
          drvs = " ".join(drv[name] for name in names.split())
          return f"timeout -k 10 240 nix-store --realise --keep-going {options} {drvs}"


      def as_alice(name: str, options: str = "") -> str:
          """The command that builds through the client's daemon."""
          command = (
              "timeout -k 10 240 nix --extra-experimental-features nix-command build --no-link"
              f" --print-out-paths --print-build-logs {options} {shlex.quote(drv[name] + '^*')}"
          )
          return f"su --login alice -c {shlex.quote(command)}"


      def run(to: str, command: str) -> int:
          """Runs a build on the client. Returns its exit status, which is 124 or 137 if it hung."""
          status, _ = client.execute(f"{command} > {work}/{to}.out 2> {work}/{to}.log < /dev/null", timeout=300)
          result(f"{to}: exit status {status}")
          if status in (124, 137):
              check(False, f"{to} hung until our time limit")
          return status


      def start(to: str, command: str) -> None:
          """Like `run`, but in the background."""
          # The driver runs commands with `set -e`, so `|| rc=$?` keeps a failing
          # build from skipping the status write.
          client.execute(
              f"rm -f {work}/{to}.exit; (rc=0; {command} > {work}/{to}.out 2> {work}/{to}.log < /dev/null || rc=$?;"
              f" echo $rc > {work}/{to}.exit) > /dev/null 2>&1 &",
              timeout=30,
          )


      def finish(to: str, seconds: int) -> int:
          """Waits for what `start` started. Returns the same as `run`."""
          wait_until(lambda: client.execute(f"test -s {work}/{to}.exit", timeout=30)[0] == 0, seconds)
          text = client.execute(f"cat {work}/{to}.exit 2> /dev/null", timeout=30)[1].strip()
          status = int(text) if text else 124
          result(f"{to}: exit status {status}")
          if status in (124, 137):
              check(False, f"{to} did not end within {seconds} seconds")
          return status


      def failed(status: int) -> bool:
          """Whether a build ended by itself, with an error."""
          return 0 < status < 124


      def show(to: str) -> str:
          """Prints the errors that the user saw, and returns the end of all that the user saw."""
          text = client.execute(f"tail -c 100000 {work}/{to}.log", timeout=60)[1]
          errors = re.compile(r"(?i)error|cannot|reason:|note:|while building|disconnected|interrupted")
          for line in [line.strip() for line in text.splitlines() if errors.search(line)][:10]:
              result(f"  {to} says: {line}")
          return text


      def count(to: str, text: str) -> int:
          """How many lines of what the user saw contain `text`."""
          return int(client.execute(f"grep -c -F -e {shlex.quote(text)} {work}/{to}.log || true", timeout=60)[1])


      def in_the_worker(to: str, builds: int) -> None:
          """The test is worth nothing if the builds take the other way. Needs debug output."""
          done, hooks = count(to, "remote build done"), count(to, "starting build hook")
          result(f"{to}: {done} builds inside the worker, {hooks} build hooks")
          if not old_code:
              check(done == builds and hooks == 0, f"{to}: the builds ran inside the worker, not through a hook")


      def valid(machine, path: str) -> bool:
          return machine.execute(f"nix-store --check-validity {path} 2> /dev/null", timeout=60)[0] == 0


      def running(name: str) -> bool:
          """Whether the build is running on the builder. Its script contains `marker-<name>`."""
          # `marker-xy[z]` does not match the shell that runs this pgrep.
          return builder.execute(f"pgrep -f 'marker-{name[:-1]}[{name[-1]}]' > /dev/null", timeout=30)[0] == 0


      def leftovers(machine) -> list[str]:
          """What is in the store of a machine but not valid."""
          # `upper` is what this machine itself wrote to its store.
          upper = "/nix/.rw-store/upper"
          there = machine.succeed(
              f"ls -d {upper}/tmp-* /nix/store/*-wdisk-* 2> /dev/null || true", timeout=60
          ).split()
          temporary = [path for path in there if path.startswith(upper)]
          named = [path for path in there if path not in temporary and not path.endswith(".lock")]
          if not named:
              return temporary
          return temporary + machine.succeed(
              f"nix-store --check-validity --print-invalid {' '.join(named)}", timeout=60
          ).split()


      def busy_locks() -> list[str]:
          """The slot, upload and output locks of the client that somebody holds."""
          return client.succeed(
              "for l in /nix/var/nix/current-load/* /nix/store/*-wdisk-*.lock; do"
              " if [ -e \"$l\" ] && ! ( flock -n 9 ) 9< \"$l\"; then echo \"$l\"; fi; done",
              timeout=60,
          ).split()


      def all_quiet(what: str) -> None:
          """Nothing of ours still runs or holds a lock, on either side."""
          ssh = wait_until(lambda: client.execute("pgrep -x ssh > /dev/null", timeout=30)[0] != 0, 60)
          check(ssh is not None, f"{what}: no ssh is left on the client")
          there = wait_until(
              lambda: builder.execute(
                  "pgrep -f '[n]ix-daemon --stdio|^nix-daemon[.]worker' > /dev/null", timeout=30
              )[0] != 0,
              60,
          )
          check(there is not None, f"{what}: no connection is left on the builder")
          locks = busy_locks()
          check(not locks, f"{what}: all slots and locks are free {locks}")


      def try_case(name: str, body: Callable[[], None], tidy: Callable[[], None]) -> None:
          """Runs one case. Whatever happens in it, the next one still gets its turn."""
          result(f"===== {name}")
          begin = time.monotonic()
          for step in [body, tidy]:
              try:
                  step()
              except Exception as e:
                  check(False, f"{name}: stopped by {type(e).__name__}: {e}")
          result(f"===== took {time.monotonic() - begin:.0f} seconds")


      def verdict() -> None:
          for problem in problems:
              result(f"PROBLEM: {problem}")
          result(f"{len(problems)} problems")
          assert not problems, problems


      start_all()

      # Create an SSH key on the client.
      subprocess.run([
        "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
      ], capture_output=True, check=True)
      client.succeed(f"mkdir -p -m 700 /root/.ssh {work}")
      client.copy_from_host("key", "/root/.ssh/id_ed25519")
      client.succeed("chmod 600 /root/.ssh/id_ed25519")

      # Install the SSH key on the builder.
      client.wait_for_unit("network-addresses-eth1.service")
      builder.succeed("mkdir -p -m 700 /root/.ssh")
      builder.copy_from_host("key.pub", "/root/.ssh/authorized_keys")
      builder.wait_for_unit("sshd")
      builder.wait_for_unit("multi-user.target")
      builder.wait_for_unit("network-addresses-eth1.service")

      # `-n` keeps ssh off the driver's stdin. The timeout and retries stop
      # a stuck first connection from hanging the test.
      client.wait_until_succeeds(
          f"timeout 30 ssh -n -o StrictHostKeyChecking=no {builder.name} 'echo hello world'", timeout=180
      )
    '';
  };
}
