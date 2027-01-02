# Netcode strips

A strip is one short scene on a bad line, told in one picture: its key frames side by side, and
a row each for the shooter's screen, the server and the other player's screen. It shows what the
netcode makes of the scene today, and is drawn again after a change to show the difference.

The scenes are tests, in `tests/netlab/strips_test.odin`, and those of the maps' polygons, which
have no bad line, in `tests/netlab/polygons_test.odin`; the recorder is
`tests/netlab/strip.odin`, and `apps/netview/strip.odin` draws what it wrote.

```bash
scripts/netcode-strips.sh --keep     # before a change: drawn, and kept as the "before"
scripts/netcode-strips.sh            # after it: <scene>_compare.png, and which measures changed
scripts/netcode-strips.sh race_02_gun   # one scene alone
```

The pictures and `results.txt` go to [netcode-strips/](netcode-strips/), and are committed along with
every change to the netcode or a scene, so its diff shows what it did to each. The runs themselves
and the `_compare` pictures are in `build/netlab/strips`, which git leaves out. The runs are the same every time and so are the pictures, byte for byte on one
machine; another graphics card may round a pixel otherwise.

## The rules

### The words stay true whatever the netcode does

The scene is played again after the netcode changes, so nothing written may assume how it comes
out. There are four places for words, and each may say one kind of thing:

| Where | What it may say | Example |
|---|---|---|
| Title, introduction, row titles | What is set up | "John fires an M79 to the right just as Kate runs past John." |
| Frame caption (`strip_key`) | What the test had a player do, the time since, or what was seen to happen in this run | "John fires", "333 ms after the shot", "It explodes on Kate's screen" |
| Note in a frame (`strip_cell`) | What was measured in that frame | "Kate is drawn 41 units from where Kate is" |
| Results (`strip_found`) | What was measured over the run, and if it is good or bad | "4 of John's 4 hits count" |

- Say that something happened from the code that saw it happen, never at a fixed tick. If it
  doesn't happen there is no caption, and that is right.
- At a fixed tick, say only the time: "333 ms after the shot", not "It is on its way".
- Don't explain the netcode ("Kate has only John's last keys to go by") or tell the outcome ("John
  gets there first", "who is thrown").
- Measure how far off someone is drawn only while they live: every screen has a corpse of its own,
  and where it lies decides nothing.
- The lines on hits, explosions and wounds come by themselves under any scene with some (`strip_counts`).
  They are the counters of the quality benchmark, one for each known fault (`tests/netlab/hits.odin`, and
  a table in `docs/netcode-strips/README.md`). After the scene the lab plays on for a while, off the
  record, for the last words to come. A new `bug_` scene gets a counter too, and checks it against what
  the scene saw for itself.
- Work out every number and each good or bad from the run. Give the case where the thing never
  happened its own words, or a time comes out negative.

### The ground is flat, on a map as it ships

- Never change the map for a scene: nothing taken away, moved or left undrawn. If something is in
  the way, play it somewhere else.
- Use `stage`, which puts both players on the low ground in the middle of ctf_Mint. Give places as
  offsets along it: it is level within 3 units from 0 to 528.
- For a scene at a flag's own base, use Mint's (`game.flag_base`), which stand on level ground
  too. `flag_put` moves a flag, not its base.
- On another map, look first for what spoils a scene: polygons drawn but not solid (`Doesnt`) over
  the ground line, scenery drawn in front, colliders, and spots where kits appear. ctf_Division
  has the first, which hid feet and grenades.
- For a barrel, use the one in the middle of ctf_Spark (`BARREL`): level ground 125 units either
  side, and what is shot or thrown at it goes off at once. The boost scenes play there, with a grenade kit lying just past it.

### The game's own picture, and little over it

The picture is what the players saw, with the game's own explosions, flashes and blood. Ask for an
overlay with `strip_show` only when the scene is about it:

| Overlay | For |
|---|---|
| `.truth` | where a player really is, when the scene is about being drawn elsewhere |
| `.shots` | flights, when they differ from side to side |
| `.numbers` | the shots' numbers |
| `.blasts` | how far an explosion reaches, when that decides something |
| `.health` | health and hits, when damage is the point |
| `.speed` | flights tick by tick, a dot each, coloured by speed, when how a thing moves is the point. In place of `.shots`, whose colour says whose it is |
| `.path` | the way of the row's own player, drawn as `.speed` is, when how they move is the point |
| `.polygons` | the edges of the map's polygons, when what they do is the point |

### Few frames, picked by what happens

- Four to seven: the act, what each side sees of it, and a moment after.
- Take a frame when a thing happens on a side. Where the sides differ, each gets its frame.
- The fault must be seen in the frames, not only read under them. If the screens disagree, one
  frame shows them disagreeing: let players carry on to where they were going, and note the
  distance on each screen when who was nearer is the point. In the capture scene John used to stop
  as soon as the capture should count, and it only looked as if Kate was faster.
