#!/usr/bin/env python3
"""What the netcode makes of a line for those who play on it: whether their hits count, whether
the others are where they are shown, how late it all is, how long it takes to mend. Three on
three in the netlab, played by bots, on five lines, all with one gun and then all with another
(tests/benchmark/quality_test.odin).

  scripts/netlab-quality.py --keep     before a change: play, and keep what came of it
  scripts/netlab-quality.py            after it: play, and say what changed since
  scripts/netlab-quality.py --times 3  three times the matches, for a smaller change or a rarer fault
  scripts/netlab-quality.py --gun m79 --line jitter
                                       that gun and line alone

A run of the same code is the same to the digit. But a change to the netcode changes what the
bots see, so what they do, and each match becomes another: single ones can't be held against
each other. So every gun is played on every line many times over, and a difference counts as a
change only if shuffling the matches between before and after next to never makes one as large.

build/netlab/quality/report.txt has what was said, results.json the numbers.
"""
import argparse
import concurrent.futures
import json
import os
import random
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN = ROOT / "build/netlab/quality"
KEPT = ROOT / "build/netlab/quality-before"
TICK_MS = 1000 / 60

LINES = {
    "clean": "a ping of 33 ms, nothing wrong with it",
    "far": "a ping of 150 ms",
    "jitter": "150 ms, and packets up to 50 ms later than that",
    "loss": "150 ms, one packet in twenty lost",
    "outage": "150 ms, and one player after another cut off for half a second",
}
GUNS = {
    "steyr": ("a stream of bullets", 8),
    "m79": ("blasts", 16),
    "barrett": ("one shot, that must be right", 16),
    "spas12": ("pellets, many at once", 8),
}  # and how many matches: those that seldom hit get more. Under 8 of one, luck alone
# can't be ruled out (CHANCE)
# The test's name for it, what it is, its unit, what the test's number is times for that, digits.
MEASURES = [
    ("DO MY HITS COUNT?", [
        ("Uncounted", "hits on my screen that never counted", "%", 100, 2),
        ("Back", "  of them, as the server looked back for the target", "%", 100, 2),
        ("Flying", "  of them, as the shot was in flight on the server", "%", 100, 2),
        ("Unseen", "hits that count, but never land on my screen", "%", 100, 2),
        ("Early", "hits I'm told of before they land on my screen", "%", 100, 2),
    ]),
    ("IS WHAT I SEE OF THE SHOTS TRUE?", [
        ("Elsewhere", "others' explosions that aren't where the server's are", "%", 100, 2),
        ("On_Someone", "  of them, on someone as I hear of the shot", "%", 100, 2),
        ("On_Me", "  of them, on me while the server's flies past me", "%", 100, 2),
        ("Double", "shots that explode twice on the server", "%", 100, 2),
        ("Twice", "wounds taken off twice on my screen", "%", 100, 2),
        ("Guns_Twice", "guns let go of that are on my screen twice", "%", 100, 2),
    ]),
    ("ARE THE OTHERS WHERE I SEE THEM?", [
        ("Place", "off from where the server had them that tick", "units", 1, 3),
        ("Far_Out", "time they are over 10 units off", "%", 100, 2),
        ("Apart", "off from where they have themselves right now", "units", 1, 1),
    ]),
    ("DOES IT MOVE SMOOTHLY?", [
        ("Moved", "corrections move each other player, a second", "units", 60, 2),
        ("Moves", "  how many of them, a minute", "", 3600, 1),
        ("Me_Moved", "corrections move me, a second", "units", 60, 2),
        ("Me_Moves", "  how many of them, a minute", "", 3600, 1),
        ("Flag_Moved", "corrections move flags on a screen, a minute", "units", 3600, 1),
        ("Flag_Moves", "  how many of them, a minute", "", 3600, 1),
        ("Item_Moved", "corrections move guns and kits, a minute", "units", 3600, 1),
        ("Item_Moves", "  how many of them, a minute", "", 3600, 1),
        ("Shot_Moved", "corrections move shots in flight, a minute", "units", 3600, 1),
        ("Shot_Moves", "  how many of them, a minute", "", 3600, 1),
        ("Thrown", "times I am thrown about myself, a minute", "", 3600, 2),
    ]),
    ("HOW LATE IS IT?", [
        ("View", "my screen behind the server", "ms", TICK_MS, 0),
        ("Told", "from the trigger till the target hears of it", "ms", TICK_MS, 0),
        ("Covered", "wounds I hear of once behind cover", "%", 100, 1),
    ]),
    ("HOW SOON IS IT RIGHT AGAIN?", [
        ("Mended", "after the line is back", "ms", TICK_MS, 0),
    ]),
    ("DOES IT ALL FIT IN A PACKET?", [
        ("Left_Out", "snapshots with something left out, too big", "%", 100, 2),
    ]),
]
CHANCE = 0.0003  # a change is one that luck makes this seldom: some 250 numbers are looked at
SHUFFLES = 10000

