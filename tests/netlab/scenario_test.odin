package netlab_test

import "core:fmt"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import "../../core/utils"

// What must hold on a bad line, whatever it does.

LINES := [?]nettrace.Fake_Line{{}, {delay = 3, jitter = 3}, {delay = 4, jitter = 3, loss = 20, duplicate = 5}}

// The trace's reader reads every packet there is, and has the same snapshots of them as
// the clients that played on them.
@(test)
r03_every_packet_read :: proc(t: ^testing.T) {
	lab := lab_open(t, BAD_LINE)
	defer lab_close(lab)
	a, b, ok := lab_duel(lab)
	if !lab_expect(lab, ok, "both in") do return
	inspectors: [2]nettrace.Inspector
	for &i in inspectors do nettrace.inspector_init(&i)
	defer for &i in inspectors do nettrace.inspector_destroy(&i)
	read, compared := 0, 0
	for _ in 0 ..< 600 {
		aim_at(a, b)
		a.buttons, b.buttons = {.Fire}, {.Jump}
		lab_tick(lab)
		for ; read < len(lab.net.packets); read += 1 {
			p := lab.net.packets[read]
			if p.what != .Message do continue
			said := nettrace.inspect(&inspectors[p.conn], p.data)
			lab_expect(lab, said.error == "", "packet %d, a %v: %s", p.id, p.kind, said.error)
		}
		for c in lab.clients {
			tick := c.line.stream.newest
			mine, theirs := &c.line.stream.snaps[tick % net.STREAM_RING], &inspectors[c.id].snaps[tick % net.STREAM_RING]
			lab_expect(lab, theirs.tick == tick, "client %d's newest snapshot %d is in hand (%d)", c.id, tick, theirs.tick) or_continue
			for word, k in mine.word {
				lab_expect(lab, word == theirs.word[k], "soldier %d's word", k) or_continue
				if word != .State do continue
				same := net.fields_equal(net.SOLDIER_OWNED_FIELDS, &mine.soldiers[k], &theirs.soldiers[k]) && net.fields_equal(net.SOLDIER_SERVED_FIELDS, &mine.soldiers[k], &theirs.soldiers[k])
				lab_expect(lab, same, "client %d's snapshot %d has soldier %d the same", c.id, tick, k)
				compared += 1
			}
		}
	}
	lab_expect(lab, compared > 1000, "snapshots were compared (%d)", compared)
}

// Every wound and death the server rules comes out at every client once, in order.
@(test)
r04_rulings_once_each :: proc(t: ^testing.T) {
	for line in LINES {
		lab := lab_open(t, line)
		defer lab_close(lab)
		a, b, ok := lab_duel(lab)
		if !lab_expect(lab, ok, "both in over %v", line) do continue
		clear(&lab.rulings)
		for c in lab.clients do clear(&c.rulings)
		lab_note(lab, "the first fires")
		for _ in 0 ..< 900 {
			aim_at(a, b)
			a.buttons = {.Fire}
			lab_tick(lab)
		}
		a.buttons = {}
		lab_run(lab, 180) // the last of them to come

		ruled := wounds(lab.rulings[:])
		kills := 0
		for ruling in ruled {
			if _, is_kill := ruling.(game.Kill); is_kill do kills += 1
		}
		lab_expect(lab, len(ruled) > 10 && kills > 0, "over %v there were wounds (%d) and deaths (%d)", line, len(ruled), kills)
		for c in lab.clients {
			heard := wounds(c.rulings[:])
			lab_expect(lab, len(heard) == len(ruled), "over %v client %d heard %d of the %d", line, c.id, len(heard), len(ruled)) or_continue
			for ruling, i in ruled do lab_expect(lab, heard[i] == ruling, "over %v client %d's number %d is %v, not %v", line, c.id, i, heard[i], ruling) or_break
		}
	}
}

@(private = "file")
wounds :: proc(rulings: []game.Ruling) -> []game.Ruling {
	kept := make([dynamic]game.Ruling, context.temp_allocator)
	for ruling in rulings {
		#partial switch _ in ruling {
		case game.Damage, game.Kill: append(&kept, ruling)
		}
	}
	return kept[:]
}

