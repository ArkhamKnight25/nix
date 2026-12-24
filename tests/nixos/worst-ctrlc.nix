# Ctrl-C at different moments while 12 builds run on two real machines with four
# slots each. As root, where the client does the remote builds itself, and as a
# normal user, where the daemon does them. Everything must stop then, on both
# sides of the ssh connections, and the next build must work.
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

  # 12 builds for each round: some are quick, some take longer than any round,
  # and four have to wait for a slot. `next` is for the build after the Ctrl-C.
  # Do not call the scripts below `ctrlc-*`, the test deletes such paths.
  expr = pkgs.writeText "builds-to-interrupt.nix" ''
    { rounds }:
    let
      utils = builtins.storePath ${utils};
      seconds = {
        "01" = "0";
        "02" = "0";
        "03" = "1";
        "04" = "1";
        "05" = "100";
        "06" = "100";
        "07" = "100";
        "08" = "100";
        "09" = "0";
        "10" = "0";
        "11" = "1";
        "12" = "100";
        next = "0";
      };
      input = builtins.mapAttrs (
        k: _:
        builtins.path {
          path = "/tmp/inputs/''${k}";
          name = "ctrlc-input-''${k}";
        }
      ) seconds;
      build =
        round: k:
        derivation {
          name = "ctrlc-round''${toString round}-''${k}";
          system = "i686-linux";
          PATH = "''${utils}/bin";
          builder = "''${utils}/bin/sh";
          input = input.''${k};
          args = [
            "-c"
            "sleep ''${seconds.''${k}}; cat $input > $out"
          ];
        };
    in
    builtins.concatMap (round: map (build round) (builtins.attrNames seconds)) (
      builtins.genList (i: i) (rounds + 1)
    )
  '';

  # Start a client, press Ctrl-C after a while, and say how it ended and how far
  # the builds were. Lines after the first one are trouble.
  press = pkgs.writeShellScript "press-key" ''
    log=$1
    pause=$2
    shift 2

    now() {
      date +%s%3N
    }

    # As in a terminal: a process group of its own, and SIGINT is not ignored.
    set -m
    env --default-signal=INT nix-store --realise "$@" -vvv < /dev/null > "$log.out" 2> "$log" &
    client=$!
    set +m

    sleep "$pause"
    size=$(stat -c %s "$log")
    pressed=$(now)
    late=no
    kill -INT -- "-$client" 2> /dev/null || late=yes

    hung=no
    while kill -0 "$client" 2> /dev/null; do
      if [ $(( $(now) - pressed )) -gt 15000 ]; then
        hung=yes
        kill -KILL -- "-$client"
        break
      fi
      sleep 0.02
    done
    after=$(( $(now) - pressed ))
    status=0
    wait "$client" || status=$?

    # Nix ends with 1 and says why. Only in its first milliseconds, before it
    # handles signals, it is killed by the signal like any other program.
    interrupted=no
    if [ $status -eq 1 ] && tail -c "+$(( size + 1 ))" "$log" | grep -q "interrupted by the user"; then
      interrupted=yes
    elif [ $status -eq 130 ] && ! grep -q "will be built" "$log"; then
      interrupted=yes
    fi

    # How many lines before the Ctrl-C match.
    count() {
      head -c "$size" "$log" | grep -c "$1"
    }
    echo "status=$status after=$after hung=$hung late=$late interrupted=$interrupted" \
      "accepted=$(count "^building '.*' on 'ssh-ng:")" \
      "logins=$(count "^connecting to 'ssh-ng:")" \
      "uploads=$(count "^copying dependencies to 'ssh-ng:")" \
      "copies-back=$(count "^copying outputs from 'ssh-ng:")" \
      "finished=$(count "\(remote\|hook\) build done$")"
    grep -m 3 -e "Nix crashed" -e "Assertion .* failed" -e "unexpected unrecoverable" \
      -e "Cannot build '.*' on '" -e "cannot build on '" "$log"
    exit 0
  '';

  # What is still there of the remote builds. On the client: ssh, the daemon's
  # process for the client, the helper program of the old code, and locks.
  leftOnClient = pkgs.writeShellScript "left-on-client" ''
    pgrep -a -x ssh
    pgrep -a -f '^nix-daemon[.]worker-'
    pgrep -a -f '[_]_build-remote'
    for file in /nix/var/nix/current-load/*; do
      [ ! -e "$file" ] || flock -n "$file" true || echo "the lock $file"
    done
    exit 0
  '';
  leftOnBuilder = pkgs.writeShellScript "left-on-builder" ''
    pgrep -a -f '[n]ix-daemon --stdio'
    pgrep -a -G nixbld
    exit 0
  '';
in

{
  config = {
    name = "worst-ctrlc";

    # The whole test takes a few minutes.
    globalTimeout = 25 * 60;

    nodes =
      lib.genAttrs builderNames (_: {
        services.openssh.enable = true;
        virtualisation.writableStore = true;
        virtualisation.memorySize = 2048;
        nix.settings.sandbox = true;
        nix.settings.substituters = lib.mkForce [ ];
      })
      // {
        client = {
          nix.settings.max-jobs = 0; # force remote building
          nix.distributedBuilds = true;
          nix.buildMachines = map (hostName: {
            inherit hostName;
            sshUser = "root";
            sshKey = "/root/.ssh/id_ed25519";
            system = "i686-linux";
            maxJobs = 4;
            protocol = "ssh-ng";
          }) builderNames;
          virtualisation.writableStore = true;
          virtualisation.memorySize = 2048;
          virtualisation.additionalPaths = [ utils ];
          nix.settings.substituters = lib.mkForce [ ];
          programs.ssh.extraConfig = "ConnectTimeout 30";
          users.users.alice.isNormalUser = true;
        };
      };

    testScript = ''
      # fmt: off
      import subprocess
      import time

      builders = [${lib.concatStringsSep ", " builderNames}]
      names = [f"{n:02}" for n in range(1, 13)]
      # Seconds until Ctrl-C is pressed. Each once as root and once as alice.
      pauses = [0.3, 0.8, 1.5, 2.5, 4.5]
      rounds = 2 * len(pauses) + 1

      start_all()

      # Create an SSH key on the client. The daemon uses it too.
      subprocess.run([
        "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
      ], capture_output=True, check=True)
      client.succeed("mkdir -p -m 700 /root/.ssh")
      client.copy_from_host("key", "/root/.ssh/id_ed25519")
      client.succeed("chmod 600 /root/.ssh/id_ed25519")
      client.wait_for_unit("multi-user.target", timeout=300)
      client.wait_for_unit("network-addresses-eth1.service", timeout=300)

      for b in builders:
          b.succeed("mkdir -p -m 700 /root/.ssh")
          b.copy_from_host("key.pub", "/root/.ssh/authorized_keys")
          b.wait_for_unit("sshd", timeout=300)
          b.wait_for_unit("multi-user.target", timeout=300)
          b.wait_for_unit("network-addresses-eth1.service", timeout=300)
          # `-n` keeps ssh off the driver's stdin. The timeout and retries stop
          # a stuck first connection from hanging the test.
          client.wait_until_succeeds(
              f"timeout 30 ssh -n -o StrictHostKeyChecking=no {b.name} 'echo hello world'", timeout=180
          )

      # Every build has an input of its own, so that each has something to upload.
      client.succeed(
          f"mkdir /tmp/inputs; for i in {' '.join(names)} next; do head -c 10000000 /dev/urandom > /tmp/inputs/$i; done",
          timeout=120,
      )
      all_drvs = client.succeed(
          f"nix-instantiate ${expr} --arg rounds {rounds} 2> /dev/null", timeout=300
      ).split()
      assert len(all_drvs) == (rounds + 1) * (len(names) + 1), all_drvs

      wrong: list[str] = []
      ends: list[int] = []
      busy: list[int] = []


      def problem(text: str) -> None:
          wrong.append(text)
          print(f"RESULT WRONG {text}")


      def as_user(user: str, command: str) -> str:
          return command if user == "root" else f"su - {user} -c '{command}'"


      # As root the client opens the store and does the remote builds itself.
      def store_of(user: str) -> str:
          return "local" if user == "root" else "daemon"


      def drvs_of(number: int, builds: list[str]) -> str:
          endings = tuple(f"-ctrlc-round{number}-{build}.drv" for build in builds)
          return " ".join(drv for drv in all_drvs if drv.endswith(endings))


      # What still runs or is locked, on all three computers.
      def left_over() -> list[str]:
          found = [f"client: {line}" for line in client.succeed("${leftOnClient}", timeout=60).splitlines()]
          for b in builders:
              found += [f"{b.name}: {line}" for line in b.succeed("${leftOnBuilder}", timeout=60).splitlines()]
          return found


      # Outputs that count as valid must have the right content, also those of an
      # interrupted build. Deletes them then. Returns how many there were.
      def check_outputs(name: str, drvs: str) -> int:
          outs = client.succeed(f"nix-store --query --outputs {drvs}", timeout=60).split()
          invalid = client.succeed(
              f"nix-store --check-validity --print-invalid {' '.join(outs)}", timeout=60
          ).split()
          valid = " ".join(out for out in outs if out not in invalid)
          if valid:
              if client.execute(f"nix-store --verify-path {valid} 2>&1", timeout=60)[0] != 0:
                  problem(f"{name}: an output counts as valid but has the wrong content")
              client.execute(f"nix-store --delete {valid} > /dev/null 2>&1", timeout=60)
          return len(valid.split())


      def do_round(number: int, user: str, pause: float, freeze: bool = False) -> None:
          name = f"round-{number}"
          wrong_before = len(wrong)
          drvs = drvs_of(number, names)

          if freeze:
              for b in builders:
                  b.succeed("(sleep 4; pkill -STOP -f '[n]ix-daemon --stdio') > /dev/null 2>&1 &", timeout=60)

          said, *trouble = client.succeed(
              as_user(user, f"${press} /tmp/{name} {pause} --store {store_of(user)} {drvs}"), timeout=90
          ).splitlines()
          ended_at = time.monotonic()
          seen = {key: value for key, _, value in (word.partition("=") for word in said.split())}
          ends.append(int(seen["after"]))
          if int(seen["accepted"]) > 0 and int(seen["finished"]) < len(names):
              busy.append(number)

          if seen["late"] == "yes":
              problem(f"{name}: the client ended before the Ctrl-C, although some builds take 100 seconds")
          if seen["hung"] == "yes":
              problem(f"{name}: the client still ran 15 seconds after the Ctrl-C")
          if seen["interrupted"] == "no":
              problem(f"{name}: status {seen['status']} is not the one of an interrupt")
          for line in trouble:
              problem(f"{name}: the client says: {line[:300]}")

          first = left = left_over()
          if freeze:
              # They cannot end while they are frozen. The client did not wait.
              count = "ps -eo stat,args | grep -c '^T.*[n]ix-daemon --stdio'"
              frozen = sum(int(b.execute(count, timeout=60)[1]) for b in builders)
              print(f"RESULT {name} froze {frozen} daemons on the builders before the Ctrl-C")
              if frozen == 0:
                  problem(f"{name}: no daemon was frozen, so this round shows nothing")
              for b in builders:
                  b.execute("pkill -CONT -f '[n]ix-daemon --stdio'", timeout=60)
              ended_at = time.monotonic()
              left = left_over()
          while left and time.monotonic() - ended_at < 10:
              time.sleep(0.2)
              left = left_over()
          gone_after = time.monotonic() - ended_at
          for line in left:
              problem(f"{name}: 10 seconds later there is still {line[:300]}")

          complete = check_outputs(name, drvs)

          # Two of the interrupted builds and a new one.
          again = drvs_of(number, ["01", "02", "next"])
          next_began = time.monotonic()
          status, _ = client.execute(
              as_user(
                  user,
                  f"timeout 90 nix-store --realise --store {store_of(user)} {again} > /tmp/{name}.next 2>&1",
              ),
              timeout=120,
          )
          next_took = time.monotonic() - next_began
          if status != 0:
              problem(f"{name}: the next build failed with {status}")
              print(client.execute(f"tail -n 20 /tmp/{name}.next", timeout=60)[1])
          elif check_outputs(name, again) != 3:
              problem(f"{name}: the next build ended with 0, but not all its outputs are there")

          print(
              f"RESULT {name} user={user} ctrl-c-at={pause}s {said} left-then={len(first)}"
              f" all-gone-after={gone_after:.1f}s complete-outputs={complete} next-build={status}({next_took:.1f}s)"
          )
          if len(wrong) > wrong_before:
              print(client.execute(f"tail -n 25 /tmp/{name} | cut -c 1-300", timeout=60)[1])

          # The next round has to upload everything again.
          for b in builders:
              b.execute("nix-store --delete /nix/store/*-ctrlc-input-* > /dev/null 2>&1", timeout=60)
              b.execute("nix-store --delete /nix/store/*-ctrlc-round* > /dev/null 2>&1", timeout=60)


      # Normal builds. If they fail, the test is broken and not the code.
      for user, build in [("root", "01"), ("alice", "02")]:
          client.succeed(
              as_user(user, f"timeout 120 nix-store --realise --store {store_of(user)} {drvs_of(0, [build])} 2>&1"),
              timeout=150,
          )

      number = 0
      for pause in pauses:
          for user in ["root", "alice"]:
              number += 1
              do_round(number, user, pause)

      # The daemons on the builders do not react any more when Ctrl-C comes.
      do_round(rounds, "root", 6, freeze=True)

      # Also a crash that no client could see any more.
      crashes = "journalctl --no-pager | grep -m 5 -e 'Nix crashed' -e 'dumped core' -e 'segfault at'"
      for m in [client, *builders]:
          for line in m.execute(crashes, timeout=60)[1].splitlines():
              problem(f"a crash on {m.name}: {line[:300]}")

      print(f"RESULT {len(ends)} rounds, slowest end of a client: {max(ends)}ms")
      # Otherwise the rounds say nothing.
      if len(busy) < 5:
          problem(f"only the rounds {busy} had a build under way when Ctrl-C was pressed")
      assert not wrong, f"{len(wrong)} wrong things, see the lines with RESULT WRONG"
      print("RESULT all good")
    '';
  };
}
