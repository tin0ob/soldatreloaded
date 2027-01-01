package netlab_test

import "core:fmt"
import "core:strings"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import res "../../core/resources"
import "../../core/nettrace"
import "../../core/utils"

// Three on three, a capture-the-flag match: six real clients, each on a line of its own and
// played by one of the game's bots from what that client shows. Whatever the sides disagree
// on for longer than a moment is marked on the run, for the viewer (O goes to the next).
//
//   odin test tests/netlab -o:speed -define:NETLAB_SAVE=true -define:MATCHES=8 -define:MATCH_SECONDS=60
//
// What it finds it tells and does not fail for: only a match with no fight in it fails.

MATCH_SECONDS :: #config(MATCH_SECONDS, 20)
MATCHES :: #config(MATCHES, 2) // of the eight, those played

@(private = "file")
SIX := [6]nettrace.Fake_Line {
	{delay = 1}, {delay = 4, jitter = 1}, {delay = 6}, // Alpha: a ping of 33, 150, 200
	{delay = 2, jitter = 1}, {delay = 4, jitter = 2, loss = 2}, {delay = 5, jitter = 1}, // Bravo: 85, 165 and losing, 180
}
@(private = "file")
GUNS := [?]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Steyr_AUG, .Spas12, .Ruger77, .M79, .Barrett, .Minimi, .Minigun}
@(private = "file")
SIDEARMS := [?]res.Weapon{.USSOCOM, .Knife, .Chainsaw, .LAW}

@(test) match_1 :: proc(t: ^testing.T) {match(t, 1)}
@(test) match_2 :: proc(t: ^testing.T) {match(t, 2)}
@(test) match_3 :: proc(t: ^testing.T) {match(t, 3)}
@(test) match_4 :: proc(t: ^testing.T) {match(t, 4)}
@(test) match_5 :: proc(t: ^testing.T) {match(t, 5)}
@(test) match_6 :: proc(t: ^testing.T) {match(t, 6)}
@(test) match_7 :: proc(t: ^testing.T) {match(t, 7)}
@(test) match_8 :: proc(t: ^testing.T) {match(t, 8)}

// What the server had after a tick of its world, to hold a client's showing of it against.
@(private = "file")
Then :: struct {
	tick:     u32,
	soldiers: [6]Seen,
	things:   [game.MAX_THINGS]struct {kind: game.Thing_Kind, holder: Maybe(game.Soldier_Id), pos: utils.Vec2},
	scores:   [res.Team]i32,
}

@(private = "file")
Seen :: struct {
	alive:    bool,
	life:     u8,
	pos:      utils.Vec2,
	health:   f32,
	guns:     [2]res.Weapon,
	grenades: i32,
	held:     Maybe(game.Thing_Id),
}

@(private = "file")
Odd :: enum {Place, Alive, Life, Gun, Health, Flag, Thing, Scores, Own_Gun, Own_Grenades}

// Ticks a disagreement may last: what is told by a word comes a moment from its snapshot;
// one's own, a round trip.
@(private = "file")
PATIENCE := [Odd]int{.Place = 4, .Alive = 20, .Life = 20, .Gun = 20, .Health = 20, .Flag = 20, .Thing = 20, .Scores = 20, .Own_Gun = 60, .Own_Grenades = 60}

@(private = "file")
Boom :: struct {
	tick:   int,
	owner:  game.Soldier_Id,
	weapon: res.Weapon,
	pos:    utils.Vec2,
	told:   bool,
}

@(private = "file")
then_of :: proc(g: ^game.Game, slots: ^[6]game.Soldier_Id) -> (o: Then) {
	o.tick = g.world.tick
	for slot, k in slots {
		s := &g.world.soldiers[slot]
		o.soldiers[k] = {s.active && !s.vitals.dead, s.vitals.life, s.body.pos, s.vitals.health, {s.arsenal.primary.weapon, s.arsenal.secondary.weapon}, s.arsenal.grenades, s.carrying.held}
	}
	for &thing, k in g.world.things do o.things[k] = {thing.kind, thing.holder, thing.points[0]}
	o.scores = g.round.captures
	return
}

