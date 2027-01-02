#!/usr/bin/env python3
"""How long a tick of capture the flag takes the server and a client on this machine: the match
of scripts/netlab-callgrind.py, by the clock (tests/benchmark/time_test.odin). Needs Linux.

  scripts/netlab-time.py --keep      before a change: time it, and keep its builds as the "before"
  scripts/netlab-time.py             after it: both, taking turns, and what changed
  scripts/netlab-time.py --builds 8  more of them, for a smaller change

The match is the same every time, so a tick is the same work in every run, and its quickest
time is the nearest to what the work itself takes: what else the machine did only adds to it.
Each run is a program started anew, all on one core, the fastest there is.

Odin lays the same code out otherwise in every build, and that alone makes a tick a few percent
quicker or slower. So each side is built several times over, and a change is only called one when
every build of the one side is slower than every build of the other.

Close what you can: the busier the machine, the less is seen. build/netlab/time/report.txt has
what was said.
"""
import argparse
import concurrent.futures
import os
import re
import shutil
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN = ROOT / "build/netlab/time"
KEPT = ROOT / "build/netlab/time-before"
TICK_US = 1e6 / 60

said = []


def us(time):
    return f"{time:.1f} µs"


def say(text=""):
    said.append(text)
    print(text, flush=True)


def build(count):
    """The same program, built `count` times."""
    shutil.rmtree(RUN, ignore_errors=True)
    RUN.mkdir(parents=True)
    defines = {
        "NETLAB_TIME": "true",
        "ODIN_TEST_NAMES": "benchmark_test.time_ctf",
        "ODIN_TEST_THREADS": "1",
        "ODIN_TEST_TRACK_MEMORY": "false",
        "ODIN_TEST_FANCY": "false",
        "ODIN_TEST_RANDOM_SEED": "1",
    }

    def one(i):
        subprocess.run(
            ["odin", "build", "tests/benchmark", "-build-mode:test", "-o:speed", f"-out:{RUN / f'time-test-{i}'}"]
            + [f"-define:{k}={v}" for k, v in defines.items()],
            cwd=ROOT, check=True)
        return RUN / f"time-test-{i}"

    print(f"building it {count} times...", flush=True)
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        return list(pool.map(one, range(count)))


def number(path):
    try:
        return int(Path(path).read_text())
    except (OSError, ValueError):
        return 0


def fast_core():
    """Of the fastest cores, the last: the first ones get the most of the system's own work."""
    allowed = os.sched_getaffinity(0)
    speed = {c: number(f"/sys/devices/system/cpu/cpu{c}/cpufreq/cpuinfo_max_freq") for c in allowed}
    siblings = {c: Path(f"/sys/devices/system/cpu/cpu{c}/topology/thread_siblings_list") for c in allowed}
    first = [c for c in allowed if not siblings[c].exists() or int(re.match(r"\d+", siblings[c].read_text())[0]) == c]
    return max(first or allowed, key=lambda c: (speed[c], c)), speed