// The line out both ways for a while with everyone running: once it is back, and they
// stand, everyone is where the server has them, for everyone.
@(test)
r05_agree_after_an_outage :: proc(t: ^testing.T) {
	for out in ([?]int{10, 40, 120}) { // within the deltas' reach, past it, and past the keys' release
		lab := lab_open(t, {delay = 3}, note = fmt.tprintf("out for %03d", out))
		defer lab_close(lab)
		a, b, ok := lab_duel(lab)
		if !lab_expect(lab, ok, "both in") do continue
		lab_note(lab, "both run")
		a.buttons, b.buttons = {.Left}, {.Right}
		lab_run(lab, 20)
		line_all(lab, {delay = 3, loss = 100})
		lab_run(lab, out)
		line_all(lab, {delay = 3})
		lab_run(lab, 20)
		lab_note(lab, "both stand")
		a.buttons, b.buttons = {}, {}
		lab_run(lab, 180)
		for c in lab.clients {
			for other in lab.clients {
				here, there := &c.world.world.soldiers[other.line.slot], server_of(lab, other)
				lab_expect(lab, here.active && here.vitals.life == there.vitals.life, "after %d ticks out client %d has %d's life", out, c.id, other.id)
				off := utils.length(here.body.pos - there.body.pos)
				lab_expect(lab, off < 0.5, "after %d ticks out client %d has %d within half a unit (%.2f)", out, c.id, other.id, off)
			}
		}
	}
}

// The ping up for two seconds and down again: the view is no further behind for it after.
@(test)
r06_view_settles_after_a_spike :: proc(t: ^testing.T) {
	lab := lab_open(t, {delay = 3})
	defer lab_close(lab)
	c := lab_join(lab, "John")
	if !lab_expect(lab, lab_enter(lab, c, 1), "in") do return
	lab_run(lab, 300)
	behind :: proc(lab: ^Lab, c: ^Lab_Client) -> int {
		return int(lab.sv.game.world.tick) - int(c.world.world.tick)
	}
	before := behind(lab, c)
	line_all(lab, {delay = 25})
	lab_run(lab, 120)
	lab_expect(lab, behind(lab, c) > before + 10, "the view fell back with the line (%d, from %d)", behind(lab, c), before)
	line_all(lab, {delay = 3})
	lab_run(lab, 600)
	after := behind(lab, c)
	lab_expect(lab, abs(after - before) <= net.STREAM_VIEW_SLACK, "ten seconds on it is back (%d ticks behind, from %d)", after, before)
}

// A death and the life after it: one of each on both sides, and the new soldier is never
// dragged about by word of the old.
@(test)
r07_one_death_one_life :: proc(t: ^testing.T) {
	for line in LINES {
		lab := lab_open(t, line)
		defer lab_close(lab)
		a, ok := lab_solo(lab)
		if !lab_expect(lab, ok, "in over %v", line) do continue
		a.buttons = {.Left} // away from where it is placed again
		lab_run(lab, 60)
		life := server_of(lab, a).vitals.life
		say(lab, a, "/kill")
		died := lab_until(lab, a, proc(lab: ^Lab, c: ^Lab_Client) -> bool {return client_me(c).vitals.dead && server_of(lab, c).vitals.dead})
		a.buttons = {}
		if !lab_expect(lab, died, "over %v it died", line) do continue
		if !lab_expect(lab, lab_until(lab, a, playing), "over %v it lives again", line) do continue
		lab_expect(lab, client_me(a).vitals.life == life + 1, "over %v one life on (%d from %d)", line, client_me(a).vitals.life, life)
		here, there := client_me(a).body.pos, server_of(lab, a).body.pos
		for _ in 0 ..< 180 {
			lab_tick(lab)
			me, its := client_me(a), server_of(lab, a)
			lab_expect(lab, utils.length(me.body.pos - here) < 30 && utils.length(its.body.pos - there) < 30, "over %v no jump", line) or_break
			lab_expect(lab, me.vitals.life == life + 1 && its.vitals.life == life + 1, "over %v no other life", line) or_break
			here, there = me.body.pos, its.body.pos
		}
	}
}

// Two who strafe and shoot at each other, over the pings a game is played at, to
// 200 ms: the shots that land on the shooter's screen land on the server, for both.
@(test)
r08_high_ping_hits_count :: proc(t: ^testing.T) {
	for line in ([?]nettrace.Fake_Line{{delay = 1}, {delay = 4, jitter = 1}, {delay = 6}}) {
		lab := lab_open(t, line)
		defer lab_close(lab)
		a, b, ok := lab_duel(lab)
		if !lab_expect(lab, ok, "both in") do continue
		pair := [2]^Lab_Client{a, b}
		for c in pair do c.line.stream.eats = {}
		lab_note(lab, "both strafe and fire")
		for tick in 0 ..< 1200 {
			left := (tick + 7) / 20 % 2 == 0
			a.buttons = {.Fire, .Left if left else .Right}
			b.buttons = {.Fire, .Right if left else .Left}
			aim_at(a, b)
			aim_at(b, a)
			for c in pair do c.aim.y -= 6 // at the chest: over the raised block between them
			lab_tick(lab)
		}
		lab_note(lab, "both stand")
		for c in pair do c.buttons = {}
		lab_run(lab, 180)
		for c in pair {
			stats := c.line.stream.eats.stats
			eaten := net.eats_total(stats) - stats.eaten[.Target_Gone] // the server had killed it already: rightly none
			lab_expect(lab, stats.hits > 20, "client %d hit (%d)", c.id, stats.hits)
			lab_expect(lab, eaten * 20 <= stats.hits, "client %d: one hit in twenty eaten at most, but for targets gone: %s", c.id, net.eats_said(stats))
		}
	}
}