- When how far someone got is the point, give the eye something to tell it by: a thing of the
  game's own put down there, as the medkits in the pause scenes (no one at full health takes one).
- A line of its own is Kate's from the start (`stage(…, second = PING_33)`), so there is nothing to
  settle later. Both are in without spawn protection, their guns loaded, and the scene is given
  them once nothing of the join is still going on (`settled`), not after some number of ticks.
- What a scene shows must not hang on a tick. Run it with a few ticks more before it begins (1, 2,
  3, 5, 9): if a finding turns over, change the distances until it doesn't.
- The view fits itself around what matters. Set it with `strip_view` only when something far off,
  such as a flag gone home, would pull it wide.

### The scene plays out on any line

- The test fails only if the scene didn't play out (`lab_expect`: the round went off, someone took
  the medkit). How well it went is for the results, so a known fault doesn't fail the test.
- So don't assert that a counter is 0. What may be asserted is that it says what the scene saw for
  itself, as `counted_right` does for a single shot: that holds however the netcode does.
- Time an act by what the player acting sees, not by a tick. John used to fire the M79 at a fixed
  tick, and with less lag Kate was by then so near that the gun was swung instead.
- Allow for things happening at once, or in another order: with no lag a capture counts in the
  tick John arrives.
- Aim for the middle of what works. Try values either side, and if a unit or two loses the scene,
  change the setup.

## Writing one

A scene's name starts with what it is of and its number among those, so its picture sorts by them:

- `bug_01_` on: a known fault, one to a scene. A number isn't used again: `bug_02_` was `bug_01_` with an M79
- `loss_01_` on: a line that goes out
- `push_01_` on: what a blast throws or sets off
- `race_01_` on: two after one thing
- `hack_01_` on: what a cheat's client says, and how much of it the server believes
- `other_01_` on: the rest
- `polygons_01_` on: what the map's polygons and their joints do to what touches them, with one player
  and no lag. They play on whichever map shows it, as it ships

A new scene goes at the end of the file with the next number of its kind. The netlab's other tests
that leave a recording for the netview are numbered in the same way, `r01_` on.

```odin
@(test)
push_05_my_scene :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 200})            // offsets along the stage, both on 150
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Title", "Both on a ping of 150. What each of them does.")
	defer strip_close(&s)
	strip_show(&s, .shots)                              // only if the scene is about it
	rows(&s, "The screen of John (red), who throws", "The screen of Kate (blue), who runs past")
	strip_begin(&s)                                     // the times are from here
	for tick in 1 ..= 120 {
		john.aim = client_me(john).body.pos + {150, -30}  // what the players do
		john.buttons = {.Throw} if tick < 24 else {}
		kate.buttons = {.Left}
		strip_tick(&s)
		if went_off(&s, 0) do strip_key(&s, "It explodes on the server")
		if went_off(&s, 2) do strip_key(&s, "It explodes on Kate's screen")
	}
	_, went := strip_blast(&s, 0)
	lab_expect(lab, went, "the grenade goes off")       // it played out
	blasts_found(&s, 2, "Kate's screen", "grenade", .Frag_Grenade) // and how well
}
```

Sides are 0 the server, 1 John, 2 Kate. `strip_line_out` stops a player's packets and lets them
through again. The script finds the test by itself.

Before committing it:

1. Look at the picture. Can you tell what went wrong without reading the code?
2. Run it with `PING_150` and `PING_33` changed to no delay (`{}`), to `{delay = 1}`, to
   `{delay = 9, jitter = 2}` and to 10% loss. It should pass on each, with every caption still
   true. Change them back.
3. Run `odin test tests/netlab -vet`.

## As films

`odin run apps/netview -- -films:build/netlab/strips` makes an mp4 of each strip already in there,
beside it: the same run at a quarter of its speed, its captions coming up as they happen, held only
at its end. The screens are in one row, so that a film from before a change and one from after it can
go one above the other; each player's ping is in the corner of their screen, with PACKET LOSS while
nothing gets through. It needs ffmpeg with libx264. They are not for git.

## Set aside

Scenes taken out for now, with what they showed:

- **s04, repeated shot numbers.** John fires steadily for 200 ticks on a ping of 150. Every shot
  has a number, and no two should share one: 6 of John's 20 shots had the number of the one
  before. Worth coming back to: a shot's end is matched to it by that number (core/network/wire.odin),
  and its spread is drawn from it (core/game/soldier_combat.odin). The scene is in git's history (`git log -S s04_repeated_shot_numbers -- tests/netlab`),
  and the netview's R goes to the next repeated number in any run.
- **s08, shooting at someone who has turned round.** Both on a ping of 150. No packet of John's gets
  through for 600 ms, Kate turns round just after it stops, and John fires at Kate as John sees them.
  John's screen had Kate up to 49 units from where Kate was; all 3 of John's hits counted, 12 units
  from where Kate was by then. In git's history: `git log -S s08_target_turns_while_out -- tests/netlab`.