said = []


def say(text=""):
    said.append(text)
    print(text, flush=True)


def build():
    RUN.mkdir(parents=True, exist_ok=True)
    defines = {
        "NETLAB_QUALITY": "true",
        "ODIN_TEST_NAMES": "benchmark_test.quality_ctf",
        "ODIN_TEST_THREADS": "1",
        "ODIN_TEST_TRACK_MEMORY": "false",
        "ODIN_TEST_FANCY": "false",
    }
    program = RUN / "quality-test"
    print("building...", flush=True)
    subprocess.run(
        ["odin", "build", "tests/benchmark", "-build-mode:test", "-o:speed", f"-out:{program}"]
        + [f"-define:{k}={v}" for k, v in defines.items()],
        cwd=ROOT, check=True)
    return program


def play(program, line, gun, seed):
    """A match: each measure's sum and how often it was looked for."""
    done = subprocess.run([str(program)], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          errors="replace", env=os.environ | {"QUALITY_LINE": line, "QUALITY_GUN": gun, "QUALITY_SEED": str(seed)})
    numbers = re.search(r"^quality: line=\S+ gun=\S+ seed=\d+ (.*)", done.stdout, re.M)
    if done.returncode or not numbers:
        raise RuntimeError(f"{done.stdout[-3000:]}\n{line}, {gun}, seed {seed}: the run failed (exit {done.returncode})")
    return {name: [float(of), float(over)] for name, of, over in re.findall(r"(\w+)=([-\d.]+)/(\d+)", numbers[1])}


def ratio(matches):
    over = sum(m[1] for m in matches)
    return sum(m[0] for m in matches) / over if over else None


def mean(guns):
    """Of each gun's number, all weighing the same however often they hit."""
    numbers = [n for n in map(ratio, guns) if n is not None]
    return sum(numbers) / len(numbers) if numbers else None


def give(guns):
    """How far the mean may be off for the matches played being these: two standard errors, each
    match left out in turn."""
    squares = 0
    for matches in guns:
        n = len(matches)
        of, over = sum(m[0] for m in matches), sum(m[1] for m in matches)
        without = [(of - m[0]) / (over - m[1]) for m in matches if over - m[1]]
        if len(without) > 1:
            middle = sum(without) / len(without)
            squares += (n - 1) / n * sum((w - middle) ** 2 for w in without)
    return 2 * squares ** 0.5 / len(guns)


def by_luck(a, b):
    """Whether matches shuffled between the two sides, each gun's among themselves, come as far
    apart as these did more than next to never."""
    real, rng, as_far = abs(mean(a) - mean(b)) * (1 - 1e-9), random.Random(1), 0
    for _ in range(SHUFFLES):
        x, y = [], []
        for mine, theirs in zip(a, b):
            both = mine + theirs
            rng.shuffle(both)
            x.append(both[:len(mine)])
            y.append(both[len(mine):])
        m, n = mean(x), mean(y)
        if m is not None and n is not None and abs(m - n) >= real:
            as_far += 1
            if as_far >= CHANCE * SHUFFLES:
                return True
    return False


