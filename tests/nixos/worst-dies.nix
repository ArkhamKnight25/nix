# One of two builders dies while the client uses it: all its packets get lost, its cable is
# out, or its power is off. No goodbye packet comes in any of these cases. The build on the
# dead machine must fail with the name of the machine, and everything else must go on.
#
# With `serverAliveInterval = null`, ssh has no setting for this. Then only Linux ends the
# connection. The test turns its two hours down to about a minute, so that one can see it.
{
  config,
  lib,
  hostPkgs,
  ...
}:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  interval = config.serverAliveInterval;

  # The test and the builds talk through files in `/run/dies` on the builders.
  expr = pkgs.writeText "worst-dies.nix" ''
    {
      tag,
      kind,
      count ? 1,
      big ? "",
      other ? true,
      later ? false,
    }:
    let
      utils = builtins.storePath ${utils};

      # Both builders can do "dies", only builder2 can do "other".
      build = name: feature: script: derivation {
        name = "''${tag}-''${name}";
        system = "i686-linux";
        requiredSystemFeatures = [ feature ];
        PATH = "''${utils}/bin";
        builder = "''${utils}/bin/sh";
        args = [ "-c" "touch /run/dies/started-''${tag}-''${name}; ''${script}" ];
      };

      # Goes on only when the test says so.
      held = name: "until [ -e /run/dies/go-''${tag}-''${name} ]; do sleep 1; done; echo ''${name} > $out";

      victim = name: {
        quick = "echo ''${name} > $out";
        held = held name;
        upload = "wc -c < ''${builtins.storePath big} > $out";
        copy = "dd if=/dev/zero of=$out bs=1M count=100";
      }.''${kind};

      gate = build "gate" "other" (held "gate");
    in
    builtins.genList (n: build "victim''${toString n}" "dies" (victim "victim''${toString n}")) count
    ++ (if other then [ (build "other" "other" (held "other")) ] else [ ])
    ++ (if later then [ (build "later" "dies" "cat ''${gate} > $out") ] else [ ])
  '';

  # `dies-run <name> <arguments>`: `nix-build` with the time in front of every line of the log.
  run = pkgs.writeShellScriptBin "dies-run" ''
    name=$1
    shift
    rm -f "$name.log" "$name.exit"
    {
      status=0
      timeout 400 nix-build ${expr} --no-out-link --keep-going -vvv "$@" > "$name.outs" || status=$?
      echo "$status" > "$name.exit"
    } 2>&1 | ${pkgs.gawk}/bin/gawk '{ print systime(), $0; fflush() }' > "$name.log"
  '';

  builder =
    { ... }:
    {
      services.openssh.enable = true;
      virtualisation.writableStore = true;
      # On the disk, as on a real machine: the store is still there after a power cut.
      virtualisation.writableStoreUseTmpfs = false;
      virtualisation.diskSize = 4096;
      virtualisation.memorySize = 2048;
      nix.settings.sandbox = true;
      nix.settings.extra-sandbox-paths = [ "/run/dies" ];
      nix.settings.substituters = lib.mkForce [ ];
      systemd.tmpfiles.rules = [ "d /run/dies 1777 root root -" ];
    };
in

