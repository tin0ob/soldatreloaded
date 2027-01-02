#!/usr/bin/env python3
"""What a tick of capture the flag costs the server and a client, in instructions: a short
three on three in the netlab (tests/benchmark/cpu_cost_test.odin), run under valgrind's callgrind.
Needs valgrind, which nothing else here does. Takes a minute or two.

  scripts/netlab-callgrind.py --keep     before a change: run, and keep it as the "before"
  scripts/netlab-callgrind.py            after it: run, and say what changed since
  scripts/netlab-callgrind.py --before ../main/build/netlab/cpu-cost-before
                                         against one kept in another worktree
  scripts/netlab-callgrind.py --report   say again what the last run came to, without running

It fails when a tick's cost isn't EXPECTED_CPU_COST, in the test, to the instruction.

The runs are build/netlab/cpu-cost and build/netlab/cpu-cost-before: report.txt in each is what was
said of it, and callgrind.out opens in KCachegrind. Compare only runs of the same machine, Odin
and flags. The counts are of instructions, not time: they don't see the cache, and don't swing
with the machine's load.
"""
import argparse
import re
import shutil
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN = ROOT / "build/netlab/cpu-cost"
KEPT = ROOT / "build/netlab/cpu-cost-before"
TEST = ROOT / "tests/benchmark/cpu_cost_test.odin"
TOP = 20


