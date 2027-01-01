package netlab_test

import "core:fmt"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"

// Faults found and not mended yet, each as short a run as shows it. They fail, so they are
// left out unless asked for; one mended moves to scenario_test.odin.
//
//   odin test tests/netlab -define:NETLAB_KNOWN=true -define:ODIN_TEST_NAMES=netlab_test.r14_one_blast_a_round

NETLAB_KNOWN :: #config(NETLAB_KNOWN, false)

// A grenade heard of late is flown again from the hand, against where the soldiers stand by
// then, not where they stood: Kate, who ran past John's hand just after the throw, is met by
// it there. It goes off on Kate's screen at once and harmlessly, and is gone; the server's
// flies on, unseen, and goes off elsewhere.
@(test)
r11_early_grenade :: proc(t: ^testing.T) {
	if !NETLAB_KNOWN do return
	lab := lab_open(t, {delay = 6})
	defer lab_close(lab)
	blasts, ok := passing_throw(lab)
	if !lab_expect(lab, ok, "both in") do return
	real, went := blasts[0].?
	if !lab_expect(lab, went, "the grenade goes off") do return
	seen, shown := blasts[1].?
	if !lab_expect(lab, shown, "it goes off on Kate's screen") do return
	lab_expect(lab, seen.tick >= real.tick && utils.length(seen.pos - real.pos) < 40, "it goes off on Kate's screen where and when the server says: at %.0f in tick %d, not %.0f in %d", real.pos, real.tick, seen.pos, seen.tick)
}

// A round that meets the ground and a body in one tick goes off once, on the nearer of the
// two: fired from a little nearer each time, some do.
@(test)
r14_one_blast_a_round :: proc(t: ^testing.T) {
	if !NETLAB_KNOWN do return
	lab := lab_open(t, {}, map_name = "ctf_Mint")
	defer lab_close(lab)
	john, kate, ok := lab_duel(lab, {{-140, 236}, {-44, 236}}, {.M79, .AK74}) // the low ground of bug_03_double_blast's strip
	if !lab_expect(lab, ok, "both in") do return
	at := [2]utils.Vec2{server_of(lab, john).body.pos, server_of(lab, kate).body.pos}
	met := 0
	for nearer in 0 ..< 10 {
		for c, i in ([?]^Lab_Client{john, kate}) {
			for soldier in sides_of(lab, c) {
				soldier.body.pos = at[i] + {f32(nearer) if i == 0 else 0, 0}
				soldier.body.old_pos = soldier.body.pos
				soldier.body.velocity = {}
			}
		}
		lab_run(lab, 60)
		there := server_of(lab, kate)
		lab_expect(lab, !there.vitals.dead && there.vitals.cease_fire < 0, "Kate, killed by the one before, is back to be hit")
		john.aim = client_me(kate).body.pos
		lab_note(lab, "John fires from %d units nearer", nearer)
		blasts: [2]int
		hurt := false
		for tick in 0 ..< 60 {
			john.buttons = {.Fire} if tick < 3 else {}
			lab_tick(lab)
			for g, k in ([2]^game.Game{lab.sv.game, john.world}) do for event in sa.slice(&g.output.events) {
				#partial switch e in event {
				case game.Explosion: blasts[k] += 1
				case game.Hit:       if k == 0 && e.target == kate.line.slot do hurt = true
				}
			}
		}
		met += int(hurt)
		lab_expect(lab, blasts == {1, 1}, "from %d units nearer, the round goes off once on the server (%d) and on the screen of who fired it (%d)", nearer, blasts[0], blasts[1])
		lab_run(lab, 120) // loaded again, and Kate back
	}
	lab_expect(lab, met >= 5, "rounds met Kate (%d of 10)", met)
}