{
  options = {
    serverAliveInterval = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      description = ''
        `ServerAliveInterval` in the ssh configuration of the client. With `null` it has no
        setting at all, as on a freshly installed machine.
      '';
      default = 5;
    };
  };

  config = {
    name = lib.mkDefault "worst-dies";

    globalTimeout = 2700;

    nodes = {
      # The one that dies.
      builder1 =
        { config, pkgs, ... }:
        {
          imports = [ builder ];
          nix.settings.system-features = [ "dies" ];

          # sshd asks this script for the key. It can stop a login half way.
          services.openssh.authorizedKeysCommand = "/etc/ssh/dies-keys";
          services.openssh.authorizedKeysCommandUser = "root";
          environment.etc."ssh/dies-keys" = {
            mode = "0555";
            text = ''
              #!${pkgs.runtimeShell}
              export PATH=${pkgs.coreutils}/bin
              if [ -e /run/dies/hold-login ]; then
                touch /run/dies/login-is-held
                while [ -e /run/dies/hold-login ]; do sleep 0.2; done
              fi
              cat /root/login-key.pub
            '';
          };

          # The client starts this in place of `nix-daemon`. It can stop before the first word.
          environment.etc."dies-daemon".source = pkgs.writeShellScript "dies-daemon" ''
            if [ -e /run/dies/hold-daemon ]; then
              ${pkgs.coreutils}/bin/touch /run/dies/daemon-is-held
              while [ -e /run/dies/hold-daemon ]; do ${pkgs.coreutils}/bin/sleep 0.2; done
            fi
            exec ${config.nix.package}/bin/nix-daemon "$@"
          '';
        };

      # The healthy one.
      builder2 =
        { ... }:
        {
          imports = [ builder ];
          nix.settings.system-features = [
            "dies"
            "other"
          ];
        };

      client =
        { pkgs, ... }:
        {
          nix.settings.max-jobs = 0; # force remote building
          nix.distributedBuilds = true;
          nix.buildMachines = [
            {
              hostName = "builder1?remote-program=/etc/dies-daemon";
              sshUser = "root";
              sshKey = "/root/.ssh/id_ed25519";
              system = "i686-linux";
              maxJobs = 4;
              speedFactor = 2; # gets the first build
              supportedFeatures = [ "dies" ];
              protocol = "ssh-ng";
            }
            {
              hostName = "builder2";
              sshUser = "root";
              sshKey = "/root/.ssh/id_ed25519";
              system = "i686-linux";
              maxJobs = 8;
              speedFactor = 1;
              supportedFeatures = [
                "dies"
                "other"
              ];
              protocol = "ssh-ng";
            }
          ];
          virtualisation.writableStore = true;
          virtualisation.writableStoreUseTmpfs = false;
          virtualisation.diskSize = 4096;
          virtualisation.memorySize = 2048;
          virtualisation.additionalPaths = [ utils ];
          nix.settings.substituters = lib.mkForce [ ];
          environment.systemPackages = [ run ];
          programs.ssh.extraConfig = lib.optionalString (interval != null) ''
            ConnectTimeout 10
            ServerAliveInterval ${toString interval}
          '';
        };
    };

    testScript =
      { nodes }:
      ''
        # fmt: off
        import datetime as dt
        import re
        import shlex
        import subprocess
        import time

        interval = ${toString (if interval == null then 0 else interval)}

        # The longest time from the death of builder1 to the end of the client.
        if interval > 0:
            # ssh gives up after 3 intervals during the login, and after 4 intervals once logged in.
            # `ConnectTimeout` is 10 s, once for the IPv6 and once for the IPv4 address.
            limits = {
                "gone": 20, "auth": 3 * interval, "hello": 4 * interval, "upload": 4 * interval,
                "copy_back": 4 * interval, "power_off": 4 * interval,
            }
        else:
            # Linux: 60 + 3 * 5 s if the connection is quiet, 50 to 105 s if data is on the way.
            limits = {"auth": 75, "hello": 75, "upload": 105, "copy_back": 105, "power_blink": 75}

        # How many builds can go to both machines while the login hangs. Of 4, builder1 gets 3 first, and only
        # one of these may try to log in. Fewer without the ssh setting, because the old code waits again for
        # each of them.
        login_builds = 4 if interval > 0 else 2

        problems: list[str] = []


        def result(text):
            print(f"RESULT {text}", flush=True)


        def check(fine, what):
            """Only takes a note, so that the RESULT lines of the other cases still come."""
            if not fine:
                problems.append(what)
                result(f"PROBLEM {what}")


        def secs(n):
            return dt.timedelta(seconds=n)


        def now():
            """All times are from the clock of the client."""
            return int(client.succeed("date +%s"))


        def yes(machine, command):
            return machine.execute(command)[0] == 0


        def within(n, what, pred):
            end = time.monotonic() + n
            while time.monotonic() < end:
                if pred():
                    return True
                time.sleep(0.5)
            result(f"waited {n} s in vain: {what}")
            return False


        def start(run, kind, args="", tag=None, remote="local"):
            client.execute(
                f"NIX_REMOTE={remote} dies-run {run} --argstr tag {tag or run} --argstr kind {kind} {args} > /dev/null 2>&1 &"
            )


        def ended(run):
            return yes(client, f"test -e {run}.exit")


        def wait_end(run, n):
            """The exit status and the end time. A client that does not end by itself is a problem, and is stopped."""
            if not within(n, f"{run}: the client has to end", lambda: ended(run)):
                check(False, f"{run}: the client did not end by itself")
                client.execute("pkill -INT -x nix-build")
                if not within(20, f"{run}: the client has to end after Ctrl-C", lambda: ended(run)):
                    client.execute("pkill -KILL -x nix-build || true; pkill -KILL -x ssh || true")
                    within(20, f"{run}: the client has to end after SIGKILL", lambda: ended(run))
            time.sleep(1)  # the last lines of the log
            return client.succeed(f"cat {run}.exit").strip(), int(client.succeed(f"stat -c %Y {run}.exit"))


        def lines(run, pattern):
            """The lines of the log that match, each with the time it came."""
            out = client.execute(f"grep -a -E {shlex.quote(pattern)} {run}.log | cut -c 1-300")[1]
            found = [line.partition(" ") for line in out.split("\n")]
            return [(int(when), text.strip()) for when, _, text in found if when.isdigit()]


        def where(run, build):
            """The builder that a build was on at last."""
            on = lines(run, f"building '.*-{build}[.]drv' on 'ssh-ng://root@builder")
            found = re.findall(r"root@(builder[0-9])", on[-1][1]) if on else []
            return found[0] if found else "no builder"


        def started(machine, build):
            return yes(machine, f"test -e /run/dies/started-{build}")


        def go(machine, build):
            machine.succeed(f"touch /run/dies/go-{build}")


        def traffic(direction):
            """How many bytes the client has sent (tx) or received (rx)."""
            return int(client.execute(f"cat /sys/class/net/eth1/statistics/{direction}_bytes")[1])


        def slow(machine):
            """3 MB per second. A copy of 100 MB takes half a minute, long enough to be cut in the middle."""
            machine.succeed("tc qdisc replace dev eth1 root tbf rate 24mbit burst 64kb latency 400ms")


        def silence():
            """From now on every packet to and from builder1 gets lost."""
            for table in ["iptables", "ip6tables"]:
                builder1.succeed(f"{table} -w -I INPUT -i eth1 -j DROP", f"{table} -w -I OUTPUT -o eth1 -j DROP")


        def power_cut():
            """The power of builder1 goes off. What it has stored up to now is on its disk."""
            builder1.succeed("sync")
            builder1.crash()


        def heal():
            """Whatever the last case did to builder1, it works again after this."""
            builder1.succeed("true")  # starts it if its power is off
            builder1.unblock()
            for table in ["iptables", "ip6tables"]:
                for rule in ["INPUT -i", "OUTPUT -o"]:
                    builder1.execute(f"while {table} -w -D {rule} eth1 -j DROP 2> /dev/null; do true; done")
            builder1.succeed("rm -f /run/dies/hold-login /run/dies/hold-daemon /run/dies/*-is-held")
            for machine in [client, builder1]:
                machine.execute("tc qdisc del dev eth1 root 2> /dev/null")
            client.wait_until_succeeds("timeout 10 ssh -n builder1 true", timeout=secs(180))


        def busy_locks():
            """The build slots and upload locks that a process still holds."""
            return client.succeed(
                "cd /nix/var/nix/current-load; for f in *; do flock -n \"$f\" true || echo \"$f\"; done"
            ).split()


        def check_clean(run):
            locks = busy_locks()
            check(not locks, f"{run}: slots or upload locks are still taken: {locks}")
            check(within(10, f"{run}: no ssh is left", lambda: not yes(client, "pgrep -x ssh")), f"{run}: an ssh still runs")
            half = client.execute("ls -d /nix/store/tmp-* 2> /dev/null")[1].split()
            check(not half, f"{run}: half copies are left in the store: {half}")
            check(not lines(run, "Nix crashed"), f"{run}: Nix crashed")
            result(f"{run}: slots free: {'no' if locks else 'yes'}, half copies left: {len(half)}")


        def show_log(run):
            for _, text in lines(run, "error:|cannot build on|instead$|not responding|timed out|No route to|reset by")[:12]:
                result(f"{run}: log: {text}")


        def dies(run, kind, moment, kill, count=1, args="", remote="local", settle=0, afterwards=None):
            """
            Starts `count` builds for both machines and one build only for builder2. builder1 gets the first one
            and most of the others. Lets builder1 die at `moment`, and looks at how the client copes. Until the
            login is done, the builds can go to builder2.
            """
            login = kind == "quick"
            start(run, kind, f"--arg count {count} {args}", remote=remote)
            if not login:
                check(within(60, f"{run}: the healthy build runs", lambda: started(builder2, f"{run}-other")), f"{run}: no healthy build")
            check(within(90, f"{run}: the right moment", moment), f"{run}: the right moment never came")
            time.sleep(settle)
            died = now()
            kill()
            go(builder2, f"{run}-other")
            if afterwards is not None:
                afterwards(died)

            status, end = wait_end(run, limits[run] + 180)
            took = end - died
            # When the healthy build came back to the client.
            back = lines(run, f"copying path '.*-{run}-other' from 'ssh-ng://root@builder2")
            other = back[0][0] - died if back else None
            result(
                f"{run}: exit status {status}, over {took} s after builder1 died (ssh or Linux may need {limits[run]} s), "
                f"healthy build back after {other} s"
            )
            check(took <= limits[run] + 30, f"{run}: over only after {took} s")
            check(other is not None and other <= 12, f"{run}: the healthy build came back after {other} s, it had to wait for the dead machine")

            if login:
                failed = lines(run, "cannot build on 'ssh-ng://root@builder1")
                result(f"{run}: {len(failed)} failed logins for {count} builds, the first given up after {failed[0][0] - died if failed else None} s")
                check(status == "0", f"{run}: builder2 could do everything, but the exit status is {status}")
                check(len(failed) == 1, f"{run}: {len(failed)} failed logins, one is enough to know")
            else:
                named = lines(run, f"Cannot build '.*-{run}-victim0[.]drv' on 'ssh-ng://root@builder1")
                result(f"{run}: the error names the machine: {'yes' if named else 'no'}")
                check(status == "1", f"{run}: the exit status is {status}")
                check(bool(named), f"{run}: the error does not name the machine")
            show_log(run)
            check_clean(run)


        def new_run(run, kind, args="", tag=None):
            """A new client that has to end well."""
            began = now()
            start(run, kind, args, tag=tag)
            status, end = wait_end(run, 120)
            result(f"{run}: a new run has exit status {status} after {end - began} s, the build was on {where(run, f'{tag or run}-victim0')}")
            check(status == "0", f"{run}: a new run has exit status {status}")
            if status != "0":
                show_log(run)


        def gone():
            """All packets get lost before the login."""
            silence()
            dies("gone", "quick", lambda: lines("gone", "connecting to 'ssh-ng://root@builder1"), lambda: None, count=login_builds)


        def auth():
            """All packets get lost in the middle of the login."""
            builder1.succeed("touch /run/dies/hold-login")
            dies("auth", "quick", lambda: yes(builder1, "test -e /run/dies/login-is-held"), silence, count=login_builds)


        def hello():
            """All packets get lost after the login, before the first word of the daemon."""
            builder1.succeed("touch /run/dies/hold-daemon")
            dies("hello", "quick", lambda: yes(builder1, "test -e /run/dies/daemon-is-held"), silence, count=login_builds)


        def upload():
            """All packets get lost while the client sends 100 MB."""
            client.succeed("dd if=/dev/urandom of=big bs=1M count=100 2> /dev/null")
            big = client.succeed("nix-store --add big").strip()
            slow(client)
            before = traffic("tx")
            dies("upload", "upload", lambda: traffic("tx") > before + 8_000_000, silence, args=f"--argstr big {big}")
            heal()
            # The daemon there still has a lock on its half copy of `big`. The new run waits until
            # this daemon has seen that its client is gone.
            lost = builder1.execute("pgrep -c -f 'nix-daemon --[s]tdio'")[1].strip()
            result(f"upload: the network is back. How many daemons on builder1 still wait for the dead client: {lost}")
            new_run("upload_again", "upload", f"--argstr big {big}", tag="upload")


        def copy_back():
            """All packets get lost while builder1 sends back 100 MB. The build itself was done."""
            slow(builder1)
            before = traffic("rx")
            dies("copy_back", "copy", lambda: traffic("rx") > before + 8_000_000, silence)
            heal()
            new_run("copy_back_again", "copy", tag="copy_back")
            size = client.execute("stat -c %s /nix/store/*-copy_back-victim0")[1].strip()
            check(size == str(100 * 1024 * 1024), f"copy_back_again: the result has the size {size!r}")


        def comes_back():
            """The cable is out during one login only. Where does a later build of the same run go?"""
            builder1.block()
            go(builder2, "comes_back-other")
            start("comes_back", "quick", "--arg later true")
            check(
                within(60, "comes_back: the login has to fail", lambda: lines("comes_back", "cannot build on 'ssh-ng://root@builder1")),
                "comes_back: the login did not fail",
            )
            heal()
            go(builder2, "comes_back-gate")
            status, _ = wait_end("comes_back", 90)
            result(f"comes_back: exit status {status}. builder1 was back again, the later build of the same run went to {where('comes_back', 'comes_back-later')}")
            check(status == "0", f"comes_back: the exit status is {status}")
            check_clean("comes_back")


        def hiccup():
            """The cable is out for 8 seconds while a build runs. That is no reason to lose it."""
            go(builder2, "hiccup-other")
            start("hiccup", "held")
            check(within(60, "hiccup: the build runs", lambda: started(builder1, "hiccup-victim0")), "hiccup: the build never ran")
            time.sleep(3)
            builder1.block()
            time.sleep(8)
            builder1.unblock()
            go(builder1, "hiccup-victim0")
            status, _ = wait_end("hiccup", 90)
            result(f"hiccup: the cable was out for 8 s, exit status {status}")
            check(status == "0", f"hiccup: 8 s without a cable have ended the build, exit status {status}")
            show_log("hiccup")
            check_clean("hiccup")


        def options_ignored(run):
            stopped = lines(run, "timed out after")
            result(f"{run}: --timeout 5 and --max-silent-time 5 have stopped {len(stopped)} builds. All were silent for more than 8 s")


        def power_off():
            """The power goes off while a build runs. This client goes through its nix daemon, like a normal user."""
            dies(
                "power_off", "held", lambda: started(builder1, "power_off-victim0"), power_cut,
                args="--timeout 5 --max-silent-time 5", remote="daemon", settle=8,
            )
            options_ignored("power_off")
            words = "journalctl -u nix-daemon --no-pager -o cat | grep 'not responding' | tail -n 1"
            result(f"power_off: ssh's own words, in the journal: {client.execute(words)[1].strip()!r}, in the client's log: {len(lines('power_off', 'not responding'))} times")
            new_run("still_off", "quick", "--arg other false")
            check(where("still_off", "still_off-victim0") == "builder2", "still_off: the build was not on builder2")
            heal()
            new_run("on_again", "quick", "--arg other false")


        def power_blink():
            """The power is off for a moment. builder1 starts again and knows nothing of the old connection."""
            def boot(died):
                builder1.start()
                builder1.wait_for_unit("sshd", timeout=secs(180))
                waits = not ended("power_blink")
                result(f"power_blink: builder1 was back {now() - died} s after it died. Did the client still wait? {'yes' if waits else 'no'}")

            dies("power_blink", "held", lambda: started(builder1, "power_blink-victim0"), power_cut, remote="daemon", afterwards=boot)
            heal()
            new_run("blink_again", "quick", "--arg other false")


        def linux(idle, step, times, retries):
            """When Linux gives up: `idle` + `step` * `times` seconds without data, `retries` for data on the way."""
            for machine in [client, builder1]:
                machine.succeed(
                    f"sysctl -w net.ipv4.tcp_keepalive_time={idle} net.ipv4.tcp_keepalive_intvl={step} "
                    f"net.ipv4.tcp_keepalive_probes={times} net.ipv4.tcp_retries2={retries}"
                )


        def forever():
            """All packets get lost while a build runs, and Linux has its own values: 7200 + 75 * 9 seconds."""
            linux(7200, 75, 9, 15)
            start("forever", "held", "--timeout 5 --max-silent-time 5")
            check(
                within(60, "forever: both builds run", lambda: started(builder1, "forever-victim0") and started(builder2, "forever-other")),
                "forever: a build never ran",
            )
            silence()
            died = now()
            time.sleep(10)
            go(builder2, "forever-other")
            time.sleep(50)
            result(f"forever: {now() - died} s after builder1 died, the client {'has ended' if ended('forever') else 'still waits'} and holds {busy_locks()}")
            options_ignored("forever")
            check(bool(lines("forever", "copying path '.*-forever-other' from")), "forever: the healthy build did not come back")

            pressed = now()
            client.execute("pkill -INT -x nix-build")
            status, end = wait_end("forever", 30)
            result(f"forever: Ctrl-C ended the client after {end - pressed} s, exit status {status}")
            check(end - pressed <= 15, f"forever: Ctrl-C needed {end - pressed} s")
            check_clean("forever")

            orphan = "pgrep -f 'go-forever-victim[0]'"
            result(f"forever: builder1 still works on the lost build: {'yes' if yes(builder1, orphan) else 'no'}")
            heal()
            stops = within(90, "forever: builder1 has to drop the lost build", lambda: not yes(builder1, orphan))
            result(f"forever: with the network back, builder1 has dropped the lost build: {'yes' if stops else 'no'}")
            go(builder1, "forever-victim0")


        start_all()

        # Create an SSH key on the client.
        subprocess.run([
          "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
        ], capture_output=True, check=True)
        client.succeed("mkdir -p -m 700 /root/.ssh")
        client.copy_from_host("key", "/root/.ssh/id_ed25519")
        client.succeed("chmod 600 /root/.ssh/id_ed25519")
        client.wait_for_unit("multi-user.target")
        client.wait_for_unit("network-addresses-eth1.service")

        # Install the SSH key on the builders. builder1 reads it with its own script.
        builder1.copy_from_host("key.pub", "/root/login-key.pub")
        builder2.succeed("mkdir -p -m 700 /root/.ssh")
        builder2.copy_from_host("key.pub", "/root/.ssh/authorized_keys")
        for builder in [builder1, builder2]:
            builder.wait_for_unit("sshd")
            builder.wait_for_unit("multi-user.target")
            builder.wait_for_unit("network-addresses-eth1.service")
            # `-n` keeps ssh off the driver's stdin. The timeout and retries stop
            # a stuck first connection from hanging the test.
            client.wait_until_succeeds(
                f"timeout 30 ssh -n -o StrictHostKeyChecking=no {builder.name} true", timeout=secs(180)
            )

        with subtest("everything is healthy"):
            go(builder2, "healthy-other")
            start("healthy", "quick")
            status, _ = wait_end("healthy", 90)
            old = bool(lines("healthy", "starting build hook '"))
            result(f"code: {'old, one helper process for each build' if old else 'new, inside the worker'}")
            settings = client.execute("ssh -G builder1 | grep -E '^(connecttimeout|serveralive|tcpkeepalive)'")[1]
            result(f"ssh settings: {', '.join(settings.splitlines())}")
            result(f"healthy: exit status {status}, victim0 on {where('healthy', 'healthy-victim0')}, other on {where('healthy', 'healthy-other')}")
            show_log("healthy")
            assert status == "0", "nothing works, even without a dead machine"
            check_clean("healthy")

        if interval > 0:
            cases = [gone, auth, hello, upload, copy_back, comes_back, hiccup, power_off]
        else:
            linux(60, 5, 3, 7)
            cases = [auth, hello, upload, copy_back, power_blink, forever]

        for run_case in cases:
            with subtest(f"{run_case.__name__}: {run_case.__doc__}"):
                began = time.monotonic()
                try:
                    run_case()
                except Exception as e:
                    check(False, f"{run_case.__name__}: the test itself has failed: {e}")
                    # Its client may still run. The next case needs a clean start.
                    client.execute("pkill -INT -x nix-build && sleep 5; pkill -KILL -x nix-build || true; pkill -KILL -x ssh || true")
                heal()
                result(f"{run_case.__name__}: this case took {round(time.monotonic() - began)} s")

        result(f"summary: {len(problems)} problems")
        assert not problems, "\n".join(problems)
      '';
  };
}
