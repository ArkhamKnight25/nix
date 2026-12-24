# No space left, on the client or on the builder, at the worst moments of a
# remote build. The user must get a clear error, nothing half may count as
# valid, and with space again the same build must work.
#
# The store of these machines is a tmpfs under an overlay, so a remount sets
# its size while everything runs.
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
      drv = name: script: derivation {
        name = "wdisk-''${name}";
        system = "i686-linux";
        PATH = "''${utils}/bin";
        builder = "''${utils}/bin/sh";
        args = [ "-e" "-c" script ];
      };
      small = name: drv name "echo ''${name} > $out";
      # Different in every build, so a second build would show.
      big = name: drv name "dd if=/dev/urandom of=$out bs=1M count=60";
      input = builtins.path { path = /root/worst/big-input; name = "wdisk-big-input"; };
      # `eater` needs this too, so it starts when `slow2` is already running.
      first = drv "first" "sleep 5; echo first > $out";
    in
    builtins.listToAttrs (map (name: { inherit name; value = small name; }) [
      "warm1" "warm2"
      "small1" "small2" "small3" "small4" "small5" "small6" "small7"
    ])
    // {
      big1 = big "big1";
      big2 = big "big2";
      slow1 = drv "slow1" "sleep 15; echo slow1 > $out";
      slow2 = drv "slow2" "sleep 15; echo slow2 > $out";
      empty = drv "empty" "mkdir $out";
      two = derivation {
        name = "wdisk-two";
        outputs = [ "out" "big" ];
        system = "i686-linux";
        PATH = "''${utils}/bin";
        builder = "''${utils}/bin/sh";
        args = [ "-e" "-c" "echo two > $out; mkdir $big; echo $out > $big/ref; dd if=/dev/urandom of=$big/data bs=1M count=60" ];
      };
      chatty = drv "chatty" "base64 /dev/urandom | head -n 40000; echo chatty > $out";
      eater = drv "eater" "cat ''${first} ''${input} | wc -c > $out";
      late = drv "late" ": marker-late; sleep 20; echo late > $out";
    }
  '';
in

