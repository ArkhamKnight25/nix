#!/usr/bin/env python3
"""Reads what the jobs of `default.nix` collected and says what it means.

Prints one line that starts with `RESULT ` for each finding. The exit status is 1
when something is really wrong, and 0 when there is nothing or only things to look
at. The full text of each alarm goes to the file that `--details` names.
"""

import argparse
import collections
import json
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath

# Files that nearly every alarm goes through, so they say nothing about the change.
GENERIC = {"main.cc", "configuration.hh"}

# Files that only end the program. The interesting place comes after them.
ENDING = {"wrap-assert-fail.cc", "crash-handler.cc"}

# The modes of `guard-check.cc` that make a mistake which the guard must find.
MISTAKES = {"use-after-free", "overflow", "race"}


@dataclass
class Frame:
    function: str
    file: str
    line: str

    @property
    def base(self) -> str:
        return re.sub(r"^[0-9a-z]{32}-", "", PurePosixPath(self.file).name)

    @property
    def is_nix(self) -> bool:
        if not self.base.endswith((".cc", ".hh")) or self.base in ENDING or self.function.startswith("nix::panic("):
            return False
        if any(x in self.file for x in ("libstdc++", "libsanitizer", "googletest")):
            return False
        if self.base == "guard-check.cc" or "/include/nix/" in self.file:
            return True
        return not self.file.startswith("/nix/store/")

    def __str__(self) -> str:
        name = self.function.replace("(anonymous namespace)::", "")
        name = re.split(r"(?<!operator)\(", name)[0]
        if not self.file:
            return name or "an unknown place"
        return f"{name} ({self.base}:{self.line})" if name else f"{self.base}:{self.line}"


@dataclass
class Alarm:
    tool: str
    kind: str
    # Set for UndefinedBehaviorSanitizer, which names the place in its first line.
    place: Frame | None = None
    text: list[str] = field(default_factory=list)

    @property
    def stacks(self) -> list[list[Frame]]:
        """The call lists that matter, not the ones that only tell how a thread was made."""
        stacks: list[list[Frame]] = []
        stack: list[Frame] = []
        title = ""
        for line in self.text:
            if m := re.match(r"\s*#(\d+) (.*)$", line):
                if m[1] == "0":
                    stack = []
                    if not re.match(r"\s*(Thread T\d+|Location is|As if|Mutex M\d+ \(0x)", title):
                        stacks.append(stack)
                stack.append(parse_frame(m[2]))
            elif line.strip():
                title = line
        return stacks

    @property
    def tops(self) -> list[Frame]:
        """Where it happened: the first line of Nix in each stack."""
        if self.place:
            function = self.stacks[0][0].function if self.stacks else ""
            return [Frame(function, self.place.file, self.place.line)]
        nix = [[f for f in stack if f.is_nix] for stack in self.stacks]
        if any(nix):
            return [stack[0] for stack in nix if stack]
        return [stack[0] for stack in self.stacks]

    @property
    def key(self) -> tuple[str, ...]:
        return (self.tool, re.sub(r"\d+", "N", self.kind), *sorted(str(f) for f in self.tops))

    def has(self, *names: str) -> bool:
        """Whether a function in the stacks that matter has one of these in its name."""
        return any(n in f.function for s in self.stacks for f in s for n in names)

    @property
    def is_mistake(self) -> bool:
        """Whether `guard-check.cc` made this mistake on purpose."""
        return any(re.search(r"\bmistake[A-Z]", f.function) for s in self.stacks for f in s)

    def __str__(self) -> str:
        where = " and ".join(dict.fromkeys(str(f) for f in self.tops)) or "an unknown place"
        return f"{self.kind} in {where}"


def parse_frame(text: str) -> Frame:
    while m := re.search(r"\s+\((?:BuildId: [0-9a-f]+|[^()\s]*\+0x[0-9a-f]+)\)$", text):
        text = text[: m.start()]
    text = re.sub(r"^0x[0-9a-f]+\s*(in )?", "", text)
    if m := re.match(r"(.*\S)\s+(\S+?):(\d+)(?::\d+)?$", text):
        return Frame(m[1], m[2], m[3])
    return Frame(text.removesuffix(" <null>").strip(), "", "")


def error_kind(text: str) -> str:
    if m := re.match(r"attempting (double-free|free)", text):
        return "bad-free" if m[1] == "free" else m[1]
    m = re.match(r"[\w-]+", text)
    return m[0] if m else text


def many(number: int) -> str:
    return "once" if number == 1 else f"{number} times"