// Killed on the move, I fall where my screen had me: the server's word of the death doesn't
// take my body back to where the server had me, in that frame or any after it.
@(test)
r17_killed_where_i_was :: proc(t: ^testing.T) {
	if !NETLAB_KNOWN do return
	for buttons in ([?]game.Buttons{{.Left}, {.Left, .Jump}, {.Left, .Jet}}) {
		lab := lab_open(t, {delay = 4, jitter = 1}, map_name = "ctf_Mint")
		defer lab_close(lab)
		john, ok := lab_solo(lab, {200, 236})
		if !lab_expect(lab, ok, "in") do return
		john.buttons = buttons
		lab_run(lab, 40)
		there := server_of(lab, john)
		ahead := utils.length(client_me(john).body.pos - there.body.pos)
		lab_expect(lab, ahead > 3, "%v: John is ahead of the server (%.0f units)", buttons, ahead)
		game.apply_ruling(&lab.sv.game.world, &lab.sv.game.resources, game.Kill{target = john.line.slot, killer = john.line.slot, respawn = 600})
		was, most, dead := hips(john, john), f32(0), 0
		for _ in 0 ..< 40 {
			lab_tick(lab)
			now := hips(john, john)
			most = max(most, utils.length(now - was))
			was = now
			if client_me(john).vitals.dead do dead += 1
		}
		lab_expect(lab, dead > 20, "%v: John hears of the death", buttons)
		lab_expect(lab, most < 10, "%v: John's body moves %.0f units in one frame", buttons, most)
	}
}

// The ping risen under a player: the others are guessed at for a moment, not for seconds.
@(test)
r19_view_follows_a_risen_ping :: proc(t: ^testing.T) {
	if !NETLAB_KNOWN do return
	for to in ([?]nettrace.Fake_Line{{delay = 3}, {delay = 5}, {delay = 7}}) {
		lab := lab_open(t, {delay = 1}, note = fmt.tprintf("to %d", to.delay))
		defer lab_close(lab)
		john, kate, ok := lab_duel(lab)
		if !lab_expect(lab, ok, "both in") do return
		line_all(lab, to)
		guessed := 0
		for i in 0 ..< 400 {
			kate.buttons = {.Right} if (i / 23) % 2 == 0 else {.Left}
			lab_tick(lab)
			if john.line.stream.newest < john.world.world.tick - 1 do guessed += 1
		}
		lab_expect(lab, guessed <= 30, "to a delay of %d: John guesses for %d ticks", to.delay, guessed)
		lab_expect(lab, john.line.stream.newest - (john.world.world.tick - 1) <= 1, "and shows Kate no later than it could")
	}
}

// A gun flashes on another's screen for its own shots alone, not for a grenade its holder
// throws; and one thrown as it fires takes nothing from its flash and bang.
@(test)
r22_a_throw_is_no_gunfire :: proc(t: ^testing.T) {
	if !NETLAB_KNOWN do return
	for firing in ([?]bool{false, true}) {
		lab := lab_open(t, {delay = 4, jitter = 1}, note = "firing too" if firing else "a grenade alone")
		defer lab_close(lab)
		john, kate, ok := lab_duel(lab)
		if !lab_expect(lab, ok, "both in") do return
		thrown, flashes, bangs: [2]int // on John's screen, and Kate's
		for tick in 0 ..< 150 {
			john.aim = client_me(john).body.pos + {300, -300}
			john.buttons = {}
			if tick < 60 do john.buttons = {.Throw, .Fire} if firing else {.Throw}
			lab_tick(lab)
			for c, k in ([?]^Lab_Client{john, kate}) {
				if c.world.world.soldiers[john.line.slot].arsenal.fired do flashes[k] += 1
				for event in sa.slice(&c.world.output.events) do if e, is_fired := event.(game.Fired); is_fired && e.soldier == john.line.slot {
					if e.weapon == .Frag_Grenade do thrown[k] += 1
					else do bangs[k] += 1
				}
			}
		}
		lab_note(lab, "flashes %v, bangs %v, throws %v, on John's screen and Kate's", flashes, bangs, thrown)
		lab_expect(lab, thrown[0] > 0 && thrown[1] == thrown[0], "every throw is heard on both screens (%v)", thrown)
		lab_expect(lab, (bangs[0] > 0) == firing, "the gun fires only if asked to")
		lab_expect(lab, flashes[1] == flashes[0], "the gun flashes %d times on John's own screen, %d on Kate's", flashes[0], flashes[1])
		lab_expect(lab, bangs[1] == bangs[0], "it bangs %d times on John's own screen, %d on Kate's", bangs[0], bangs[1])
	}
}
