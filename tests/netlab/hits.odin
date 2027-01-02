package netlab_test

import sa "core:container/small_array"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Do my hits count, do I see the ones that do, and is what my screen says of blasts and wounds true?
// A counter for each of the known faults, the scenes bug_01 on. Used by the quality benchmark, over whole matches,
// and by the strips, over one scene. Kept apart from the game's own counter (core/network/eats.odin):
// that one calls a hit unseen if it kills in the same frame, because the target is already dead when
// the bullet lands.

// ticks. A hit that lands later than this after a wound is another bullet's: the Steyr fires every 5 or so
EARLY_MOST :: 4
@(private = "file")
NEVER :: 2 * game.TICK_RATE // a hit with no word of it for this long gets none
NEAR :: f32(40)    // units: an explosion further from the server's is elsewhere
SOON :: 10         // ticks: and one this much before the server's is another explosion
@(private = "file")
MOVED_LEAST :: f32(1) // units: under it the soldier was where it should be, but for the rounding on the wire
@(private = "file")
BLAST_NEVER :: 6 * game.TICK_RATE // no grenade or round flies for so long

Hit_Count :: struct {
	hits:   int, // my hits, on my screen
	told:   int, // my hits that the server counted, as I was told of them
	unseen: int, // of those, the ones that never landed on my screen (the scene bug_07)
	early:  int, // and the ones I was told of before they landed on my screen (the scene bug_06)

	// My hits that the server never counted, by how it had the target as the shot went by. The reader
	// says which those are (hits_uncounted).
	back:   int, // it heard of the shot later, and looked back for where the target was (the scene bug_04)
	flying: int, // it had the shot in flight, and the target where it stood just then (the scene bug_05)

	blasts:    int, // explosions of my shots on the server
	double:    int, // those of a shot that had gone off already (the scene bug_03)
	others:    int, // explosions of the others' shots on my screen
	elsewhere: int, // those that went off elsewhere on the server, or later, or never
	on_someone: int, // and of those, the ones on a body, as my screen heard of the shot and ran it up to now (the scene bug_01)
	on_me:      int, // the ones on myself, of a shot that was flying on my screen: I am ahead there of where the server has me (the scene bug_09)
	wounds:    int, // wounds I was told of, anyone's, those of a tick to one target as one
	twice:     int, // those after which my screen had less health than the server ever did (the scene bug_08)
	guns:       int, // guns let go of that came up on my screen
	guns_twice: int, // those that were there twice for a while (the scene bug_10)

	corrected: [Corrected]struct { // what the server's word moved on my screen (corrections.odin)
		times: int, // by MOVED_LEAST or more
		by:    f32, // units, in all
	},
}

// The server's word on a tick of its own, to hold a screen that shows that tick against.
@(private = "file")
Past :: struct {
	tick:     u32,
	soldiers: [6]struct {alive: bool, life: u8, health: f32, shots: u32},
	guns:     [game.MAX_THINGS]Gun,
}

// A gun lying about, in its slot of the things.
@(private = "file")
Gun :: struct {
	there:   bool,
	weapon:  res.Weapon,
	ammo:    i32,
	timeout: i32,
	pos:     utils.Vec2,
}

@(private = "file")
Landed :: struct { // a hit of mine
	now:    int,
	tick:   u32, // the one on show
	target: game.Soldier_Id,
	back:   bool,
}

@(private = "file")
Blast :: struct {
	now:   int,
	side:  int, // whose screen, by lab.clients
	owner: game.Soldier_Id,
	shot:  u32,
	from:  Maybe(utils.Vec2), // where it was fired, if known: the numbers of the shots begin again with every life
	pos:   utils.Vec2,
	on_someone: bool, // it struck a body, in the tick the screen heard of the shot
	on_me:      bool, // it struck the one whose screen it is, later than that
}