{
  imports = [ ./worst-disk-common.nix ];

  name = lib.mkDefault "worst-disk-full";

  slots = 4;

  testScript =
    { nodes }:
    ''
      ${config.helpers}

      # Free space, in KiB, that lets small results in but not the 60 MiB ones.
      A_LITTLE = 20480

      client.succeed(f"dd if=/dev/urandom of={work}/big-input bs=1M count=60 2> /dev/null", timeout=60)
      instantiate("${builds}")
      big_input = client.succeed(
          f"nix-store --query --references {drv['eater']} | grep -e -wdisk-big-input", timeout=60
      ).strip()


      def kib(machine, column: str) -> int:
          return int(machine.succeed(f"df -k --output={column} /nix/.rw-store | tail -n 1", timeout=30))


      size = {machine.name: kib(machine, "size") for machine in [client, builder]}


      def leave_free(machine, free: int) -> None:
          """Shrinks the store of a machine until only `free` KiB are left. 0 means not one byte."""
          machine.succeed(
              f"mount -o remount,size={kib(machine, 'used') + max(free, 1024)}k /nix/.rw-store", timeout=30
          )
          if free == 0:
              # Not visible in /nix/store, which shows only the directory `upper`.
              machine.execute("dd if=/dev/zero of=/nix/.rw-store/fill bs=4k 2> /dev/null", timeout=60)
              machine.fail("echo x > /nix/.rw-store/probe", timeout=30)
          result(f"{machine.name}: {kib(machine, 'avail')} KiB left in the store")


      def space_again() -> None:
          for machine in [client, builder]:
              machine.succeed(
                  "rm -f /nix/.rw-store/fill /nix/.rw-store/probe;"
                  f" mount -o remount,size={size[machine.name]}k /nix/.rw-store",
                  timeout=30,
              )


      def hash_of(machine, path: str) -> str:
          return machine.succeed(f"nix-store --query --hash {path}", timeout=60).strip()


      def told_no_space(text: str, name: str) -> bool:
          """Whether the user was told that a disk is full, for this very build."""
          full = "No space left on device"
          if old_code:
              # The hook says it on a line of its own.
              return full in text and drv[name] in text
          return any(full in line and drv[name] in line for line in text.splitlines())


      def error_names_builder(text: str) -> bool:
          """Whether the error names the machine. The line `building ... on ...` before it does not count."""
          return "ssh-ng://root@builder" in text.partition("error:")[2]


      def nothing_half(what: str) -> None:
          for machine in [client, builder]:
              left = leftovers(machine)
              check(not left, f"{what}: nothing half in the store of the {machine.name} {left}")


      def works_now(to: str, names: str) -> None:
          check(run(to, as_root(names)) == 0, f"{to}: with space again the same build works")
          for name in names.split():
              ok = client.execute(f"nix-store --verify-path {out[name]}", timeout=60)[0] == 0
              check(ok, f"{to}: {name} is there and correct")


      # The user's words for a full disk, to compare them at the end.
      words: dict[str, str] = {}


      def keep_words(which: str, text: str, name: str) -> None:
          for line in text.splitlines():
              if "No space left on device" in line and drv[name] in line:
                  words[which] = re.sub(r"[0-9]+", "N", line.replace(drv[name], "DRV")).strip()


      def no_trouble_yet() -> None:
          check(run("warm-root", as_root("warm1", "-vvv")) == 0, "a build as root works")
          in_the_worker("warm-root", 1)
          check(run("warm-alice", as_alice("warm2", "--debug")) == 0, "a build as alice works")
          in_the_worker("warm-alice", 1)


      def client_has_no_byte() -> None:
          leave_free(client, 0)
          check(failed(run("f1", as_root("small1 small2 small3"))), "F1: the run ends with an error")
          text = show("f1")
          keep_words("the client's disk is full", text, "small1")
          for name in ["small1", "small2", "small3"]:
              check(told_no_space(text, name), f"F1: the user is told that a disk is full, for {name}")
              check(not valid(client, out[name]), f"F1: {name} is not valid on the client")
              check(valid(builder, out[name]), f"F1: {name} was built on the builder")
          nothing_half("F1")
          all_quiet("F1")


      def client_has_a_little() -> None:
          leave_free(client, A_LITTLE)
          check(failed(run("f2-beside", as_root("big1 slow1"))), "F2: the run with the big result ends with an error")
          check(told_no_space(show("f2-beside"), "big1"), "F2: the user is told that a disk is full")
          check(not valid(client, out["big1"]), "F2: the big result is not valid")
          check(valid(client, out["slow1"]), "F2: the build that ran beside it is fine")

          # One slot only. The big one is first in line, the others wait for its slot.
          one_slot = "--option builders 'ssh-ng://root@builder i686-linux /root/.ssh/id_ed25519 1 1'"
          check(failed(run("f2-queue", as_root("big1 small4 small5", one_slot))), "F2: the run with one slot ends with an error")
          first = client.execute(f"grep -m 1 -o \"building '[^']*'\" {work}/f2-queue.log", timeout=30)[1].strip()
          result(f"F2: first in line was {first}")
          check(not valid(client, out["big1"]), "F2: the big result is still not valid")
          for name in ["small4", "small5"]:
              check(valid(client, out[name]), f"F2: {name} got the slot after the failure, in the same run")
          nothing_half("F2")
          all_quiet("F2")


      def client_daemon_has_a_little() -> None:
          leave_free(client, A_LITTLE)
          check(failed(run("f3-big", as_alice("big1"))), "F3: alice gets an error")
          check(told_no_space(show("f3-big"), "big1"), "F3: alice is told that a disk is full")
          check(not valid(client, out["big1"]), "F3: the big result is not valid")
          check(run("f3-small", as_alice("small6")) == 0, "F3: the next build of alice works")
          nothing_half("F3")
          all_quiet("F3")


      def client_has_space_again() -> None:
          before = hash_of(builder, out["big1"])
          works_now("f4", "small1 small2 small3 big1")
          check(hash_of(builder, out["big1"]) == before, "F4: the builder did not build it again")
          check(hash_of(client, out["big1"]) == before, "F4: the client has the same content")


      def one_of_two_results_fits() -> None:
          leave_free(client, A_LITTLE)
          check(failed(run("f5", as_root("two"))), "F5: the run ends with an error")
          check(told_no_space(show("f5"), "two"), "F5: the user is told that a disk is full")
          result(f"F5: the small result is valid: {valid(client, out['two'])}")
          check(not valid(client, out["two-big"]), "F5: the big result is not valid")
          nothing_half("F5")
          all_quiet("F5")
          space_again()
          works_now("f5-again", "two")
          check(valid(client, out["two-big"]), "F5: with space again the big result is valid too")


      def empty_result_and_no_byte() -> None:
          # Only shown: the result needs no space, but deleting its lock file does.
          leave_free(client, 0)
          status = run("f6", as_root("empty"))
          show("f6")
          result(f"F6: exit status {status}, and the result is valid: {valid(client, out['empty'])}")
          status = run("f6-second", as_root("empty"))
          result(f"F6: a second try on the full disk has exit status {status}")
          space_again()
          works_now("f6-again", "empty")
          nothing_half("F6")


      def no_log_disk() -> None:
          """Takes the file system of `with_log_disk` away again."""
          client.succeed("while mountpoint -q /nix/var/log/nix; do umount -l /nix/var/log/nix; done", timeout=30)


      def with_log_disk(options: str, to: str, name: str) -> int:
          """Builds while the build logs of the client have a small file system of their own."""
          client.succeed(
              f"mkdir -p /nix/var/log/nix; mount -t tmpfs -o {options} tmpfs /nix/var/log/nix", timeout=30
          )
          status = run(to, as_root(name))
          no_log_disk()
          return status


      def log_disk_full() -> None:
          status = with_log_disk("size=64k", "f7", "chatty")
          ignored = client.execute(f"grep -F -m 3 'error (ignored)' {work}/f7.log", timeout=30)[1]
          for line in ignored.splitlines():
              result(f"  f7 says: {line}")
          result(f"F7: {count('f7', 'error (ignored)')} lines like this. Exit status {status}")
          if old_code:
              show("f7")
          else:
              check(status == 0, "F7: a full disk for the log does not fail the build")
          works_now("f7-again", "chatty")
          all_quiet("F7")


      def no_log_file_possible() -> None:
          # Only shown: no log could be a reason to fail, or not.
          status = with_log_disk("size=64k,nr_inodes=2", "f8", "small7")
          show("f8")
          result(f"F8: without any log file the exit status is {status}")
          works_now("f8-again", "small7")
          all_quiet("F8")


      def input_does_not_fit_on_builder() -> None:
          leave_free(builder, A_LITTLE)
          # The upload for `eater` fills the disk for a moment. `slow2` starts before that and
          # writes its result after that, so nothing may happen to it.
          check(failed(run("f9", as_root("eater slow2"))), "F9: the run ends with an error")
          text = show("f9")
          keep_words("the builder's disk is full", text, "eater")
          check(told_no_space(text, "eater"), "F9: the user is told that a disk is full")
          check(not valid(builder, big_input), "F9: the input is not valid on the builder")
          check(valid(client, out["slow2"]), "F9: the other build of the same run is fine")
          nothing_half("F9")
          all_quiet("F9")
          space_again()
          works_now("f9-again", "eater")


      def result_does_not_fit_on_builder() -> None:
          leave_free(builder, A_LITTLE)
          for to, command in [("f10-root", as_root("big2")), ("f10-alice", as_alice("big2"))]:
              check(failed(run(to, command)), f"F10: {to} ends with an error")
              text = show(to)
              check("lack of free disk space" in text, f"F10: {to} is told that a disk is full")
              # The weak point: without the name nobody knows which disk.
              result(f"F10: {to} is told which machine: {error_names_builder(text)}")
          nothing_half("F10")
          all_quiet("F10")
          space_again()
          works_now("f10-again", "big2")


      def database_full_at_the_end() -> None:
          # Give the database a file system of its own. It stays there.
          client.succeed(
              "systemctl stop nix-daemon.service",
              f"cp -a /nix/var/nix/db {work}/db",
              f"mount -t tmpfs -o mode=0755,size=$(( $(du -sk {work}/db | cut -f 1) + 20480 ))k tmpfs /nix/var/nix/db",
              f"cp -a {work}/db/. /nix/var/nix/db/",
              timeout=60,
          )
          start("f11", as_root("late"))
          check(wait_until(lambda: running("late"), 60) is not None, "F11: the build runs on the builder")
          client.execute("dd if=/dev/zero of=/nix/var/nix/db/fill bs=4k 2> /dev/null", timeout=60)
          status = finish("f11", 120)
          client.succeed("rm -f /nix/var/nix/db/fill", timeout=30)
          text = show("f11")
          check(failed(status), "F11: the run ends with an error")
          check("/nix/var/nix/db/db.sqlite" in text, "F11: the user is told that it is the database")
          result(f"F11: the user is told that it is full: {'is full' in text}")
          there = client.execute(f"test -e {out['late']}", timeout=30)[0] == 0
          result(f"F11: the files are there: {there}")
          check(not valid(client, out["late"]), "F11: they do not count as valid")
          all_quiet("F11")
          works_now("f11-again", "late")


      def tidy() -> None:
          space_again()
          no_log_disk()


      try_case("F0: builds work, and inside the worker", no_trouble_yet, tidy)
      try_case("F1: the client has no byte left, three builds at once", client_has_no_byte, tidy)
      try_case("F2: the client has 20 MiB left, the result has 60", client_has_a_little, tidy)
      try_case("F3: the same through the client's daemon", client_daemon_has_a_little, tidy)
      try_case("F4: space again", client_has_space_again, tidy)
      try_case("F5: one of two results fits", one_of_two_results_fits, tidy)
      try_case("F6: no byte left, and an empty result", empty_result_and_no_byte, tidy)
      try_case("F7: the disk for the build log is full", log_disk_full, tidy)
      try_case("F8: no file for the build log can be made", no_log_file_possible, tidy)
      try_case("F9: an input does not fit on the builder", input_does_not_fit_on_builder, tidy)
      try_case("F10: the result does not fit on the builder", result_does_not_fit_on_builder, tidy)
      try_case("F11: the client's database is full at the very end", database_full_at_the_end, tidy)

      # Can the user see from the words WHICH disk is full?
      for which, line in words.items():
          result(f"{which}: {line}")
      if len(words) == 2:
          result(f"both have the same words: {len(set(words.values())) == 1}")

      verdict()
    '';
}
