# The neural bots

Bots that play capture the flag by a small neural network, learned by playing itself. They are
the other players of the netplay (apps/netplay) and the netlab's matches (tests/netlab): the game
itself has the original bots alone. `neural` in `bots.Settings` puts them in those bots' places.

They play only on maps with both flags. Elsewhere, or when `assets/data/bots/neural.net`
can't be read, the original bots play as ever.

The difficulty is the original bots': at the hardest (10) the network plays as well as it
can, and towards the easiest (300) its aim wanders more and more (`SWAY`, core/bots/neural.odin).

## What they know

They are held to what a player could know and do (core/neural/mind.odin):

- They see an enemy only within a screen's reach and with nothing in between, and remember
  where they last saw the rest for ten seconds.
- They know the map and the ways through it, where the enemy's flag is, their team mates,
  the shots coming at them and the grenades about. Their own flag, once taken, they know of
  only in sight; after four seconds without they take it to be at the enemy's base.
- They choose every 5 ticks (12 times a second), and what they choose reaches the keys 5 ticks
  later: they act on what was 80 to 170 ms ago.
- They press the keys a player has. Their aim is given a led shot to begin from, and they
  choose how far off it to point.

One bot takes about 15 to 60 µs of a tick, the most at the hardest.

## Looking before leaping

At difficulty 100 and harder the bots also try their next moves in their heads
(core/neural/look.odin). With no enemy in sight, and on the way to a flag or home with one,
a bot runs through the next 1.2 seconds in 12 ways, one of them that of a small network that
learned by racing (`assets/data/bots/racer.net`), and sets off on the best. It tries out its
own body alone against the map, in a world of its own: the game's is only read.

At 50 and harder they dodge the same way: with shots in sight that would hit, they look for
a move of the legs that has fewer do so. Their hands are no quicker for it.

## How they are trained

`apps/botgym` is the game without a screen, hundreds of matches at once, as a library for
Python. It wants Python with numpy and PyTorch.

```bash
odin build apps/botgym -build-mode:shared -o:speed -no-bounds-check -vet -out:build/botgym.so
python apps/botgym/teach.py --out runs/taught --maps ctf_Ash,ctf_Laos      # the first steps, copied from a simple rule
python apps/botgym/train.py --load runs/taught/last.pt --out runs/first --maps ctf_Ash,ctf_Laos --minutes 60
python apps/botgym/exam.py runs/first/last.pt --maps ctf_Steel --difficulty -10   # against the original bots
python apps/botgym/exam.py runs/first/last.pt --rival runs/older/last.pt --maps ctf_Steel
python apps/botgym/dash.py runs/first/last.pt --maps ctf_Steel             # how fast it gets about
python apps/botgym/exam.py runs/first/last.pt --rival runs/first/last.pt --maps ctf_Steel --look assets/data/bots/racer.net --dodge   # with looking ahead, against without
python apps/botgym/export.py runs/first/last.pt assets/data/bots/neural.net
```

A negative difficulty gives the original bots their aimbot too. Build the library again
after any change to `core/`: training and the game share the bots' senses and keys, so a
change to those (`SENSES`, `HEAD_SIZES`) makes the older networks unreadable.

What was found on the way:

- **Judge a network by matches on maps it did not train on**, against the best so far. The
  training's own numbers went on looking well while the network got worse.
- **Most of the strength comes in the first hour.** From there, more hours, a wider network,
  averaged networks and other rewards came out level or worse.
- **Rewards are taken at their word.** Paid extra for grenades, the bots traded grenades
  and stopped bringing flags home.
- **From nothing it does not learn to aim**, hence `teach.py`.
- **Racing teaches moving**: a share of the games (`--race`) are races with no enemies.
- **The network alone runs at most at about 190 units of the way a second**, however it was
  taught: by racing, by copying faster runs, or by being told what every move would bring.
  Looking ahead does 210 to 230 on the same maps, and won 136 matches to 89 against the same
  bots without. The speed a move leaves the bot with, and its fuel, must be counted too.
- **Dodging** by looking ahead has 42 to 45% of the aimbots' shots hit instead of 51%.
- **Fixed key rhythms** fast on flat ground are slower than the network on real maps.