Hits :: struct {
	counts: [6]Hit_Count, // by the shooter, as in lab.clients
	// The hits I saw that no wound came of yet, and the wounds I was told of that I saw no hit for yet.
	// When they came, in ticks, by [shooter][target], the oldest first: the messages don't say which
	// bullet a wound is from.
	landed, wounds: [6][6][dynamic]int,
	began: Maybe(int), // the first tick counted
	past:  [256]Past, // by tick
	guns:  [6][game.MAX_THINGS]Gun, // on each screen, a tick before
	extra: [6][game.MAX_THINGS]bool, // the second ones of those
	mine:  [6][dynamic]Landed, // by the shooter
	real:  [dynamic]Blast, // the server's explosions
	shown: [dynamic]Blast, // and the others' on a screen, until they are held against those
}

hits_destroy :: proc(h: ^Hits) {
	for k in 0 ..< 6 do for j in 0 ..< 6 {
		delete(h.landed[k][j])
		delete(h.wounds[k][j])
	}
	for list in h.mine do delete(list)
	delete(h.real)
	delete(h.shown)
	h^ = {}
}

// After every tick, `now` counting them. With a `gun`, only what that one hits.
hits_tick :: proc(h: ^Hits, lab: ^Lab, now: int, gun: Maybe(res.Weapon) = nil) {
	if h.began == nil do h.began = now
	server_seen(h, lab, now, gun)
	for c, k in lab.clients do if c.made {
		c.watched = true
		count := &h.counts[k]
		blown := blasts_seen(h, lab, k, now, gun)
		wounds_seen(h, lab, k, gun)
		guns_seen(h, lab, k)
		for moved in sa.slice(&c.corrections) {
			count.corrected[moved.what].by += moved.by
			if moved.by >= MOVED_LEAST do count.corrected[moved.what].times += 1
		}
		me := client_me(c)
		on_corpse: [6]bool // who was dead already as my bullet landed in this tick
		for event in sa.slice(&c.world.output.events) {
			hit := event.(game.Hit) or_continue
			if only, is := gun.?; is && hit.weapon != only do continue
			target := &c.world.world.soldiers[hit.target]
			if hit.shooter != c.line.slot || hit.target == c.line.slot || hit.amount <= 0 || !target.active || target.team == me.team do continue
			j := client_of(lab, hit.target) or_continue
			if !target.vitals.dead {
				// The server meets a shot with the target of the tick it is in, if it has it by then.
				tick := c.world.world.tick
				then := &h.past[tick % len(h.past)]
				shot := blown if hit.part == 0 else shot_of(c, hit)
				append(&h.mine[k], Landed{now, tick, hit.target, then.tick == tick && (then.soldiers[k].shots < shot || then.soldiers[k].life != me.vitals.life)})
			}
			if told_first := &h.wounds[k][j]; len(told_first) > 0 {
				ordered_remove(told_first, 0)
				count.early += 1
				count.hits += 1
			} else if target.vitals.dead do on_corpse[j] = true
			else {
				append(&h.landed[k][j], now)
				count.hits += 1
			}
		}
		for ruling in sa.slice(&c.world.output.rulings) {
			wound := ruling.(game.Damage) or_continue
			if wound.attacker != c.line.slot || wound.target == c.line.slot || wound.health_before <= 0 do continue
			if only, is := gun.?; is && wound.weapon != only do continue
			j := client_of(lab, wound.target) or_continue
			count.told += 1
			if on_corpse[j] { // it landed in the very frame I was told
				count.hits += 1
				continue
			}
			seen := &h.landed[k][j]
			for len(seen) > 0 && now - seen[0] > NEVER do ordered_remove(seen, 0)
			if len(seen) > 0 do ordered_remove(seen, 0)
			else do append(&h.wounds[k][j], now)
		}
		for &waiting in h.wounds[k] do for len(waiting) > 0 && now - waiting[0] >= EARLY_MOST {
			ordered_remove(&waiting, 0)
			count.unseen += 1
		}
	}
}

// A hit of client k's that the server never counted, as the game's own counter has it
// (core/network/eats.odin): put down to the way the server judged the shot.
hits_uncounted :: proc(h: ^Hits, k: int, eat: net.Eat) {
	for hit in h.mine[k] do if hit.tick == eat.tick + 1 && hit.target == eat.target { // an Eat has the tick that was run, and the world is at the next
		if hit.back do h.counts[k].back += 1
		else do h.counts[k].flying += 1
		return
	}
}

