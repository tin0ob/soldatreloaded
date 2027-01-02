# What the netcode looks like, scene by scene

Each picture here is a simplified view of one netcode test: a short scene between two players,
John (red) and Kate (blue), on a bad connection. They are kept in git so that a change to the
netcode shows what it did to each scene, in pictures, next to the code that did it.

## Reading one

- A column is a moment, with its time and what happened then.
- A row is a side: John's screen, the server, and Kate's screen. Where the rows of a column differ,
  the players don't see the same game.
- The lines at the bottom are what was measured: green is good, red is bad, white is only a fact.
- The last of them are counters, one for each known fault, and what corrections moved:

| Counter | What it counts | Scene |
|---|---|---|
| uncounted, as the server looked back | hits on the shooter's screen that the server never counted: it heard of the shot later, and looked back for where the target was | `bug_04` |
| uncounted, as it flew on the server | the same, but the server had the shot in flight by then | `bug_05` |
| early | hits the shooter was told of before they landed on their screen | `bug_06` |
| unseen | hits the server counted that never landed on the shooter's screen | `bug_07` |
| explosions that aren't where the server's are, on someone | someone else's shot hits a body on my screen as I hear of it, and hits nobody there on the server | `bug_01` |
| explosions that aren't where the server's are, on oneself later | a round in flight on my screen hits me there, and passes me on the server | `bug_09` |
| shots that explode twice | on the server | `bug_03` |
| wounds taken off twice | a screen has someone at less health than they have on the server | `bug_08` |
| guns let go of that are on a screen twice | a second one lies beside it, which the server hasn't got | `bug_10` |

- *Moved by the server's word* is how often a correction moved something on a screen by a unit or more, and
  how far in all: the player's own soldier, the other's, flags, guns and kits, and shots in flight.

[results.txt](results.txt) has those lines for every scene, so a change's diff also says in words
what got better or worse.

| Name | What it is about |
|---|---|
| `bug_` | a known fault |
| `loss_` | a player whose packets stop getting through for a while |
| `push_` | what a blast throws or sets off |
| `race_` | two players after one thing |
| `hack_` | what a cheat's client says, and how much of it the server believes |
| `other_` | the rest |
| `polygons_` | what a map's polygons and the joints between them do to a grenade or a player; no bad connection |

## Comparing versions

The pictures show the netcode as of the commit they are in. To see what a change did, look at the
pictures in its diff (GitHub shows the old and the new side by side), or go through a scene's history:

```bash
git log --oneline -- docs/netcode-strips/race_02_gun.png
```

A red line is not a failing test. The tests only check that a scene plays out; how well it does is
what the pictures are for.

## Updating them

Don't edit anything here by hand but this file: the pictures and `results.txt` are made by a script.
Run it with every change to the netcode or to a scene, and commit what changed along with it:

```bash
scripts/netcode-strips.sh
```

The runs are the same every time, so a picture that changed means the scene did.

The scenes are in `tests/netlab/strips_test.odin`; [netcode-strips.md](../netcode-strips.md) says how
to write one, and how to make films of them.