def report(now, was):
    first = next(iter(now["lines"].values()))
    guns = list(first)
    say("WHAT THE NETCODE MAKES OF A LINE, for those who play on it\n")
    say(f"Three on three on ctf_Ash, played by bots, all six on the same line with the same gun and no")
    say(f"grenades. Of each gun on each line, matches of {now['seconds']:.0f} s, and the hits in all of them:")
    for gun in guns:
        hits = sum(m["Uncounted"][1] for line in now["lines"].values() for m in line[gun])
        say(f"  {gun:<8} {len(first[gun]):>3}  {hits:>7,.0f} hits  {GUNS[gun][0]}")
    say("Less is better in all of it. ± is how far the mean of the guns may be off by the luck of the matches.")
    same = was and was["lines"] == now["lines"]
    if same:
        say("THE SAME AS BEFORE, to the digit: nothing that the players could see has changed.")
    elif was:
        say("* is a change since the run kept before, beyond what luck makes of it: they are listed at the end.")
    changes = []
    for line, about in LINES.items():
        if line not in now["lines"]:
            continue
        say(f"\n{line.upper()}: {about}")
        say(f"{'':<62}{'mean':>9} {'':<8}" + "".join(f"{gun:>10}" for gun in guns))
        for question, measures in MEASURES:
            rows = []
            for name, label, unit, times, digits in measures:
                show = lambda x: "-" if x is None else f"{x * times:,.{digits}f}"
                of = {gun: [m[name] for m in now["lines"][line][gun]] for gun in guns}
                if mean(of.values()) is None:
                    continue
                cells = []
                for column, some in [("all guns", guns)] + ([(g, [g]) for g in guns] if len(guns) > 1 else []):
                    here = [of[g] for g in some]
                    value, mark = mean(here), ""
                    if was and not same and value is not None:
                        before = [[m[name] for m in was["lines"][line][g]] for g in some]
                        old = mean(before)
                        if old is not None and old != value and not by_luck(here, before):
                            mark = "*"
                            changes.append((value > old, line, label, column, f"{show(old)} -> {show(value)} {unit}".rstrip()))
                    cells.append(mark + show(value))
                unit = f", {unit}" if unit else ""
                rows.append(f"    {label + unit:<58}{cells[0]:>9} ±{show(give(list(of.values()))):<7}" + "".join(f"{c:>10}" for c in cells[1:]))
            if rows:
                say(f"  {question}")
                for text in rows:
                    say(text)
    if was and not same:
        say("\nWHAT CHANGED")
        for worse, line, label, column, text in sorted(changes, key=lambda c: not c[0]):
            say(f"  {'WORSE' if worse else 'BETTER':<7}{line:<7} {column:<9} {label}: {text}")
        if not changes:
            say("  Nothing beyond what luck makes of it.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--keep", action="store_true", help='keep what comes of it as the "before" of the next')
    parser.add_argument("--times", type=int, default=1, help="as many matches as usual times this")
    parser.add_argument("--first-seed", type=int, default=1, help="others than the usual ones, to see what luck does")
    parser.add_argument("--line", choices=LINES, action="append", help="only this one (may be given again)")
    parser.add_argument("--gun", choices=GUNS, action="append", help="only this one (may be given again)")
    args = parser.parse_args()
    if args.times < 1:
        parser.error("--times is 1 at least")
    kept = KEPT / "results.json"
    was = json.loads(kept.read_text()) if kept.exists() and not args.keep else None
    for line in args.line or LINES if was else ():
        for gun in args.gun or GUNS:
            matches = was["lines"].get(line, {}).get(gun)
            if not matches:
                sys.exit(f"the run before didn't play the {gun} on the {line} line: --keep another")
            if any(name not in matches[0] for _, measures in MEASURES for name, *_ in measures):
                sys.exit("the run before didn't measure all that is measured now: --keep another")
    program = build()
    lines, guns = args.line or list(LINES), args.gun or list(GUNS)
    seeds = {gun: range(args.first_seed, args.first_seed + GUNS[gun][1] * args.times) for gun in guns}
    print(f"playing {len(lines) * sum(map(len, seeds.values()))} matches...", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 2) * 3 // 4)) as pool:
        matches = {line: {gun: [pool.submit(play, program, line, gun, seed) for seed in seeds[gun]] for gun in guns} for line in lines}
        try:
            results = {line: {gun: [m.result() for m in of] for gun, of in each.items()} for line, each in matches.items()}
        except RuntimeError as failed:
            pool.shutdown(cancel_futures=True)
            sys.exit(str(failed))
    now = {"seconds": results[lines[0]][guns[0]][0]["View"][1] / 6 / 60, "lines": results}
    if was and was["seconds"] != now["seconds"]:
        sys.exit("the run before was of matches of another length: not compared")
    print()
    report(now, was)
    (RUN / "results.json").write_text(json.dumps(now))
    (RUN / "report.txt").write_text("\n".join(said) + "\n")
    print(f"\nthis report: {(RUN / 'report.txt').relative_to(ROOT)}")
    if args.keep:
        KEPT.mkdir(parents=True, exist_ok=True)
        for name in ("results.json", "report.txt"):
            shutil.copy2(RUN / name, KEPT)
        print(f"kept in {KEPT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