// What the server did in its tick.
@(private = "file")
server_seen :: proc(h: ^Hits, lab: ^Lab, now: int, gun: Maybe(res.Weapon)) {
	g := lab.sv.game
	then := &h.past[g.world.tick % len(h.past)]
	then^ = {tick = g.world.tick, guns = guns_of(g)}
	for c, k in lab.clients do if c.made {
		s := &g.world.soldiers[c.line.slot]
		then.soldiers[k] = {s.active && !s.vitals.dead, s.vitals.life, s.vitals.health, s.arsenal.shot_count}
	}
	for &list in h.mine do for len(list) > 0 && now - list[0].now > 2 * NEVER do ordered_remove(&list, 0)
	for len(h.real) > 0 && now - h.real[0].now > BLAST_NEVER do ordered_remove(&h.real, 0)
	for event in sa.slice(&g.output.events) {
		end := event.(game.Shot_End) or_continue
		if _, blast := end.blast.?; !blast do continue
		if only, is := gun.?; is && end.weapon != only do continue
		k := client_of(lab, end.owner) or_continue
		h.counts[k].blasts += 1
		for b in h.real do if b.now == now && b.owner == end.owner && b.shot == end.shot {
			h.counts[k].double += 1
			break
		}
		from: Maybe(utils.Vec2)
		if b, known := blown_up(g, end.owner, end.pos); known do from = b.fired_from
		append(&h.real, Blast{now = now, owner = end.owner, shot = end.shot, from = from, pos = end.pos})
	}
}

// The bullet of an explosion in this tick, which doesn't say which it was. The bullet has ended in the same
// tick, told before the explosion on a wall and after it on a body, and its slot still has it, unless a shot
// heard later in the tick has taken that.
@(private = "file")
blown_up :: proc(g: ^game.Game, owner: game.Soldier_Id, pos: utils.Vec2) -> (b: ^game.Bullet, ok: bool) {
	for event in sa.slice(&g.output.events) {
		end := event.(game.Bullet_Ended) or_continue
		its := &g.world.bullets[end.bullet]
		if end.owner != owner || its.owner != owner || its.style != .M79 && its.style != .LAW && its.style != .Frag_Grenade do continue
		if b == nil || end.pos == pos do b = its
	}
	return b, b != nil
}

// The explosions on client k's screen, the others' held against the server's; and the shot of k's own
// that went off in this tick, if one did.
@(private = "file")
blasts_seen :: proc(h: ^Hits, lab: ^Lab, k: int, now: int, gun: Maybe(res.Weapon)) -> (mine: u32) {
	c := lab.clients[k]
	events := sa.slice(&c.world.output.events)
	for event in events {
		blast := event.(game.Explosion) or_continue
		if only, is := gun.?; is && blast.weapon != only do continue
		b := blown_up(c.world, blast.owner, blast.pos) or_continue
		if blast.owner == c.line.slot {
			mine = b.shot
			continue
		}
		again := false // the one shot, twice
		for seen in h.shown do again ||= seen.now == now && seen.side == k && seen.owner == b.owner && seen.shot == b.shot
		if again do continue
		struck, me := blast.weapon == .Frag_Grenade, false // one just thrown goes off on nothing else, and gives no wound but the blast's
		for other in events do if hit, is_hit := other.(game.Hit); is_hit {
			if hit.shooter != blast.owner || hit.weapon != blast.weapon || hit.part == 0 do continue // a blast alone has no part
			struck = true
			me ||= hit.target == c.line.slot
		}
		heard := b.catch_up > 0 && b.catch_up == b.catch_up_start // it goes down from the next tick on
		append(&h.shown, Blast{now, k, b.owner, b.shot, b.fired_from, blast.pos, struck && heard, me && !heard})
	}
	for i := 0; i < len(h.shown); {
		seen := h.shown[i]
		real: Maybe(Blast)
		for b in h.real do if b.owner == seen.owner && b.shot == seen.shot && utils.length((b.from.? or_else seen.from.?) - seen.from.?) < 1 do real = b
		b, went := real.?
		if seen.side != k || !went && now - seen.now < BLAST_NEVER {
			i += 1
			continue
		}
		ordered_remove(&h.shown, i)
		if !went && seen.now - h.began.? < game.TICK_RATE do continue // the server's may have been before the first tick
		h.counts[k].others += 1
		if went && utils.length(seen.pos - b.pos) <= NEAR && b.now - seen.now <= SOON do continue
		h.counts[k].elsewhere += 1
		if seen.on_someone do h.counts[k].on_someone += 1
		if seen.on_me do h.counts[k].on_me += 1
	}
	return
}

