# What the netcode looks like, scene by scene

Each picture here is a simplified view of one netcode test: a short scene between two players,
John (red) and Kate (blue), on a bad connection. They are kept in git so that a change to the
netcode shows what it did to each scene, in pictures, next to the code that did it.

## Reading one

- A column is a moment, with its time and what happened then.
- A row is a side: John's screen, the server, and Kate's screen. Where the rows of a column differ,
  the players don't see the same game.
- The lines at the bottom are what was measured: green is good, red is bad, white is only a fact.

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
scripts/netcode-strips.sh --commit
```

The runs are the same every time, so a picture that changed means the scene did. The exception is
`race_04_capture`, whose flag glow goes by the clock: leave it out if nothing else in it changed.

The scenes are in `tests/netlab/strips_test.odin`; [netcode-strips.md](../netcode-strips.md) says how
to write one, and how to make films of them.