class Log:
    """The alarms of one test."""

    def __init__(self) -> None:
        self.alarms: list[Alarm] = []
        self.harmless: list[str] = []
        self.broken: list[str] = []

    def read(self, text: str) -> None:
        current: Alarm | None = None
        for line in text.splitlines():
            started = self.start(line)
            if started:
                current = started
                self.alarms.append(current)
            elif re.match(r"=+$", line) and current and current.tool == "ThreadSanitizer":
                current = None
            if current:
                current.text.append(line)

    def start(self, line: str) -> Alarm | None:
        if re.search(r"FATAL: \w+Sanitizer|Sanitizer: CHECK failed|ERROR: Can't open file|Sanitizer failed to", line):
            self.broken.append(line.strip())
        elif m := re.search(r"==\d+==ERROR: (\w+Sanitizer): (.*)$", line):
            return Alarm(m[1], error_kind(m[2]))
        elif m := re.search(r"WARNING: (ThreadSanitizer): (.*?)(?: \(pid=\d+\))?$", line):
            return Alarm(m[1], m[2])
        elif m := re.match(r"(\S+?):(\d+):\d+: runtime error: (.*)$", line):
            return Alarm("UndefinedBehaviorSanitizer", f"runtime error: {m[3]}", Frame("", m[1], m[2]))
        elif m := re.search(r"==\d+==WARNING: (ASan [^:]*)", line):
            self.harmless.append(m[1])
        return None

    def read_folder(self, folder: Path) -> None:
        if folder.is_dir():
            for file in sorted(folder.iterdir()):
                self.read(file.read_text(errors="replace"))


class Change:
    """Which files the branch touched, from `git diff --name-status`."""

    def __init__(self, file: Path) -> None:
        self.changed: set[str] = set()
        self.new: set[str] = set()
        for line in file.read_text().splitlines():
            status, *paths = line.split("\t")
            name = PurePosixPath(paths[-1]).name
            if status == "D" or not name.endswith((".cc", ".hh")) or name in GENERIC:
                continue
            self.changed.add(name)
            if status == "A":
                self.new.add(name)

    def touched_by(self, alarm: Alarm) -> bool:
        if any(f.base in self.changed for f in alarm.tops):
            return True
        return any(f.is_nix and f.base in self.new for s in alarm.stacks for f in s)


