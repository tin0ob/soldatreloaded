# Netcode benchmarks

The real server and real clients, on a made-up network. Three on three with bots, but for payload: that
is one on one, by script. All are off in an ordinary test run and in the CI.

| Benchmark | The question | Run it with | Takes |
|---|---|---|---|
| payload | How many bytes are sent? | `odin test tests/benchmark -define:NETLAB_PAYLOAD=true` | seconds |
| cpu_cost | How much work is a tick? (instructions) | `scripts/netlab-callgrind.py` | 1 min |
| time | How long does a tick take here? (µs) | `scripts/netlab-time.py` | 1 min |
| quality | What is it like to play on? | `scripts/netlab-quality.py` | 1-2 min |

Run them from the repository's root. cpu_cost needs valgrind (`dnf` or `apt install valgrind`),
time needs Linux.

## Comparing a change

```bash
scripts/netlab-quality.py --keep   # 1. BEFORE you touch the code
                                   # 2. make the change
scripts/netlab-quality.py          # 3. says what changed
```

The same goes for the other two scripts. Each leaves a `report.txt` in its folder in `build/netlab`.
payload keeps nothing: it compares with `EXPECTED_PAYLOADS`, and cpu_cost with `EXPECTED_CPU_COST`
too. When they fail and you know why, paste in the numbers they print.

## Don't shoot yourself in the foot

- **Keep the "before" first.** `--keep` after the change compares the change with itself. It also
  overwrites what was kept, and each worktree has its own.
- **Use the scripts.** Plain `odin test` builds without `-o:speed`: ticks come out some ten times slower.
- **"ANOTHER MATCH" means don't compare the costs.** The bots saw something else, so they fought
  another fight. Showing everything one tick later "saved" 10% of the server's time that way.
- **payload doesn't warn of that.** If its number moved and you didn't change what is sent, look at the
  shots, wounds and deaths it prints. cpu_cost, on its own match, does warn.
- **Run one at a time,** time above all, with the browser and the IDE closed if you can. Load doesn't
  change the numbers of the other three.
- **Don't compare numbers from two machines** or two versions of Odin. Run both sides on yours.
- **Don't update the expected numbers just to get a pass.** Find out why they moved first.

## Reading the results

- **Look at quality first.** Fewer bytes or a quicker tick are no gain if hits stop counting.
- **payload:** the server's number is for both players together, the player's is for one.
- **`A SNAPSHOT DIDN'T FIT IN A PACKET`:** payload, cpu_cost and time fail on it. The server left things
  out to make it fit, so the numbers look better than they are. payload has only two players to keep
  well clear of it. quality doesn't fail, but tells how often it happens: on a bad line it does today.
- **cpu_cost:** a handful of instructions more, in `net_stamped` or `reflect::`, with the same match, is
  noise: adding any test or type to the program can do it. What it can't see is slow memory: that is
  what time is for.
- **time:** go by the verdict, not the percentage. `can't tell` is no difference, even at +1%. For a
  change under 2-3% use `--builds 8`, or go by cpu_cost. `99th` and `worst` are the ticks that stutter.
- **quality:** less is better everywhere. Go by `WHAT CHANGED` at the end, and by the `±`: a difference
  within it is luck.
  - `THE SAME AS BEFORE, to the digit`: players can't have noticed anything.
  - Read the guns apart: the mean hides what hits only one of them.
  - Each known fault has its own line: which scene shows it is at `Measure` in `quality_test.odin`. Explosions
    are the m79's alone. `wounds taken off twice` is some 95% on the clean line: that is how it is today.
  - `corrections move ...` is the thing itself being moved by the server's word. The game eases the picture of
    a soldier over, so players see less of it. My own soldier is never moved today, but for a pause.
  - Uncounted hits are rare. For a small change in them, use `--times 3`, with `--gun` and `--line` to
    keep it short.
  - Smoother often means later. When corrections get better, check `my screen behind the server`.
  - `from the trigger till the target hears of it` is the least sure of them: don't go by it alone.
- **None of them know how it feels.** They are bots, and ENet's own throttle and timeouts aren't in it.
  Play on a bad line before merging: `scripts/netplay.sh`.