// The health that client k's screen has the wounded at, against the server's.
@(private = "file")
wounds_seen :: proc(h: ^Hits, lab: ^Lab, k: int, gun: Maybe(res.Weapon)) {
	c := lab.clients[k]
	wounded: [6]bool
	for ruling in sa.slice(&c.world.output.rulings) {
		wound := ruling.(game.Damage) or_continue
		if only, is := gun.?; is && wound.weapon != only || wound.health_before <= 0 do continue
		if j, ok := client_of(lab, wound.target); ok do wounded[j] = true
	}
	for hit, j in wounded do if hit {
		shown := &c.world.world.soldiers[lab.clients[j].line.slot].vitals
		if shown.dead do continue
		least: Maybe(f32)
		for ahead in 0 ..= u32(1) { // a wound may be told a tick before the word of the soldier that has it in
			tick := c.world.world.tick + ahead
			then := &h.past[tick % len(h.past)]
			if then.tick == tick && then.soldiers[j].life == shown.life do least = min(least.? or_else max(f32), then.soldiers[j].health)
		}
		real := least.? or_continue
		h.counts[k].wounds += 1
		if shown.health < real - 1 do h.counts[k].twice += 1
	}
}

@(private = "file")
guns_of :: proc(g: ^game.Game) -> (guns: [game.MAX_THINGS]Gun) {
	for t, i in g.world.things do if t.kind == .Weapon do guns[i] = {true, t.weapon, t.ammo, t.timeout, t.points[0]}
	return
}

// The guns that come up on client k's screen. One is there twice if another just like it lies beside it, let
// go of at the same time, and the server has none in its slot.
@(private = "file")
guns_seen :: proc(h: ^Hits, lab: ^Lab, k: int) {
	g := lab.clients[k].world
	now, was, then := guns_of(g), &h.guns[k], &h.past[g.world.tick % len(h.past)]
	for a, i in now {
		extra := false
		if real := then.guns[i]; a.there && then.tick == g.world.tick && !(real.there && real.weapon == a.weapon && real.ammo == a.ammo) {
			for b, j in now do extra ||= j != i && b.there && b.weapon == a.weapon && b.ammo == a.ammo && abs(b.timeout - a.timeout) <= 2 && utils.length(b.pos - a.pos) < 10
		}
		if extra && !h.extra[k][i] do h.counts[k].guns_twice += 1
		if a.there && !extra && (!was[i].there || h.extra[k][i] || a.timeout > was[i].timeout) do h.counts[k].guns += 1
		h.extra[k][i] = extra
	}
	was^ = now
}

// The number of the shot that made this hit on the shooter's own screen, 0 if it can't be told: of the
// bullets that have flown for as long. Pellets do together, and come to the server together.
@(private = "file")
shot_of :: proc(c: ^Lab_Client, hit: game.Hit) -> u32 {
	for &b in c.world.world.bullets {
		if b.owner != c.line.slot || b.weapon != hit.weapon || b.shot == 0 do continue
		flown := c.world.resources.weapons[b.weapon].timeout - b.timeout
		if flown == hit.airtime || flown == hit.airtime + 1 do return b.shot // one still flying has done this tick
	}
	return 0
}

// Which of the clients plays this soldier.
client_of :: proc(lab: ^Lab, slot: game.Soldier_Id) -> (k: int, ok: bool) {
	for c, i in lab.clients do if c.made && c.line.slot == slot do return i, true
	return
}