match :: proc(t: ^testing.T, seed: u64) {
	if seed > MATCHES do return
	lab := lab_open(t, {delay = 1}, seed * 101, fmt.tprintf("seed %d", seed), loc = {procedure = "r10_three_on_three"})
	defer lab_close(lab)
	profiles := lab.sv.profiles
	rng := game.Rng{seed * 7919}
	slots: [6]game.Soldier_Id
	for i in 0 ..< 6 {
		c := lab_join(lab, fmt.tprintf("P%d", i))
		if !lab_expect(lab, lab_enter(lab, c, 1 if i < 3 else 2), "client %d in", i) do return
		slots[i] = c.line.slot
	}
	lab_run(lab, 60)
	for c, i in lab.clients {
		lab.net.conns[i].lines = {.Up = SIX[i], .Down = SIX[i]}
		lab_play(c, &profiles[game.rng_next(&rng) % u64(len(profiles))], game.rng_next(&rng))
		c.line.stream.eats = {}
	}
	lab_note(lab, "the match: pings 33, 150, 200 on Alpha; 85, 165 (2%% lost), 180 on Bravo")

	past := make([]Then, 256)
	defer delete(past)
	last: [6]Then
	since: [6][Odd][6]int
	thing_since: [6][game.MAX_THINGS]int
	counts: [Odd]int
	others: map[string]int
	defer delete(others)
	booms: [7][dynamic]Boom
	defer for b in booms do delete(b)
	hits: u32
	enemy_hits: int

	for _ in 0 ..< MATCH_SECONDS * game.TICK_RATE {
		for c in lab.clients do if client_me(c).vitals.dead { // another pair of guns every life
			life := u64(client_me(c).vitals.life) + u64(c.id) * 31 + seed * 17
			c.loadout = {GUNS[life * 7 % len(GUNS)], SIDEARMS[life * 5 % len(SIDEARMS)], .Rope if life % 5 == 0 else .Jets}
		}
		lab_tick(lab)
		now := int(lab.net.now)
		past[lab.sv.game.world.tick % 256] = then_of(lab.sv.game, &slots)
		present := &past[lab.sv.game.world.tick % 256]
		booms_see(&booms[0], &lab.sv.game.output, now)
		for c, k in lab.clients {
			booms_see(&booms[k + 1], &c.world.output, now)
			its := then_of(c.world, &slots)
			then := &past[its.tick % 256]
			defer last[k] = its
			odd :: proc(lab: ^Lab, since: ^[6][Odd][6]int, counts: ^[Odd]int, k: int, what: Odd, whom: int, wrong: bool, text: string) {
				run := &since[k][what][whom]
				run^ = run^ + 1 if wrong else 0
				if run^ != PATIENCE[what] do return
				counts[what] += 1
				lab_mark(lab, .Odd, "P%d's screen: %s", k, text)
			}
			for event in sa.slice(&c.world.output.events) do if hit, is := event.(game.Hit); is && hit.shooter == c.line.slot && hit.amount > 0 && c.world.world.soldiers[hit.target].team != client_me(c).team do enemy_hits += 1
			for eat in sa.slice(&c.line.stream.eats.recent) {
				// one of its own team's is a hit that rightly wounds nobody
				if eat.cause == .Target_Gone || client_me(c).team == c.world.world.soldiers[eat.target].team do continue
				lab_mark(lab, .Odd, "P%d's hit on %d at its tick %d never counted (%v)", k, eat.target, eat.tick, eat.cause)
				others["hits not counted"] += 1
			}
			sa.clear(&c.line.stream.eats.recent)
			if then.tick != its.tick do continue
			for j in 0 ..< 6 {
				mine, theirs := &its.soldiers[j], &then.soldiers[j]
				if j == k {
					was := &last[k].soldiers[k]
					if mine.alive && was.alive && mine.life == was.life && utils.length(mine.pos - was.pos) > 30 {
						lab_mark(lab, .Odd, "P%d thrown %.0f units on its own screen", k, utils.length(mine.pos - was.pos))
						others["thrown on its own screen"] += 1
					}
					theirs = &present.soldiers[k]
					same := mine.alive && theirs.alive && mine.life == theirs.life
					odd(lab, &since, &counts, k, .Own_Gun, j, same && mine.guns != theirs.guns, fmt.tprintf("holds %v, the server says %v", mine.guns, theirs.guns))
					odd(lab, &since, &counts, k, .Own_Grenades, j, same && mine.grenades != theirs.grenades, fmt.tprintf("has %d grenades, the server says %d", mine.grenades, theirs.grenades))
					continue
				}
				both := mine.alive && theirs.alive && mine.life == theirs.life
				out := utils.length(mine.pos - theirs.pos)
				odd(lab, &since, &counts, k, .Place, j, both && out > 10, fmt.tprintf("P%d is %.0f units out", j, out))
				odd(lab, &since, &counts, k, .Alive, j, mine.alive != theirs.alive, fmt.tprintf("P%d is %s, not so on the server", j, "alive" if mine.alive else "dead"))
				odd(lab, &since, &counts, k, .Life, j, mine.life != theirs.life, fmt.tprintf("P%d is on life %d, the server says %d", j, mine.life, theirs.life))
				odd(lab, &since, &counts, k, .Gun, j, both && mine.guns != theirs.guns, fmt.tprintf("P%d holds %v, the server says %v", j, mine.guns, theirs.guns))
				odd(lab, &since, &counts, k, .Health, j, both && abs(mine.health - theirs.health) > 1, fmt.tprintf("P%d has health %.0f, the server says %.0f", j, mine.health, theirs.health))
				odd(lab, &since, &counts, k, .Flag, j, mine.held != theirs.held, fmt.tprintf("P%d carries %v, the server says %v", j, mine.held, theirs.held))
			}
			for &thing, i in its.things {
				theirs := &then.things[i]
				run := &thing_since[k][i]
				if thing.holder == c.line.slot && theirs.holder == thing.holder { // carried by itself, which goes ahead of the server
					run^ = 0
					continue
				}
				wrong := thing.kind != theirs.kind || thing.holder != theirs.holder || (thing.kind != .None && utils.length(thing.pos - theirs.pos) > 20)
				run^ = run^ + 1 if wrong else 0
				if run^ != PATIENCE[.Thing] do continue
				counts[.Thing] += 1
				lab_mark(lab, .Odd, "P%d's screen: thing %d is %v of %v at %.0f, the server says %v of %v at %.0f", k, i, thing.kind, thing.holder, thing.pos, theirs.kind, theirs.holder, theirs.pos)
			}
			odd(lab, &since, &counts, k, .Scores, 0, its.scores != then.scores, fmt.tprintf("the score is %v, the server says %v", its.scores, then.scores))
		}
	}

	// every blast of the server's went off on every screen, about there, and none else did
	for side in 1 ..= 6 {
		for &x in booms[0] {
			if x.tick > int(lab.net.now) - 40 do continue
			best, near := -1, f32(1e9)
			for &y, i in booms[side] do if !y.told && y.owner == x.owner && y.weapon == x.weapon && abs(y.tick - x.tick) < 60 {
				if d := utils.length(y.pos - x.pos); d < near do best, near = i, d
			}
			if best >= 0 do booms[side][best].told = true
			if best >= 0 && near <= 40 do continue
			others["blasts elsewhere" if best >= 0 else "blasts not shown"] += 1
			lab_mark_at(lab, x.tick, .Odd, best >= 0 ? fmt.tprintf("%d's %v went off %.0f units away on P%d's screen", x.owner, x.weapon, near, side - 1) : fmt.tprintf("%d's %v never went off on P%d's screen (%.0f)", x.owner, x.weapon, side - 1, x.pos))
		}
		for y in booms[side] do if !y.told && y.tick < int(lab.net.now) - 60 {
			others["blasts that never were"] += 1
			lab_mark_at(lab, y.tick, .Odd, fmt.tprintf("%d's %v went off on P%d's screen alone (%.0f)", y.owner, y.weapon, side - 1, y.pos))
		}
	}

	said := strings.builder_make(context.temp_allocator)
	for c in lab.clients do hits += c.line.stream.eats.stats.hits
	kills: i32
	for slot in slots do kills += lab.sv.game.world.soldiers[slot].tally.deaths
	fmt.sbprintf(&said, "match %d: %d hits (%d on enemies), %d deaths, score %v, %d blasts;", seed, hits, enemy_hits, kills, lab.sv.game.round.captures, len(booms[0]))
	for n, what in counts do if n > 0 do fmt.sbprintf(&said, " %v %d,", what, n)
	for what, n in others do fmt.sbprintf(&said, " %s %d,", what, n)
	fmt.println(strings.to_string(said))
	lab_expect(lab, hits > 10 && kills > 0, "they fought (%d hits, %d deaths)", hits, kills)
}

@(private = "file")
booms_see :: proc(booms: ^[dynamic]Boom, out: ^game.Tick_Output, now: int) {
	for event in sa.slice(&out.events) do if e, is := event.(game.Explosion); is do append(booms, Boom{now, e.owner, e.weapon, e.pos, false})
}