Blast :: struct {
	tick: int,
	pos:  utils.Vec2,
}

// John throws a grenade as Kate runs past; when and where it goes off on the server, and on
// Kate's screen.
passing_throw :: proc(lab: ^Lab) -> (blasts: [2]Maybe(Blast), ok: bool) {
	john, kate := lab_duel(lab, {{-100, -130}, {-160, -130}}) or_return
	for tick in 0 ..< 270 {
		if tick == THROW_AT - 10 {
			lab_cut(lab) // the join is of no interest here
			lab_note(lab, "Kate runs past John, who throws a grenade")
		}
		john.aim = client_me(john).body.pos + {150, 0}
		john.buttons = {.Throw} if tick >= THROW_AT && tick < THROW_AT + 30 else {}
		kate.aim = client_me(kate).body.pos + {300, -10}
		kate.buttons = {.Right}
		lab_tick(lab)
		for g, k in ([2]^game.Game{lab.sv.game, kate.world}) do for event in sa.slice(&g.output.events) {
			x := event.(game.Explosion) or_continue
			if blasts[k] == nil do blasts[k] = Blast{int(lab.net.now), x.pos}
			lab_mark(lab, .Odd if k == 1 else .Event, "the grenade goes off %s at %.0f", "on Kate's screen" if k == 1 else "on the server", x.pos)
		}
		if real, went := blasts[0].?; went && blasts[1] != nil && int(lab.net.now) > real.tick + 30 do break
	}
	return blasts, true
}

@(private = "file")
THROW_AT :: 35 // ticks after Kate starts to run: a throw's wind-up, and the grenade is on Kate's screen as Kate is past

// A flag sent home, returned or captured, is at its base at once on every screen: it is put
// there by the game, and drawn on no way there.
@(test)
r15_flag_home_at_once :: proc(t: ^testing.T) {
	for captured in ([]bool{false, true}) {
		lab := lab_open(t, {delay = 4, jitter = 1}, map_name = "ctf_Mint")
		defer lab_close(lab)
		base := game.flag_base(&lab.sv.game.polymap, .Alpha_Flag)
		john, kate, ok := lab_duel(lab, {base + {-95, 10}, base + {-140, 10}} if captured else {{-140, 236}, {-44, 236}})
		if !lab_expect(lab, ok, "both in") do return
		kind := game.Thing_Kind.Bravo_Flag if captured else .Alpha_Flag
		id: game.Thing_Id
		for thing, i in lab.sv.game.world.things do if thing.kind == kind do id = game.Thing_Id(i)
		// loose on the ground before John: John's own is returned, Kate's is taken and brought home
		flag := &lab.sv.game.world.things[id]
		by := server_of(lab, john).body.pos + {40, 0} - flag.points[0]
		for k in 0 ..< flag.point_count {
			flag.points[k] += by
			flag.old_points[k] = flag.points[k]
		}
		flag.in_base, flag.resting = false, false
		lab_run(lab, 60)
		home := game.flag_base(&lab.sv.game.polymap, kind)
		went: [2]bool
		for _ in 0 ..< 200 {
			john.buttons = {.Right}
			lab_tick(lab)
			for c, i in ([?]^Lab_Client{john, kate}) {
				thing := &c.world.world.things[id]
				if went[i] || !thing.in_base || thing.holder != nil do continue
				went[i] = true
				lab_expect(lab, utils.length(thing.old_points[0] - home) < game.BASE_RADIUS, "client %d: it is drawn from its base, not on its way there", c.id)
			}
			if went[0] && went[1] do break
		}
		lab_expect(lab, went[0] && went[1], "the flag goes home on both screens (%s)", "captured" if captured else "returned")
		if captured do lab_expect(lab, lab.sv.game.round.captures[.Alpha] == 1, "by a capture")
	}
}