class Report:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.asan = args.guard == "asan"
        self.annotated = args.fibers == "annotated"
        self.change = Change(args.changed)
        self.logs: dict[str, Log] = {}
        self.bad: list[str] = []
        # Whether these results say nothing about the code.
        self.useless = False
        # Whether the guard gave alarms where it should not.
        self.doubt = False
        self.details: list[str] = []

    def say(self, text: str) -> None:
        print(f"RESULT {text}")

    def wrong(self, text: str, reason: str, useless: bool = False) -> None:
        self.say(text)
        self.bad.append(reason)
        self.useless |= useless

    def log_of(self, name: str, folder: Path) -> Log:
        log = self.logs[name] = Log()
        log.read_folder(folder / "alarms" / name)
        return log

    # The guard itself.

    def guard(self, folder: Path) -> None:
        for file in sorted(folder.glob("guard-*.status")):
            mode = file.stem.removeprefix("guard-")
            status = file.read_text().strip()
            log = Log()
            log.read_folder(folder / "alarms" / file.stem)
            log.read(file.with_suffix(".txt").read_text(errors="replace"))
            found = [a for a in log.alarms if a.is_mistake]

            if log.broken:
                self.wrong(f"guard {mode}: BROKEN: {log.broken[0]}", "the guard is broken", useless=True)
            elif mode in MISTAKES:
                if found:
                    self.say(f"guard {mode}: found, as it should be ({found[0]})")
                else:
                    self.wrong(
                        f"guard {mode}: NOT FOUND (status {status}), the guard is blind",
                        "the guard is blind",
                        useless=True,
                    )
            elif mode == "race-after-fork":
                seen = "found" if found else "not found, as expected: no guard in the child of a program with threads"
                self.say(f"guard {mode}: {seen}")
            elif log.alarms:
                expected = {
                    "clean-exception": not self.asan,
                    "clean-many-errors": self.asan and not self.annotated,
                }.get(mode, False)
                self.doubt |= not expected
                self.say(
                    f"guard {mode}: FALSE ALARM for correct code, {'as expected' if expected else 'NOT expected'}"
                    f" ({log.alarms[0]})"
                )
            elif status != "0":
                self.wrong(
                    f"guard {mode}: BROKEN, status {status} without an alarm: coroutines do not work in this build",
                    "coroutines do not work in this build",
                    useless=True,
                )
            else:
                self.say(f"guard {mode}: quiet, as it should be")

    # The unit tests.

    def unit(self, folder: Path) -> None:
        count: collections.Counter[str] = collections.Counter()
        missing = []
        for file in sorted(folder.glob("unit-*.status")):
            group = file.stem.removeprefix("unit-")
            status = file.read_text().strip()
            text = file.with_suffix(".txt").read_text(errors="replace")
            self.log_of(file.stem, folder).read(text)

            try:
                suites = json.loads(file.with_suffix(".json").read_text())["testsuites"]
            except (OSError, ValueError, KeyError):
                running = re.findall(r"^\[ RUN +\] (\S+)", text, re.MULTILINE)
                where = f"in {running[-1]}" if running else "before the first test"
                why = "ran too long" if status in ("124", "137") else f"ended with status {status}"
                self.wrong(f"unit {group}: DIED {where}, {why}", f"unit tests {group} died")
                continue

            tests = [(f"{s['name']}.{t['name']}", t) for s in suites for t in s["testsuite"]]
            failed = [name for name, t in tests if t.get("failures")]
            skipped = [name for name, t in tests if t.get("result") == "SKIPPED"]
            count["failed"] += len(failed)
            count["skipped"] += len(skipped)
            count["passed"] += len(tests) - len(failed) - len(skipped)
            if not tests:
                missing.append(group)
            if failed:
                self.wrong(f"unit {group}: FAILED: {', '.join(failed)}", f"unit tests {group} failed")
            elif status != "0":
                self.wrong(f"unit {group}: status {status} at the end", f"unit tests {group} died at the end")
        self.say(f"unit tests: {count['passed']} passed, {count['skipped']} skipped, {count['failed']} failed")
        if missing:
            self.say(f"unit tests that this code does not have: {', '.join(missing)}")

    # The functional tests.

    def functional(self, folder: Path) -> None:
        def short(name: str) -> str:
            return re.sub(r".*[:/ ]", "", name.strip())

        def read(name: str) -> dict[str, dict]:
            runs = {}
            file = folder / f"{name}-with-guard.json"
            for line in file.read_text(errors="replace").splitlines() if file.exists() else []:
                try:
                    run = json.loads(line)
                except ValueError:
                    continue
                runs[short(run["name"])] = run
            return runs

        chosen = [short(line) for line in (folder / "chosen.txt").read_text().splitlines() if line.strip()]
        first, again = read("first"), read("again")
        for name in chosen:
            log = self.log_of(name, folder)
            # Programs that lost their environment write their alarms here.
            for run in (first.get(name), again.get(name)):
                if run:
                    log.read(run.get("stdout") or "")
                    log.read(run.get("stderr") or "")

        def why(run: dict) -> str:
            code = run.get("returncode")
            if run["result"] == "INTERRUPT":
                return "stopped, the time for all tests was over"
            if run["result"] == "TIMEOUT" or code == 124:
                return "a time limit ended it, so it is too slow or it hangs"
            lines = [x for x in (run.get("stdout") or "").splitlines() if x.strip()]
            return f"status {code}, last line: {lines[-1].strip()[:200]}" if lines else f"status {code}"

        count = collections.Counter(
            "failed" if r.get("is_fail") else "skipped" if r["result"] == "SKIP" else "passed" for r in first.values()
        )
        self.say(
            f"functional tests: {len(chosen)} chosen, {count['passed']} passed,"
            f" {count['skipped']} skipped, {count['failed']} failed at first"
        )
        if first:
            slow = sorted(first.items(), key=lambda item: -(item[1].get("duration") or 0))[:3]
            self.say("slowest: " + ", ".join(f"{name} {r.get('duration') or 0:.0f} s" for name, r in slow))

        for name, run in first.items():
            if not run.get("is_fail"):
                continue
            second = again.get(name)
            if second and not second.get("is_fail"):
                self.say(f"test {name}: failed once ({why(run)}), passed alone. Slow, or it depends on timing")
            else:
                self.wrong(f"test {name}: FAILED ({why(second or run)})", f"{name} failed")
        if missing := [name for name in chosen if name not in first]:
            self.wrong(f"tests that did not run, the time was over: {', '.join(missing)}", "not all tests ran")

    # All alarms of the tests.

    def judge(self, alarm: Alarm) -> tuple[str, str]:
        ours = self.change.touched_by(alarm)
        where = "" if ours else ", not in a file of the change"

        if alarm.tool == "UndefinedBehaviorSanitizer":
            return ("REAL", "") if ours else ("OLD CODE", "")

        if alarm.tool == "AddressSanitizer":
            if alarm.kind.startswith("stack-") and alarm.kind != "stack-overflow" and not self.annotated:
                return "LOOK TWICE", "often false with these stacks, real if the annotated build has it too"
            if self.annotated and alarm.has("__cxa_"):
                return "LOOK TWICE", "two coroutines mixed up their errors: not on Linux today, but real on macOS"
            if alarm.kind == "ABRT":
                return "REAL", "an assert or an unexpected error ended the program" + where
            return "REAL", where.removeprefix(", ")

        if "ERROR: ThreadSanitizer" in alarm.text[0]:
            return "REAL", "the program died" + where
        if alarm.has("exception_ptr", "__cxa_"):
            return "LOOK TWICE", "usually false: the C++ library counts the users of an error where nobody looks"
        if not ours:
            return "OLD CODE", ""
        if not self.annotated:
            return "LOOK TWICE", "the call lists of coroutines are mixed here, look at the annotated build"
        return "REAL", ""

    def alarms(self) -> None:
        groups: dict[tuple[str, ...], list[tuple[str, Alarm]]] = collections.defaultdict(list)
        harmless: collections.Counter[str] = collections.Counter()
        for name, log in self.logs.items():
            harmless.update(log.harmless)
            for alarm in log.alarms:
                groups[alarm.key].append((name, alarm))
            for line in dict.fromkeys(log.broken):
                self.wrong(f"the guard broke in {name}: {line}", "the guard is broken", useless=True)

        count: collections.Counter[str] = collections.Counter()
        order = {"REAL": 0, "LOOK TWICE": 1, "OLD CODE": 2}
        judged = [(*self.judge(found[0][1]), found) for found in groups.values()]
        for number, (verdict, reason, found) in enumerate(sorted(judged, key=lambda j: order[j[0]]), 1):
            count[verdict] += 1
            alarm = found[0][1]
            tests = list(dict.fromkeys(name for name, _ in found))
            title = f"{alarm}, {many(len(found))}, in {', '.join(tests[:4])}{' and more' if len(tests) > 4 else ''}"
            line = f"alarm {number}, {verdict}: {title}{f': {reason}' if reason else ''}"
            if verdict == "REAL":
                self.wrong(line, f"alarm {number}")
            else:
                self.say(line)
            self.details += [f"=== alarm {number}, {verdict}: {title}", *alarm.text[:80], ""]

        self.say(
            f"alarms: {count['REAL']} real, {count['LOOK TWICE']} to look at twice, {count['OLD CODE']} in old code"
        )
        for text, times in harmless.most_common():
            self.say(f"harmless line, {many(times)}: {text}")

    def run(self) -> int:
        args = self.args
        self.say(f"this is guard={args.guard}, stacks={args.fibers}, code={args.code}")
        for folder in args.results:
            if not folder.is_dir():
                self.wrong(
                    f"{folder.name}: no results, it could not be built",
                    f"{folder.name} is missing",
                    useless=True,
                )
                continue
            if list(folder.glob("guard-*.status")):
                self.guard(folder)
            if list(folder.glob("unit-*.status")):
                self.unit(folder)
            if (folder / "chosen.txt").exists():
                self.functional(folder)
        self.alarms()
        args.details.write_text("\n".join(self.details) + "\n")

        if self.doubt:
            self.say("the guard also gave a false alarm for correct code, so check the alarms by hand")
        bad = list(dict.fromkeys(self.bad))
        found = f"look at: {'; '.join(bad)}" if bad else "nothing wrong was found"
        if args.code == "before":
            self.say(f"VERDICT: only to compare, this is the code before the change; {found}")
            return 1 if self.useless else 0
        self.say(f"VERDICT: {found}")
        return 1 if bad else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--guard", choices=["asan", "tsan"], required=True)
    parser.add_argument("--fibers", choices=["production", "annotated"], required=True)
    parser.add_argument("--code", choices=["branch", "before"], default="branch")
    parser.add_argument("--changed", type=Path, required=True, help="output of `git diff --name-status`")
    parser.add_argument("--details", type=Path, required=True, help="write the full text of the alarms here")
    parser.add_argument("results", type=Path, nargs="+", help="the results of `nix build`")
    return Report(parser.parse_args()).run()


if __name__ == "__main__":
    sys.exit(main())
