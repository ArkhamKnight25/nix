# Many builds become ready at once for one machine, whose sshd refuses logins
# when too many are in progress (`MaxStartups`). All of them must still build.
test@{
  config,
  lib,
  hostPkgs,
  ...
}:

let
  pkgs = config.nodes.client.nixpkgs.pkgs;

  utils = pkgs.pkgsStatic.busybox;

  # The derivations do not depend on each other, so all are ready at once.
  expr = pkgs.writeText "login-limit.nix" ''
    let
      utils = builtins.storePath ${utils};
    in
    builtins.genList (n: derivation {
      name = "login-limit-''${toString n}";
      system = "i686-linux";
      PATH = "''${utils}/bin";
      builder = "''${utils}/bin/sh";
      args = [ "-c" "mkdir $out" ];
    }) ${toString config.builds}
  '';
in

{
  options = {
    builds = lib.mkOption {
      type = lib.types.ints.positive;
      description = ''
        How many builds start at once.
      '';
      default = 8;
    };

    builders.config = lib.mkOption {
      type = lib.types.deferredModule;
      description = ''
        Configuration to add to the builder node.
      '';
      default = {
        # Refuse every login beyond two that are in progress.
        services.openssh.settings.MaxStartups = "2:100:2";
      };
    };
  };

  config = {
    name = lib.mkDefault "remote-builds-ssh-ng-login-limit";

    nodes = {
      builder =
        { config, pkgs, ... }:
        {
          imports = [ test.config.builders.config ];
          services.openssh.enable = true;
          # Log every refused login, not only the first.
          services.openssh.settings.LogLevel = "VERBOSE";
          virtualisation.writableStore = true;
          virtualisation.memorySize = 2048;
          nix.settings.sandbox = true;
          nix.settings.substituters = lib.mkForce [ ];
        };

      client =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          nix.settings.max-jobs = 0; # force remote building
          nix.distributedBuilds = true;
          nix.buildMachines = [
            {
              hostName = "builder";
              sshUser = "root";
              sshKey = "/root/.ssh/id_ed25519";
              system = "i686-linux";
              maxJobs = test.config.builds;
              protocol = "ssh-ng";
            }
          ];
          virtualisation.writableStore = true;
          virtualisation.memorySize = 2048;
          virtualisation.additionalPaths = [ utils ];
          nix.settings.substituters = lib.mkForce [ ];
          programs.ssh.extraConfig = "ConnectTimeout 30";
        };
    };

    testScript =
      { nodes }:
      ''
        # fmt: off
        import subprocess

        builds = ${toString config.builds}

        start_all()

        # Create an SSH key on the client.
        subprocess.run([
          "${hostPkgs.openssh}/bin/ssh-keygen", "-t", "ed25519", "-f", "key", "-N", ""
        ], capture_output=True, check=True)
        client.succeed("mkdir -p -m 700 /root/.ssh")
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

        # `--keep-going`, so that every build gets its try and the log shows how many failed.
        status, _ = client.execute(
            "timeout 300 nix-build ${expr} --no-out-link --keep-going -vvv > outs 2> build.log"
        )

        # What happened, whether or not the builds passed.
        refused = client.execute("grep -c 'cannot build on' build.log")[1].strip()
        dropped = builder.execute("journalctl --no-pager | grep -c 'past MaxStartups'")[1].strip()
        print(f"RESULT builds={builds} exit={status} failed-logins={refused} dropped-by-sshd={dropped}")
        print(client.execute("grep -E 'cannot build on|error:' build.log | sort | uniq -c | head -n 40")[1])
        print(builder.execute("journalctl --no-pager | grep MaxStartups | head -n 10")[1])

        assert status == 0, f"nix-build exited with {status}; {refused} logins failed"
        outs = client.succeed("cat outs").split()
        assert len(outs) == builds, outs
        for out in outs:
            builder.succeed(f"test -e {out}")

        # Nothing is left behind on either side.
        client.wait_until_fails("pgrep -x ssh", timeout=30)
        builder.wait_until_fails("pgrep -f '[n]ix-daemon --stdio'", timeout=30)

        # The builds ran in-process on the ssh-ng machine, not through a hook.
        assert int(client.succeed("grep -c 'remote build done' build.log")) == builds
        client.fail("grep -q 'starting build hook' build.log")
      '';
  };
}