def run():
    valgrind = shutil.which("valgrind")
    if not valgrind:
        sys.exit("valgrind isn't installed: it is needed for this script alone (dnf or apt install valgrind)")
    RUN.mkdir(parents=True, exist_ok=True)
    for old in ("callgrind.out", "workload.txt"):
        (RUN / old).unlink(missing_ok=True)
    program = RUN / "cpu-cost-test"
    print("building...", flush=True)
    defines = {
        "NETLAB_CPU_COST": "true",
        "ODIN_TEST_NAMES": "benchmark_test.cpu_cost_ctf",
        "ODIN_TEST_THREADS": "1",
        "ODIN_TEST_TRACK_MEMORY": "false",  # its bookkeeping would be counted
        "ODIN_TEST_FANCY": "false",
        "ODIN_TEST_RANDOM_SEED": "1",
    }
    subprocess.run(
        ["odin", "build", "tests/benchmark", "-build-mode:test", "-o:speed", "-debug", f"-out:{program}"]
        + [f"-define:{k}={v}" for k, v in defines.items()],
        cwd=ROOT, check=True)
    print("playing it under callgrind...", flush=True)
    # collecting and instrumentation are switched on by the test itself, about what it measures
    done = subprocess.run(
        [valgrind, "--tool=callgrind", "--instr-atstart=no", "--collect-atstart=no",
         f"--callgrind-out-file={RUN / 'callgrind.out'}", str(program)],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    said = re.search(r"cpu_cost_ctf: (.*)", done.stdout)
    if done.returncode or not said:
        sys.exit(f"{done.stdout}\nthe run failed (exit {done.returncode})")
    (RUN / "workload.txt").write_text(said[1] + "\n")


# The steps of a side's tick, by what server_pump and client_tick call; what is in none of them
# is told as the rest. A name matches a function's end.
SERVER_STEPS = [
    ("write and send every player's snapshot", ("::msg_snapshot_body", "::wire_write", "::net_bits", "::protocol_send_raw")),
    ("play the game's tick", ("::game_tick",)),
    ("hear what the clients sent: moves, shots", ("::line_poll",)),
    ("clear and copy memory", ("__mem",)),
]
CLIENT_STEPS = [
    ("read the server's snapshot", ("::heard", "::net_poll")),
    ("play the game's tick", ("::game_tick",)),
    ("put the snapshot's soldiers and things into its world", ("::line_begin_tick",)),
    ("write and send its own soldier and shots", ("::line_tick",)),
]
# The kinds of work, by how a function's name begins; the first that fits.
KINDS = [
    ("NETWORK: turning the world into packets and back", ("network::",)),
    ("GAME: the rules: soldiers, bullets, things", ("game::",)),
    ("GEOMETRY: maths and the map's shapes, mostly for what bullets and soldiers meet", ("utils::", "resources::", "math::", "linalg::")),
    ("MEMORY: clearing, copying, comparing and handing it out", ("__mem", "mem::", "runtime::")),
    ("THE PROGRAMS: the server's and the client's own code around the game", ("server::", "online::", "bots::")),
    ("THE TEST: the lab and its made-up network, no part of the real game", ("benchmark_test::", "netlab_test::", "nettrace::")),
    ("OTHER", ("",)),
]
# What a function is for. One without a note here is shown by its name alone.
NOTES = {
    "network::net_bits": "writes or reads one number of a few bits: all else on the wire goes through it",
    "network::fields_serialize": "goes over a struct's fields, for those that changed since the last packet heard",
    "network::net_signed": "a number that may be negative",
    "network::net_vec2": "a position or a speed",
    "network::net_stamped": "one shot, wound, death or other event",
    "network::fields_copy": "copies the fields that travel from one soldier or thing to another",
    "network::msg_snapshot_body": "a whole snapshot: the round, every soldier and thing",
    "network::msg_client_state_body": "a client's word of its own soldier",
    "network::client_stream_hear": "a client takes in a snapshot",
    "game::world_step": "the tick's outer loop over all there is, bullets' flight with it",
    "game::bullet_update": "one bullet's tick",
    "game::[bullet_collision.odin]::body_collide": "whether a bullet met a soldier",
    "game::[bullet_collision.odin]::map_collide": "whether a bullet met the map",
    "game::[soldier_collision.odin]::check_map_collision": "a soldier against the map",
    "game::soldier_pose": "where a soldier's joints are, for hits",
    "game::soldier_update": "one soldier's tick: moving, animating, shooting",
    "game::soldier_control": "what a soldier's keys do",
    "game::thing_update": "one flag's, kit's or dropped gun's tick",
    "game::heard_apply": "events that came over the wire, done in the world",
    "utils::line_circle_collision": "whether a line meets a circle: a bullet's path and a joint",
    "resources::polygons_near": "the map's polygons near a place",
    "resources::ray_cast": "whether the map is in the way between two places",
    "math::modf_f32": "a number's whole part and the rest",
    "__memset_avx2_unaligned_erms": "sets memory to zero",
    "__memcpy_avx_unaligned_erms": "copies memory",
    "mem::compare": "whether two pieces of memory are the same",
    "mem::rb_alloc_bytes_non_zeroed": "hands out memory, the test runner's way",
    "online::line_begin_tick": "a client's world set to the snapshot on show",
    "server::server_pump": "the server's tick around everything else",
    "netlab_test::client_tick": "a client's tick around everything else",
}


class Run:
    """A run read back: the match played, each function's own instructions, and each call's
    by who called whom, with all it led to."""

    def __init__(self, folder):
        try:
            self.workload = dict(pair.split("=") for pair in (folder / "workload.txt").read_text().split())
            profile = open(folder / "callgrind.out", errors="replace")
        except FileNotFoundError as missing:
            sys.exit(f"no run there: {missing.filename}")
        self.ticks, self.clients = int(self.workload["ticks"]), int(self.workload["clients"])
        self.own, self.calls = defaultdict(int), defaultdict(int)
        names = {}

        def name(text):  # "(id) name" the first time, "(id)" after
            number, _, said = text.partition(" ")
            if said:
                names[number] = re.sub(r"'\d+$", "", said)  # a recursion's depth
            return names[number]

        current = callee = called = None
        with profile:
            for line in profile:
                line = line.rstrip("\n")
                if line.startswith("fn="):
                    current = name(line[3:])
                elif line.startswith("cfn="):
                    callee = name(line[4:])
                elif line.startswith("calls="):
                    called = callee  # the next line is the call's cost
                elif line[:1] in "0123456789+-*" and line:
                    fields = line.split()
                    cost = int(fields[1]) if len(fields) > 1 else 0
                    if called is None:
                        self.own[current] += cost
                    else:
                        self.calls[current, called] += cost
                        called = None
        self.server = self.into("cpu_cost_server")
        self.client = self.into("cpu_cost_clients")
        if not self.server or not self.client:
            sys.exit(f"{folder / 'callgrind.out'} has no cost of the server's or the clients'")

    def into(self, end):
        return sum(cost for (_, callee), cost in self.calls.items() if callee.endswith(end))

    def steps(self, caller, steps, total):
        """The instructions of each step `caller` takes, and of the rest of `total`."""
        costs = [0] * len(steps)
        for (by, callee), cost in self.calls.items():
            if not by.endswith(caller):
                continue
            for i, (_, ends) in enumerate(steps):
                if any(callee.startswith(e) if e == "__mem" else callee.endswith(e) for e in ends):
                    costs[i] += cost
                    break
        return costs + [total - sum(costs)]


said = []


def say(text=""):
    said.append(text)
    print(text)


def row(label, now, before, whole, indent=""):
    """Instructions a tick, their share of `whole`, and what changed if there is a before."""
    line = f"{now:>11,.0f}  {now / whole * 100:>5.1f}%"
    if before is not None:
        change = "=" if round(now) == round(before) else f"{now - before:+,.0f}"
        percent = "" if change == "=" else f"{(now / before - 1) * 100:+.2f}%" if before else "new"
        line += f"  {change:>11}  {percent:>8}"
    say(f"{line}  {indent}{label}")


def noted(function):
    note = NOTES.get(function)
    return f"{function}  - {note}" if note else function


def kind_of(function):
    return next(i for i, (_, starts) in enumerate(KINDS) if function.startswith(starts))


def expected():
    """EXPECTED_CPU_COST, as the test has it written."""
    written = re.search(r"^EXPECTED_CPU_COST :: Cpu_Cost\s*\{(.*?)\}", TEST.read_text(), re.M | re.S)
    fields = re.sub(r"//.*", "", written[1]) if written else ""
    cost = {k: int(v, 0) for k, v in re.findall(r"(\w+)\s*=\s*(\w+)", fields)}
    if cost.keys() != {"server", "client", "game"}:
        sys.exit(f"can't read EXPECTED_CPU_COST in {TEST.relative_to(ROOT)}")
    return cost


def against_expected(now, cost):
    """Says how the run stands to EXPECTED_CPU_COST; whether it is as expected."""
    server, client = round(now.server / now.ticks), round(now.client / now.ticks / now.clients)
    game = int(now.workload["game"], 16)
    say("\nAGAINST EXPECTED_CPU_COST, instructions a tick")
    good = True
    for label, is_, was in (("the server, for all of them", server, cost["server"]), ("one client, on average", client, cost["client"])):
        good = good and is_ == was
        change = "as it was" if is_ == was else f"{was:,} -> {is_:,} ({is_ - was:+,}, {(is_ / was - 1) * 100:+.2f}%)"
        say(f"  {'ok     ' if is_ == was else 'CHANGED'}  {label:<28} {change}")
    if game != cost["game"]:
        say("  ANOTHER MATCH than the expected was counted in: part of any change is the work's, not the code's")
    if good:
        return True
    say(f"""
  This is here to give you a rough idea how much you've affected what a tick costs.
  The bots play exactly the same game every time, and the instructions are counted.
  Feel free to update EXPECTED_CPU_COST in {TEST.relative_to(ROOT)} if you know why
  it changed and you think it's alright. Another CPU or Odin counts otherwise too.

  EXPECTED_CPU_COST :: Cpu_Cost{{
  	server = {server:_},
  	client = {client:_},
  	game   = 0x{game:016x},
  }}""")
    return False


def report(now, was, cost):
    head = "      a tick   share" + ("       change            " if was else "")
    say("WHAT A TICK OF CAPTURE THE FLAG COSTS")
    say("""
The numbers are instructions the processor ran for one tick of the game (there are 60 a second),
the mean over the match. Fewer is better. They are not time, but time mostly follows them.
Drawing, sound, the bots' thinking and the real network library are not in them.""")
    if was:
        say("The change is since the run kept before: + is dearer, - is cheaper, = is the same.")
    say("\nTHE MATCH")
    say("  now:    " + ", ".join(f"{k} {v}" for k, v in now.workload.items() if k != "game"))
    if was:
        if was.workload["game"] == now.workload["game"]:
            say("  before: the same, move for move: what differs is the code's cost alone")
        else:
            say("  before: " + ", ".join(f"{k} {v}" for k, v in was.workload.items() if k != "game"))
            say("  ANOTHER MATCH: the game played out otherwise, so part of any change is the work's, not the code's")

    good = against_expected(now, cost)

    sides = [
        (f"1. THE SERVER'S TICK, for its {now.clients} players: step by step, each with all it calls",
         "server_pump", SERVER_STEPS, lambda r: r.server, 1),
        ("2. ONE CLIENT'S TICK, the mean of them: step by step, each with all it calls",
         "client_tick", CLIENT_STEPS, lambda r: r.client, now.clients),
    ]
    for title, caller, steps, total, among in sides:
        say(f"\n{title}\n{head}")
        whole = total(now) / now.ticks / among
        row("ALL OF IT", whole, was and total(was) / was.ticks / among, whole)
        before = was and was.steps(caller, steps, total(was))
        for i, cost in enumerate(now.steps(caller, steps, total(now))):
            label = steps[i][0] if i < len(steps) else "the rest"
            row(label, cost / now.ticks / among, was and before[i] / was.ticks / among, whole, "  ")

    whole = sum(now.own.values()) / now.ticks
    say(f"""
3. BY KIND OF WORK: the server and all {now.clients} clients together
   Each function without what it calls, so nothing is in it twice and it adds up to all of it.
{head}""")
    row("ALL OF IT", whole, was and sum(was.own.values()) / was.ticks, whole)
    everyone = now.own.keys() | (was.own.keys() if was else set())
    for i, (title, _) in enumerate(KINDS):
        group = sorted((f for f in everyone if kind_of(f) == i), key=lambda f: (-now.own.get(f, 0), f))
        cost = lambda run, functions: sum(run.own.get(f, 0) for f in functions) / run.ticks
        if not group or cost(now, group) + (cost(was, group) if was else 0) < 1:
            continue
        say()
        row(title, cost(now, group), was and cost(was, group), whole)
        shown = [f for f in group if now.own.get(f, 0) / now.ticks > whole / 500]  # a fifth of a percent
        for f in shown:
            row(noted(f), cost(now, [f]), was and cost(was, [f]), whole, "  ")
        if rest := group[len(shown):]:
            row(f"{len(rest)} smaller", cost(now, rest), was and cost(was, rest), whole, "  ")

    if was:
        def change(f):
            return now.own.get(f, 0) - was.own.get(f, 0)
        changed = [f for f in sorted(everyone, key=lambda f: (-abs(change(f)), f)) if change(f)][:TOP]
        say("\n4. THE FUNCTIONS THAT CHANGED MOST, each without what it calls")
        if changed:
            say(head)
        else:
            say("   none did")
        for f in changed:
            row(noted(f), now.own.get(f, 0) / now.ticks, was.own.get(f, 0) / was.ticks, whole)
    return good


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--keep", action="store_true", help='keep this run as the "before" of the next')
    parser.add_argument("--before", type=Path, help="the kept run to compare with")
    parser.add_argument("--report", action="store_true", help="say again what the last run came to, without running")
    args = parser.parse_args()
    cost = expected()
    before_at = (args.before or KEPT).resolve()
    was = Run(before_at) if args.before or before_at.exists() else None  # say now, not after the run, if it isn't there
    if not args.report:
        run()
    now = Run(RUN)
    if was and (was.ticks, was.clients) != (now.ticks, now.clients):
        sys.exit("the one before was of another length or number of clients: not compared")
    good = report(now, was, cost)
    (RUN / "report.txt").write_text("\n".join(said) + "\n")
    print(f"\nthis report: {(RUN / 'report.txt').relative_to(ROOT)}")
    if args.keep:
        shutil.rmtree(KEPT, ignore_errors=True)
        KEPT.mkdir(parents=True)
        for kept in ("callgrind.out", "workload.txt", "report.txt"):
            shutil.copy2(RUN / kept, KEPT)
        print(f"kept in {KEPT.relative_to(ROOT)}")
    if not good:
        sys.exit("\nFAILED: a tick's cost isn't EXPECTED_CPU_COST, see AGAINST EXPECTED_CPU_COST above")


if __name__ == "__main__":
    main()