def play(program, core):
    """A run: the match's line, and each tick's times in microseconds, the server's first."""
    done = subprocess.run([str(program)], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace", preexec_fn=lambda: os.sched_setaffinity(0, {core}))
    match = re.search(r"time_ctf: (.*)", done.stdout)
    if done.returncode or not match:
        sys.exit(f"{done.stdout[-3000:]}\nthe run failed (exit {done.returncode})")
    ticks = [[int(n) / 1000 for n in line[6:].split()] for line in done.stdout.splitlines() if line.startswith("tick: ")]
    return match[1], ticks


def quickest(runs):
    """Each tick's quickest over the runs: the server's, and every client's."""
    best = [[min(times) for times in zip(*of_tick)] for of_tick in zip(*runs)]
    return [tick[0] for tick in best], [t for tick in best for t in tick[1:]]


class Timed:
    """One side: its builds, each with its runs."""

    def __init__(self, builds):
        matches = {match for runs in builds for match, _ in runs}
        if len(matches) > 1:
            sys.exit("the runs weren't all the same match:\n" + "\n".join(matches))
        self.match = matches.pop()
        self.builds = [quickest([ticks for _, ticks in runs]) for runs in builds]
        runs = [ticks for of in builds for _, ticks in of]
        self.usual = (statistics.median(statistics.fmean(t[0] for t in run) for run in runs),
                      statistics.median(statistics.fmean(x for t in run for x in t[1:]) for run in runs))

    def means(self, who):  # 0 the server, 1 the clients; a build each
        return [statistics.fmean(build[who]) for build in self.builds]

    def spread(self, who):  # the mean of the builds'
        return [statistics.fmean(of) for of in zip(*(spread(build[who]) for build in self.builds))]


def spread(times):
    times = sorted(times)
    at = lambda share: times[min(len(times) - 1, int(len(times) * share))]
    return statistics.fmean(times), at(0.5), at(0.99), times[-1]


def report(now, was, core, speed, load, runs):
    model = re.search(r"model name\s*: (.*)", Path("/proc/cpuinfo").read_text())
    governor = Path(f"/sys/devices/system/cpu/cpu{core}/cpufreq/scaling_governor")
    sides = [("before", was), ("now", now)] if was else [("", now)]
    say("\nHOW LONG A TICK OF CAPTURE THE FLAG TAKES, in microseconds (µs, millionths of a second): less is better\n")
    say(f"  {model[1] if model else 'an unnamed processor'}, core {core}, up to {speed / 1e6:.1f} GHz"
        + (f", governor {governor.read_text().strip()}" if governor.exists() else ""))
    say(f"  {' and '.join(str(len(r.builds)) for _, r in sides)} builds, {runs} runs of each; the machine's load before them was {load:.1f}")
    say("  " + ", ".join(p.replace("=", " ") for p in now.match.split() if not p.startswith("game=")))
    if was and was.match.split("game=")[1] != now.match.split("game=")[1]:  # not the bytes sent: they may change alone
        say("  ANOTHER MATCH than the one before: part of any change is the work's, not the code's")
    say(f"\n  {'':<26}{'mean':>10}{'median':>11}{'99th':>11}{'worst':>11}{'of a tick':>12}   the builds' means")
    for who, label in enumerate(("the server, for all", "one client")):
        for when, side in sides:
            mean, median, late, worst = side.spread(who)
            means = side.means(who)
            say(f"  {label + (', ' + when if when else ''):<26}{us(mean):>10}{us(median):>11}{us(late):>11}{us(worst):>11}{mean / TICK_US * 100:>11.2f}%   {min(means):.1f} to {us(max(means))}")
    say("""
  Each tick at its quickest of a build's runs, then the mean of the builds. Without drawing,
  sound, the bots' thinking and the real network's calls. 99th: one tick in a hundred takes
  longer. Of a tick: of the 16,667 µs there are at 60 a second.""")
    say(f"  With all that the machine did meanwhile: the server {us(now.usual[0])}, a client {us(now.usual[1])} on average.")
    if was:
        say("\nWHAT CHANGED, of the mean")
        for who, label in enumerate(("the server", "one client")):
            before, after = was.means(who), now.means(who)
            a, b = statistics.fmean(before), statistics.fmean(after)
            verdict = ("slower" if min(after) > max(before) else "faster" if max(after) < min(before)
                       else "can't tell: some builds of each are quicker than some of the other")
            say(f"  {label:<12}{us(a):>10} -> {us(b)}  {(b / a - 1) * 100:+.2f}%  {verdict}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--keep", action="store_true", help='keep these builds as the "before" of the next')
    parser.add_argument("--builds", type=int, default=5, help="of the program as it is now (5)")
    parser.add_argument("--runs", type=int, default=5, help="of each build (5)")
    parser.add_argument("--core", type=int, help="the processor to run on (the fastest)")
    args = parser.parse_args()
    if args.builds < 1 or args.runs < 1:
        parser.error("it takes a build and a run at least")
    sides = [build(args.builds)]
    if not args.keep and (kept := sorted(KEPT.glob("time-test-*"))):
        sides.append(kept)
        if min(len(side) for side in sides) < 4:
            print("fewer than 4 builds of a side: they may fall apart by chance alone")
    core, speeds = fast_core()
    if args.core is not None:
        core = args.core
    load = os.getloadavg()[0]
    programs = [(side, i) for i in range(max(map(len, sides))) for side in range(len(sides)) if i < len(sides[side])]
    print(f"playing it {args.runs * len(programs)} times...", flush=True)
    runs = [[[] for _ in side] for side in sides]
    for turn in range(args.runs):
        for side, i in programs if turn % 2 == 0 else reversed(programs):
            runs[side][i].append(play(sides[side][i], core))
    timed = [Timed(side) for side in runs]
    report(timed[0], timed[1] if len(timed) > 1 else None, core, speeds.get(core, 0), load, args.runs)
    (RUN / "report.txt").write_text("\n".join(said).lstrip("\n") + "\n")
    print(f"\nthis report: {(RUN / 'report.txt').relative_to(ROOT)}")
    if args.keep:
        shutil.rmtree(KEPT, ignore_errors=True)
        KEPT.mkdir(parents=True)
        for program in sides[0]:
            shutil.copy2(program, KEPT)
        print(f"kept in {KEPT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
