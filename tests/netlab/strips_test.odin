package netlab_test

import "core:fmt"
import "core:testing"

import "../../apps/server"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"

// What a ping of 150 looks like, a scene a test, each told in one picture of its key frames
// (strip.odin): the faults known, a line that goes out, and what two players do to the same
// thing at once. They hold the scene to playing out and no more, so they pass however well
// the netcode does; how well is in the picture and its measures.
//
//   scripts/netcode-strips.sh
//
// How to write one is in docs/netcode-strips.md.
//
// Nothing said in them may go wrong as the netcode changes. A frame's caption is what the test
// had a player do, or how long ago, or else what was just seen to happen on a side, said only when
// it does; the lines about a scene are what is set up, never what comes of it or how the netcode
// goes about it. What came of it is for strip_cell and strip_found, from what was measured.

PING_150 :: nettrace.Fake_Line{delay = 4, jitter = 1}
PING_33 :: nettrace.Fake_Line{delay = 1}
OUT_FOR :: 36 // ticks a line is out: 600 ms

// Where the scenes are played: the low ground in the middle of ctf_Mint, as it ships. Level
// within 3 units from 0 to 528 along the stage, with nothing drawn before it or in the way.
@(private = "file")
MAP :: "ctf_Mint"
@(private = "file")
STAGE :: utils.Vec2{-200, 236} // a player's height over the ground, which is at 256 to 259

@(private = "file")
NEAR :: f32(40)     // units: an explosion further from the server's is elsewhere
@(private = "file")
AT_ONCE :: 3        // ticks: what a player does shows by then, or is late

// Two on the stage, `at` along it, on a ping of 150, or the second on `second`.
@(private = "file")
stage :: proc(t: ^testing.T, at: [2]f32, guns := [2]res.Weapon{.AK74, .AK74}, second := PING_150, loc := #caller_location) -> (lab: ^Lab, john, kate: ^Lab_Client, ok: bool) {
	lab = lab_open(t, PING_150, map_name = MAP, loc = loc)
	john, kate, ok = lab_duel(lab, {STAGE + {at[0], 0}, STAGE + {at[1], 0}}, guns, second)
	lab_expect(lab, ok, "both in")
	return
}

@(private = "file")
rows :: proc(s: ^Strip, john, kate: string) {
	strip_row(s, 1, john)
	strip_row(s, 0, "The server, which decides")
	strip_row(s, 2, kate)
}

// Where `whom` is drawn on `on`'s screen.
@(private = "file")
drawn :: proc(on, whom: ^Lab_Client) -> utils.Vec2 {
	return on.world.world.soldiers[whom.line.slot].body.pos + on.line.stream.blend[whom.line.slot]
}

// How far that is from where `whom` is on its own.
@(private = "file")
gap :: proc(on, whom: ^Lab_Client) -> f32 {
	return utils.length(drawn(on, whom) - client_me(whom).body.pos)
}

@(private = "file")
flying :: proc(g: ^game.Game, owner: ^Lab_Client, style: game.Bullet_Style) -> (at: utils.Vec2, ok: bool) {
	for &b in g.world.bullets do if b.active && b.owner == owner.line.slot && b.style == style do return b.pos, true
	return
}

// Whether something went off on the side in the tick just run.
@(private = "file")
went_off :: proc(s: ^Strip, side: int) -> bool {
	_, ok := strip_blast(s, side, int(s.lab.net.now))
	return ok
}

@(private = "file")
now_of :: proc(s: ^Strip) -> int {return int(s.lab.net.now) - s.zero}

// The hits on a side since the strip's beginning, and the damage.
@(private = "file")
hits_of :: proc(s: ^Strip, side: int) -> (hits: int, damage: f32) {
	for b in s.lab.trace.blows do if b.side == side {
		hits += 1
		damage += b.amount
	}
	return
}

// What `side` saw of an explosion of `weapon`, against the server's.
@(private = "file")
blasts_found :: proc(s: ^Strip, side: int, who: string, what: string, weapon: res.Weapon) {
	find :: proc(s: ^Strip, side: int, weapon: res.Weapon) -> (Strip_Blast, bool) {
		for b in s.blasts do if b.side == side && b.weapon == weapon do return b, true
		return {}, false
	}
	real, went := find(s, 0, weapon)
	seen, shown := find(s, side, weapon)
	if !went || !shown {
		strip_found(s, .bad if went != shown else .plain, "%s: the %s %s", who, what, "explodes though the server's never does" if shown else "never explodes here, though it does on the server" if went else "never explodes")
		return
	}
	away := utils.length(seen.pos - real.pos)
	early := real.tick - seen.tick
	strip_found(s, .bad if away > NEAR || early > 10 else .good, "%s: the %s explodes %.0f units from where it does on the server, %d ms %s", who, what, away, strip_ms(abs(early)), "earlier" if early > 0 else "later")
}

// ---------------------------------------------------------------------------------
// The faults known

@(test)
bug_01_invisible_grenade :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {70, 10})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "A grenade thrown as someone runs past", "Both on a ping of 150. John throws a grenade to the right just as Kate runs past John.")
	defer strip_close(&s)
	strip_show(&s, .shots)
	rows(&s, "The screen of John (red), who throws", "The screen of Kate (blue), who runs past")
	THROW :: 24
	thrown := 0
	for tick in 0 ..< 300 {
		if tick == THROW + 14 do strip_begin(&s)
		john.aim = client_me(john).body.pos + {150, 0}
		john.buttons = {.Throw} if tick >= THROW && tick < THROW + 30 else {}
		kate.aim = client_me(kate).body.pos + {300, -10}
		kate.buttons = {.Right}
		strip_tick(&s)
		if _, up := flying(john.world, john, .Frag_Grenade); up && thrown == 0 {
			thrown = tick
			strip_key(&s, "The grenade leaves John's hand")
		}
		if went_off(&s, 2) do strip_key(&s, "It explodes on Kate's screen")
		if thrown > 0 && tick == thrown + 22 {
			strip_key(&s, "%d ms after the throw", strip_ms(22))
			_, real := flying(lab.sv.game, john, .Frag_Grenade)
			_, shown := flying(kate.world, john, .Frag_Grenade)
			if real do strip_cell(&s, 2, .good if shown else .bad, "The grenade is here" if shown else "A live grenade is flying here, and Kate can't see it")
		}
		if went_off(&s, 0) do strip_key(&s, "It explodes on the server")
		if real, went := strip_blast(&s, 0); went && int(lab.net.now) == real.tick + 14 do break
	}
	strip_key(&s, "A moment after")
	_, went := strip_blast(&s, 0)
	lab_expect(lab, went, "the grenade goes off")
	blasts_found(&s, 1, "John's screen", "grenade", .Frag_Grenade)
	blasts_found(&s, 2, "Kate's screen", "grenade", .Frag_Grenade)
	if _, damage := hits_of(&s, 0); damage > 0 do strip_found(&s, .plain, "The server's explosion does %.0f damage to Kate%s", damage, ", and kills" if server_of(lab, kate).vitals.dead else "")
}

@(test)
bug_02_early_m79 :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {70, 10}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "An M79 round fired as someone runs past", "Both on a ping of 150. John fires an M79 to the right just as Kate runs past John.")
	defer strip_close(&s)
	strip_show(&s, .shots)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who runs past")
	BEHIND :: 22 // units Kate still has to go, as John sees it, when John fires: nearer, and the gun is swung instead
	fire := max(int)
	for tick in 0 ..< 400 {
		behind := client_me(john).body.pos.x - drawn(john, kate).x
		if s.zero == 0 && behind < BEHIND + 18 do strip_begin(&s)
		if fire == max(int) && behind < BEHIND do fire = tick
		john.aim = client_me(john).body.pos + {150, -20}
		john.buttons = {.Fire} if tick >= fire && tick < fire + 3 else {}
		kate.aim = client_me(kate).body.pos + {300, -10}
		kate.buttons = {.Right}
		strip_tick(&s)
		if tick == fire do strip_key(&s, "John fires")
		if went_off(&s, 2) do strip_key(&s, "It explodes on Kate's screen")
		if fire < tick && tick == fire + 20 do strip_key(&s, "%d ms after the shot", strip_ms(20))
		if went_off(&s, 0) do strip_key(&s, "It explodes on the server")
		if went_off(&s, 1) do strip_key(&s, "It explodes on John's screen")
		if len(s.blasts) == 3 do break
	}
	_, went := strip_blast(&s, 0)
	lab_expect(lab, went, "the round goes off")
	blasts_found(&s, 1, "John's screen", "round", .M79)
	blasts_found(&s, 2, "Kate's screen", "round", .M79)
}

// The round meets the ground and Kate in one tick.
@(test)
bug_03_double_blast :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 156}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "An M79 round at the feet", "Both on a ping of 150. John fires a single round at Kate's feet. One round should explode once.")
	defer strip_close(&s)
	strip_show(&s, .health)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who it is fired at")
	john.aim = client_me(kate).body.pos
	strip_run(&s, 10)
	strip_begin(&s)
	for tick in 1 ..= 45 {
		john.buttons = {.Fire} if tick < 4 else {}
		strip_tick(&s)
		if tick == 2 do strip_key(&s, "John has fired")
		for who, side in ([3]string{"the server", "John's screen", "Kate's screen"}) do if went_off(&s, side) {
			strip_key(&s, "It explodes on %s", who)
		}
	}
	strip_key(&s, "%d ms after the shot", strip_ms(44))
	for who, side in ([3]string{"The server", "John's screen", "Kate's screen"}) {
		count := 0
		for b in s.blasts do if b.side == side do count += 1
		strip_found(&s, .good if count == 1 else .bad, "%s: %d explosion%s of the one round", who, count, "" if count == 1 else "s")
	}
	splash := ""
	for b in lab.trace.blows do if b.side == 0 && b.amount < 1000 do splash = fmt.tprintf("%s%s%.0f", splash, " and " if splash != "" else "", b.amount)
	strip_found(&s, .plain, "Damage by the blast on the server: %s", splash)
	lab_expect(lab, len(s.blasts) > 0, "the round goes off")
}

// ---------------------------------------------------------------------------------
// The line out

// The server has Kate stand still while Kate's packets are late, and move all of their way in the
// tick they come. John's screen goes on from the tick before with a tick's way, so in that one
// tick the two have Kate in different places, and John's shot meets Kate in only one of them.
@(test)
bug_04_hit_not_counted :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 190}, {.Ruger77, .AK74})
	defer lab_close(lab)
	if !ok do return
	LATE :: 8 // ticks of Kate's packets that come at once: with 6 to 9 the shot passes Kate
	s := strip_open(lab, "A hit as late packets come", "Both on a ping of 150. Kate jumps, and some of Kate's packets come late, all at once. John fires a Ruger 77 at Kate, to hit in that very tick on John's screen.")
	defer strip_close(&s)
	strip_show(&s, .shots, .health)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who jumps")
	strip_run(&s, 30)
	strip_begin(&s)
	strip_view(&s, STAGE + {125, -20}, 190)
	JUMP, HELD :: 6, 12
	FLIGHT :: 4 // ticks from the shot to Kate
	line := lab.net.conns[kate.id].lines[.Up]
	stream := &lab.sv.streams[kate.line.slot]
	bunch: u32 // the server's tick they came in
	there: utils.Vec2 // and where it had Kate at its end
	fired, hit_at, heard := 0, 0, 0
	apart: f32
	for tick in 1 ..= 160 {
		kate.buttons = {.Jump} if tick >= JUMP && tick < JUMP + 30 else {}
		kate.aim = client_me(kate).body.pos + {-300, -8}
		lab.net.conns[kate.id].lines[.Up] = {delay = line.delay + u32(HELD + LATE - tick)} if tick >= HELD && tick < HELD + LATE else line
		john.aim = drawn(john, kate) + {0, -6} // over the ground, which it would bounce off
		if fired == 0 && bunch > 0 && john.world.world.tick + FLIGHT >= bunch do fired = tick
		john.buttons = {.Fire} if fired > 0 && tick < fired + 3 else {}
		newest := stream.newest
		strip_tick(&s)
		if tick == JUMP do strip_key(&s, "Kate jumps")
		if bunch == 0 && tick > HELD && stream.newest - newest > LATE / 2 {
			bunch = lab.sv.game.world.tick
			there = server_of(lab, kate).body.pos
			strip_key(&s, "%d ms of Kate's packets come to the server at once", strip_ms(int(stream.newest - newest)))
		}
		if tick == fired do strip_key(&s, "John fires")
		if hits, _ := hits_of(&s, 1); hit_at == 0 && hits > 0 {
			hit_at = tick
			strip_key(&s, "The shot hits Kate on John's screen")
			if john.world.world.tick == bunch do apart = utils.length(john.world.world.soldiers[kate.line.slot].body.pos - there)
		}
		if _, flies := flying(lab.sv.game, john, .Plain); heard == 0 && flies {
			heard = tick
			strip_key(&s, "The server has the shot, %d ms after John fired", strip_ms(tick - fired))
		}
		if fired > 0 && tick == fired + 40 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, fired > 0, "John fires")
	seen, _ := hits_of(&s, 1)
	hits, damage := hits_of(&s, 0)
	strip_found(&s, .plain if seen == 0 else .good if hits >= seen else .bad, "%d of John's %d hits count, for %.0f damage", hits, seen, damage)
	if apart > 0 do strip_found(&s, .bad if apart > 5 else .good, "In the tick of the hit, John's screen has Kate %.0f units from where the server had Kate in that tick", apart)
}

// As bug_04, with a round that flies for longer: Kate's late packets are timed to come in the very
// tick the round meets Kate on John's screen.
@(test)
bug_05_explosion_elsewhere :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 220}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "An M79 round as late packets come", "Both on a ping of 150. John fires an M79 at Kate, who jumps. Some of Kate's packets come late, all at once, just as the round gets to Kate on John's screen.")
	defer strip_close(&s)
	strip_show(&s, .shots, .health)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who jumps")
	strip_run(&s, 30)
	strip_begin(&s)
	strip_view(&s, STAGE + {195, -30}, 330)
	LATE :: 8 // ticks of Kate's packets that come at once
	JUMP, FIRE :: 6, 13
	FLIGHT :: 16 // ticks from the shot to Kate
	line := lab.net.conns[kate.id].lines[.Up]
	stream := &lab.sv.streams[kate.line.slot]
	meets: u32 // the tick the round meets Kate in, on John's screen
	came := false
	end := 0
	for tick in 1 ..= 200 {
		kate.buttons = {.Jump} if tick >= JUMP && tick < JUMP + 30 else {}
		kate.aim = client_me(kate).body.pos + {-300, -8}
		john.aim = drawn(john, kate) + {0, -24}
		john.buttons = {.Fire} if tick >= FIRE && tick < FIRE + 3 else {}
		if tick == FIRE do meets = john.world.world.tick + FLIGHT
		// what is said now is heard two ticks on and the line's delay
		left := int(meets) - int(lab.sv.game.world.tick) - 2
		held := meets > 0 && left >= int(line.delay) && left <= int(line.delay) + LATE
		lab.net.conns[kate.id].lines[.Up] = {delay = u32(left)} if held else line
		newest := stream.newest
		strip_tick(&s)
		if tick == JUMP do strip_key(&s, "Kate jumps")
		if tick == FIRE do strip_key(&s, "John fires")
		if !came && stream.newest - newest > LATE / 2 {
			came = true
			strip_key(&s, "%d ms of Kate's packets come to the server at once", strip_ms(int(stream.newest - newest)))
		}
		for name, side in ([3]string{"the server", "John's screen", "Kate's screen"}) do if went_off(&s, side) {
			strip_key(&s, "The round explodes on %s", name)
			if side == 0 || end == 0 do end = tick + 40
		}
		if end > 0 && tick == end do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, len(s.blasts) > 0, "the round explodes")
	blasts_found(&s, 1, "John's screen", "round", .M79)
	blasts_found(&s, 2, "Kate's screen", "round", .M79)
	_, on_screen := hits_of(&s, 1)
	_, real := hits_of(&s, 0)
	strip_found(&s, .bad if on_screen > 0 && real == 0 else .plain, "It does %.0f damage to Kate on John's screen, and %.0f on the server", on_screen, real)
}

@(test)
loss_01_turn_while_out :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {110, 320})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Turning round while the line is out", "Both on a ping of 150. John runs right; no packet of John's gets through for 600 ms, and in that time John turns and runs left.")
	defer strip_close(&s)
	strip_show(&s, .truth)
	rows(&s, "The screen of John (red), whose line goes out", "The screen of Kate (blue), who watches")
	john.aim, kate.aim = client_me(john).body.pos + {300, 0}, client_me(john).body.pos
	john.buttons = {.Right}
	strip_run(&s, 24)
	strip_begin(&s)
	strip_line_out(&s, john, PING_150, true)
	TURN :: 7
	worst, step := f32(0), f32(0)
	was := drawn(kate, john)
	for tick in 1 ..= OUT_FOR + 40 {
		if tick == TURN do john.buttons = {.Left}
		if tick == OUT_FOR do strip_line_out(&s, john, PING_150, false)
		strip_tick(&s)
		worst = max(worst, gap(kate, john))
		moved := utils.length(drawn(kate, john) - was)
		was = drawn(kate, john)
		if moved > 7 && step <= 7 do strip_key(&s, "John jumps on Kate's screen")
		step = max(step, moved)
		switch tick {
		case TURN - 1:     strip_key(&s, "The line has just gone out. John is about to turn round")
		case TURN + 12:    strip_key(&s, "John turned round 200 ms ago")
		case OUT_FOR - 1:  strip_key(&s, "The line is about to come back")
		case OUT_FOR + 15: strip_key(&s, "%d ms after it is back", strip_ms(15))
		case OUT_FOR + 40: strip_key(&s, "%d ms after it is back", strip_ms(40))
		}
		if s.key == int(lab.net.now) do strip_cell(&s, 2, .bad if gap(kate, john) > 40 else .plain, "John is drawn %.0f units from where John is", gap(kate, john))
	}
	strip_found(&s, .bad if worst > 40 else .good, "Kate's screen has John up to %.0f units from where John is", worst)
	strip_found(&s, .bad if step > 7 else .good, "John jumps up to %.0f units in one frame on Kate's screen; a run is 3", step)
}

@(test)
loss_02_shoot_while_out :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 200})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Shooting while the line is out", "Both on a ping of 150. No packet of John's gets through for 600 ms, and John fires at Kate through it.")
	defer strip_close(&s)
	strip_show(&s, .shots, .health)
	rows(&s, "The screen of John (red), whose line goes out", "The screen of Kate (blue), who is shot at")
	strip_begin(&s)
	strip_line_out(&s, john, PING_150, true)
	health, drop, lowest := client_me(kate).vitals.health, f32(0), f32(game.DEFAULT_HEALTH)
	told, told_two := false, false
	for tick in 1 ..= OUT_FOR + 30 {
		aim_at(john, kate)
		john.aim.y -= 6
		john.buttons = {.Fire} if tick < 32 else {}
		if tick == OUT_FOR do strip_line_out(&s, john, PING_150, false)
		strip_tick(&s)
		drop = max(drop, health - client_me(kate).vitals.health)
		health = client_me(kate).vitals.health
		lowest = min(lowest, health)
		switch tick {
		case 6:           strip_key(&s, "John opens fire")
		case OUT_FOR - 1: strip_key(&s, "The line is about to come back")
		case OUT_FOR + 30: strip_key(&s, "%d ms after it is back", strip_ms(30))
		}
		if hits, _ := hits_of(&s, 0); hits > 0 && !told {
			told = true
			strip_key(&s, "The server counts the first hit")
		}
		if health < game.DEFAULT_HEALTH && !told_two {
			told_two = true
			strip_key(&s, "Kate's health drops on Kate's screen")
		}
	}
	mine, _ := hits_of(&s, 1)
	counted, _ := hits_of(&s, 0)
	lab_expect(lab, mine > 0, "John hit")
	strip_found(&s, .good if counted == mine else .bad, "%d of John's %d hits count", counted, mine)
	strip_found(&s, .bad if drop > 30 else .good, "Kate's screen takes up to %.0f health off Kate in one frame", drop)
	left := server_of(lab, kate).vitals.health
	strip_found(&s, .bad if lowest < left - 1 else .good, "Kate's health shows as low as %.0f on the way; the server never has it under %.0f", lowest, left)
}

@(test)
loss_03_grenade_while_out :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 210})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Throwing a grenade while the line is out", "Both on a ping of 150. No packet of John's gets through for 600 ms, and in that time John throws a grenade at Kate.")
	defer strip_close(&s)
	strip_show(&s, .shots, .health)
	rows(&s, "The screen of John (red), whose line goes out", "The screen of Kate (blue), who it is thrown at")
	strip_begin(&s)
	strip_line_out(&s, john, PING_150, true)
	thrown, seen, over := 0, 0, 0
	first: utils.Vec2
	for tick in 1 ..= 120 {
		john.aim = client_me(john).body.pos + {150, -30}
		john.buttons = {.Throw} if tick < 24 else {}
		if tick == OUT_FOR do strip_line_out(&s, john, PING_150, false)
		strip_tick(&s)
		if _, up := flying(john.world, john, .Frag_Grenade); up && thrown == 0 {
			thrown = tick
			strip_key(&s, "The grenade leaves John's hand")
		}
		if tick == OUT_FOR - 1 do strip_key(&s, "The line is about to come back")
		if at, up := flying(kate.world, john, .Frag_Grenade); up && seen == 0 {
			seen, first = tick, at
			strip_key(&s, "Kate sees it for the first time")
		}
		if went_off(&s, 0) do strip_key(&s, "It explodes on the server")
		if went_off(&s, 2) {
			over = tick
			strip_key(&s, "It explodes on Kate's screen")
		}
		if over > 0 && tick == over + 12 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, thrown > 0, "the grenade is thrown")
	if over == 0 && seen == 0 do strip_found(&s, .plain, "Kate never sees the grenade, nor does it explode there")
	else if seen > 0 do strip_found(&s, .bad if over - seen < 15 else .good, "Kate sees the grenade for %d ms before it explodes; John saw it for %d ms", strip_ms(over - seen), strip_ms(over - thrown))
	else do strip_found(&s, .bad, "Kate never sees the grenade")
	blasts_found(&s, 1, "John's screen", "grenade", .Frag_Grenade)
	blasts_found(&s, 2, "Kate's screen", "grenade", .Frag_Grenade)
}

// ---------------------------------------------------------------------------------
// The M79

@(test)
push_01_m79_sets_off_grenade :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {80, 240}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "An M79 round next to a flying grenade", "Both on a ping of 150. Kate throws a grenade at John, who fires an M79 at the ground under it. A blast sets off any grenade within 50 units.")
	defer strip_close(&s)
	strip_show(&s, .shots, .blasts)
	rows(&s, "The screen of John (red), who fires the M79", "The screen of Kate (blue), who threw the grenade")
	strip_begin(&s)
	FIRE :: 34 // the round lands as the grenade passes over
	names := [3]string{"the server", "John's screen", "Kate's screen"}
	m79 := 0
	last := 0
	for tick in 1 ..= 260 {
		kate.aim = client_me(kate).body.pos + {-150, -10}
		kate.buttons = {.Throw} if tick < 24 else {}
		john.aim = STAGE + {150, 26}
		john.buttons = {.Fire} if tick >= FIRE && tick < FIRE + 3 else {}
		strip_tick(&s)
		if tick == FIRE do strip_key(&s, "John fires")
		for side in 0 ..< 3 {
			round, grenade: bool
			for x in s.blasts do if x.side == side && x.tick == int(lab.net.now) do switch x.weapon == .M79 {
			case true:  round = true
			case false: grenade = true
			}
			if !round && !grenade do continue
			strip_key(&s, "%s on %s", "The round and the grenade explode" if round && grenade else "The round explodes" if round else "The grenade explodes", names[side])
			if round do m79 = max(m79, tick)
			last = tick
		}
		if m79 > 0 && tick == m79 + 14 {
			strip_key(&s, "A moment after")
			at: [3]bool
			for g, side in ([3]^game.Game{lab.sv.game, john.world, kate.world}) do _, at[side] = flying(g, kate, .Frag_Grenade)
			for side in 1 ..= 2 do if at[side] != at[0] do strip_cell(&s, side, .bad, "The grenade is gone here, and still live on the server" if at[0] else "The grenade is still here, and gone on the server")
			if at == {} do break
		}
		frags := 0
		for b in s.blasts do if b.weapon == .Frag_Grenade do frags |= 1 << uint(b.side)
		if m79 > 0 && tick > m79 + 14 && tick > last + 8 && frags != 0 && frags & 1 != 0 do break
	}
	lab_expect(lab, m79 > 0, "the round goes off")
	at_once := false
	for a in s.blasts do for b in s.blasts do at_once |= a.side == 0 && b.side == 0 && a.weapon == .M79 && b.weapon == .Frag_Grenade && a.tick == b.tick
	lab_expect(lab, at_once, "the round sets the grenade off on the server")
	blasts_found(&s, 1, "John's screen", "grenade", .Frag_Grenade)
	blasts_found(&s, 2, "Kate's screen", "grenade", .Frag_Grenade)
}

@(test)
push_02_m79 :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 180}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Thrown by an M79 round", "Both on a ping of 150. John fires at the ground beside Kate, for the blast to throw Kate back.")
	defer strip_close(&s)
	strip_show(&s, .truth)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who stands beside it")
	john.aim = client_me(kate).body.pos + {-26, 3}
	strip_run(&s, 10)
	strip_begin(&s)
	began := client_me(kate).body.pos
	felt, worst, back := 0, f32(0), f32(0)
	far := drawn(john, kate).x
	blast := 0
	pulled := false
	for tick in 1 ..= 90 {
		john.buttons = {.Fire} if tick < 4 else {}
		strip_tick(&s)
		if tick == 2 do strip_key(&s, "John has fired")
		if went_off(&s, 1) {
			strip_key(&s, "It explodes on John's screen")
			if blast == 0 do blast = tick
		}
		if felt == 0 && utils.length(client_me(kate).body.pos - began) > 2 {
			felt = tick
			strip_key(&s, "Kate is thrown on Kate's own screen")
		}
		x := drawn(john, kate).x
		far = max(far, x)
		if far - x > back {
			back = far - x
			if back > 4 && !pulled {
				pulled = true
				strip_key(&s, "Kate is pulled back on John's screen")
			}
		}
		worst = max(worst, gap(john, kate))
		if blast > 0 && tick == blast + 24 do strip_key(&s, "%d ms after the explosion on John's screen", strip_ms(24))
		if tick == 90 do strip_key(&s, "%d ms after the shot", strip_ms(89))
		if s.key == int(lab.net.now) do strip_cell(&s, 1, .bad if gap(john, kate) > 40 else .plain, "Kate is drawn %.0f units from where Kate is", gap(john, kate))
	}
	lab_expect(lab, blast > 0 && felt > 0, "Kate is thrown")
	strip_found(&s, .plain, "Kate is thrown, on Kate's own screen, %d ms %s John sees the explosion", strip_ms(abs(felt - blast)), "before" if felt < blast else "after")
	strip_found(&s, .bad if back > 4 else .good, "John's screen pulls Kate back by %.0f units on the way", back)
	strip_found(&s, .bad if worst > 40 else .good, "John's screen has Kate up to %.0f units from where Kate is", worst)
}

// ---------------------------------------------------------------------------------
// The same thing, wanted by two

@(private = "file")
Racer :: struct {
	touched: int,    // the tick it is on the thing, on its own screen
	shown:   [2]int, // and that its screen has it John's and Kate's
}

// John on a ping of 150 and Kate on 33 run at a thing on the ground, and are on it at about
// the same time, each on its own screen. They wait `wait` ticks before they run. `mine` says whether a machine has it that it is a soldier's.
@(private = "file")
race :: proc(s: ^Strip, john, kate: ^Lab_Client, id: game.Thing_Id, what: string, reach: f32, wait: [2]int, mine: proc(g: ^game.Game, id: game.Thing_Id, who: ^Lab_Client) -> bool) -> (winner: int) {
	lab := s.lab
	pair := [2]^Lab_Client{john, kate}
	names := [2]string{"John", "Kate"}
	racers: [2]Racer
	last := 0
	winner = -1
	for tick in 1 ..= 140 {
		john.buttons = {.Right} if tick > wait[0] && racers[0].touched == 0 else {}
		kate.buttons = {.Left} if tick > wait[1] && racers[1].touched == 0 else {}
		strip_tick(s)
		for c, i in pair {
			r := &racers[i]
			thing := &c.world.world.things[id]
			if r.touched == 0 && (mine(c.world, id, c) || thing.kind != .None && within(thing, client_me(c).body.pos) < reach) { // given at once, it may be gone already
				r.touched = tick
				strip_key(s, "%s is on the %s, on %s's screen", names[i], what, names[i])
			}
		}
		if winner < 0 do for c, i in pair do if mine(lab.sv.game, id, c) {
			winner = i
			strip_key(s, "The server rules for %s", names[i])
		}
		for c, i in pair do for who, k in pair do if racers[i].shown[k] == 0 && mine(c.world, id, who) {
			racers[i].shown[k], last = tick, tick
			strip_key(s, "%s's screen gives it to %s", names[i], names[k])
		}
		if winner >= 0 && racers[0].shown[winner] > 0 && racers[1].shown[winner] > 0 && tick == last + 15 do break
	}
	if !lab_expect(lab, winner >= 0, "someone gets it") do return
	strip_key(s, "A moment after")
	a, b := racers[0].touched, racers[1].touched
	if a > 0 && b > 0 do strip_found(s, .plain, "John was on it %d ms %s Kate, each on their own screen", strip_ms(abs(b - a)), "before" if b >= a else "after")
	else if a > 0 || b > 0 do strip_found(s, .plain, "Only %s was on it, on their own screen", names[0 if a > 0 else 1])
	ahead := 0 if a > 0 && (b == 0 || a <= b) else 1
	strip_found(s, .good if winner == ahead else .bad, "The server rules for %s", names[winner])
	for r, i in racers {
		if wrong := r.shown[1 - winner]; wrong > 0 do strip_found(s, .bad, "%s's screen had given it to %s", names[i], names[1 - winner])
		first := min(r.shown[0] if r.shown[0] > 0 else max(int), r.shown[1] if r.shown[1] > 0 else max(int))
		if r.touched == 0 || first < r.touched || first == max(int) do continue
		strip_found(s, .bad if first - r.touched > AT_ONCE else .good, "%s stands on it for %d ms before %s's screen gives it to anyone", names[i], strip_ms(first - r.touched), names[i])
	}
	return
}

// How near a soldier at `pos` is to the thing, as the game measures it.
@(private = "file")
within :: proc(thing: ^game.Thing, pos: utils.Vec2) -> f32 {
	return min(utils.length((thing.points[0] + thing.points[1]) / 2 - pos), utils.length(thing.points[0] - pos), utils.length(thing.points[1] - pos))
}

@(test)
race_01_medkit :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 200}, second = PING_33)
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Two run for one medkit", "John is on a ping of 150 and Kate on 33, both wounded, with a medkit between them.")
	defer strip_close(&s)
	strip_show(&s, .health)
	rows(&s, "The screen of John (red)", "The screen of Kate (blue)")
	for c in ([?]^Lab_Client{john, kate}) do server_of(lab, c).vitals.health = 40
	id, _ := game.thing_create(&lab.sv.game.world, &lab.sv.game.resources, .Medical_Kit, STAGE + {130, 0})
	strip_run(&s, 90)
	strip_begin(&s)
	race(&s, john, kate, id, "medkit", 12, {2, 0}, proc(g: ^game.Game, id: game.Thing_Id, who: ^Lab_Client) -> bool {
		return g.world.soldiers[who.line.slot].vitals.health > 100
	})
}

@(test)
race_02_gun :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 200}, second = PING_33)
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Two run for one gun", "John is on a ping of 150 and Kate on 33, both empty-handed, with a Barrett on the ground between them.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red)", "The screen of Kate (blue)")
	for c in ([?]^Lab_Client{john, kate}) do for soldier in sides_of(lab, c) do soldier.arsenal.primary = game.weapon_state(&lab.sv.game.resources, .Punch)
	id, _ := game.thing_create(&lab.sv.game.world, &lab.sv.game.resources, .Weapon, STAGE + {130, 0}, .Barrett)
	strip_run(&s, 90)
	strip_begin(&s)
	race(&s, john, kate, id, "gun", 10, {0, 2}, proc(g: ^game.Game, id: game.Thing_Id, who: ^Lab_Client) -> bool {
		return g.world.soldiers[who.line.slot].arsenal.primary.weapon == .Barrett
	})
}

@(private = "file")
flag_of :: proc(g: ^game.Game, kind: game.Thing_Kind) -> game.Thing_Id {
	for thing, i in g.world.things do if thing.kind == kind do return game.Thing_Id(i)
	return 0
}

// The flag loose at `at` on the server, for the others to hear of.
@(private = "file")
flag_put :: proc(lab: ^Lab, kind: game.Thing_Kind, at: utils.Vec2) -> game.Thing_Id {
	id := flag_of(lab.sv.game, kind)
	thing := &lab.sv.game.world.things[id]
	by := at - thing.points[0]
	for k in 0 ..< thing.point_count {
		thing.points[k] += by
		thing.old_points[k] = thing.points[k]
	}
	thing.resting = false
	return id
}

@(private = "file")
holds :: proc(g: ^game.Game, id: game.Thing_Id, who: ^Lab_Client) -> bool {
	holder, held := g.world.things[id].holder.?
	return held && holder == who.line.slot
}

@(test)
race_03_flag :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 200}, second = PING_33)
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Two run for one flag", "Kate's flag lies between them. John, on a ping of 150, would grab it, and Kate, on 33, would send it home.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red)", "The screen of Kate (blue)")
	id := flag_put(lab, .Bravo_Flag, STAGE + {130, 0})
	strip_run(&s, 90)
	strip_begin(&s)
	strip_view(&s, STAGE + {130, -4}, 190) // not where the flag goes home to
	race(&s, john, kate, id, "flag", 19, {5, 0}, proc(g: ^game.Game, id: game.Thing_Id, who: ^Lab_Client) -> bool {
		if who.id == 0 do return holds(g, id, who)
		return g.world.things[id].holder == nil && g.world.things[id].in_base
	})
}

// More than a flag moves in a tick as it is thrown, in units: past it, it jumps.
@(private = "file")
FLAG_JUMP :: 10

@(test)
other_01_flag_throw :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {40, 420})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Throwing a flag", "Both on a ping of 150. John runs with a flag and throws it.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who throws the flag", "The screen of Kate (blue), who watches")
	id := flag_put(lab, .Bravo_Flag, STAGE + {100, 0})
	run :: proc(s: ^Strip, john: ^Lab_Client, throw: bool) {
		john.buttons = {.Right, .Flag_Throw} if throw else {.Right}
		john.aim = client_me(john).body.pos + {150, -30}
		strip_tick(s)
	}
	for _ in 0 ..< 240 {
		if holds(john.world, id, john) && holds(kate.world, id, john) do break
		run(&s, john, false)
	}
	lab_expect(lab, holds(john.world, id, john) && holds(kate.world, id, john), "John has the flag")
	for _ in 0 ..< 10 do run(&s, john, false)
	strip_begin(&s)
	THROW :: 12
	names := [3]string{"the server", "John's screen", "Kate's screen"}
	was: [3]utils.Vec2
	gone: [3]int
	jump: [3]f32
	last := 0
	for tick in 1 ..= 120 {
		run(&s, john, tick >= THROW && tick < THROW + 4)
		if tick == THROW do strip_key(&s, "John presses throw")
		left: [3]bool
		for g, side in ([3]^game.Game{lab.sv.game, john.world, kate.world}) {
			at := g.world.things[id].points[0]
			if tick > THROW && gone[side] == 0 && !holds(g, id, john) {
				gone[side], jump[side], left[side] = tick, utils.length(at - was[side]), true
				last = tick
			}
			was[side] = at
		}
		if left != {} {
			if left[1] {
				strip_key_at(&s, int(lab.net.now) - 1, "The frame before it leaves the hand on John's screen")
				strip_view(&s, client_me(john).body.pos + {30, -25}, 220)
			}
			for side in 0 ..< 3 do if left[side] {
				strip_key(&s, "It leaves the hand on %s", names[side])
				strip_cell(&s, side, .bad if jump[side] > FLAG_JUMP else .plain, "The flag jumps %.0f units as it leaves the hand", jump[side])
			}
		}
		if gone[0] > 0 && gone[1] > 0 && gone[2] > 0 && tick == last + 15 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, gone[0] > 0 && gone[1] > 0 && gone[2] > 0, "the flag is thrown")
	strip_found(&s, .bad if gone[1] - THROW > AT_ONCE else .good, "The flag leaves John's hand %d ms after the key, on John's own screen", strip_ms(gone[1] - THROW))
	for side in 0 ..< 3 do strip_found(&s, .bad if jump[side] > FLAG_JUMP else .good, "On %s it moves %.0f units in the frame it leaves the hand", names[side], jump[side])
}

// The capture, and the flag it needs at home grabbed in the same moment.
@(test)
race_04_capture :: proc(t: ^testing.T) {
	lab := lab_open(t, PING_150, map_name = MAP)
	defer lab_close(lab)
	base := game.flag_base(&lab.sv.game.polymap, .Alpha_Flag) // on level ground too
	john, kate, ok := lab_duel(lab, {base + {-95, 10}, base + {110, 10}}, second = PING_33)
	if !lab_expect(lab, ok, "both in") do return
	s := strip_open(lab, "Capturing as the other runs for the flag", "John, on a ping of 150, brings Kate's flag home to capture, which counts only while John's own flag is there. Kate, on 33, runs to grab that flag.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who brings the flag", "The screen of Kate (blue), who runs for the other")
	brought := flag_put(lab, .Bravo_Flag, server_of(lab, john).body.pos)
	home := flag_of(lab.sv.game, .Alpha_Flag)
	strip_run(&s, 90)
	strip_begin(&s)
	strip_view(&s, base + {5, 9}, 240)
	// how far each is from John's flag, on every side that still has it standing there
	distances :: proc(s: ^Strip, home: game.Thing_Id, john, kate: ^Lab_Client) {
		for g, side in ([3]^game.Game{s.lab.sv.game, john.world, kate.world}) {
			flag := &g.world.things[home]
			if flag.holder != nil do continue
			at := [2]utils.Vec2{server_of(s.lab, john).body.pos, server_of(s.lab, kate).body.pos}
			if side == 1 do at = {client_me(john).body.pos, drawn(john, kate)}
			if side == 2 do at = {drawn(kate, john), client_me(kate).body.pos}
			strip_cell(s, side, .plain, "To the red flag: John %.0f units, Kate %.0f", within(flag, at[0]), within(flag, at[1]))
		}
	}
	there, grabbed, told, reached := 0, 0, 0, 0
	captured := 0
	end := 0
	for tick in 1 ..= 160 {
		john.buttons = {.Right} if tick > CAPTURE_WAIT[0] && told == 0 && captured == 0 else {} // on to the flag, till John hears it is gone
		kate.buttons = {.Left} if tick > CAPTURE_WAIT[1] && grabbed == 0 && captured == 0 else {}
		strip_tick(&s)
		touches := holds(john.world, brought, john) && game.flag_touches_down(&john.world.world, brought)
		if there == 0 && (touches || john.world.round.captures[.Alpha] > 0) { // counted at once, the flag is gone already
			there = tick
			strip_key(&s, "John is near enough to capture, on John's screen")
			distances(&s, home, john, kate)
		}
		if captured == 0 && lab.sv.game.round.captures[.Alpha] > 0 {
			captured, end = tick, tick
			strip_key(&s, "The server counts the capture")
		}
		if grabbed == 0 && holds(lab.sv.game, home, kate) {
			grabbed, end = tick, tick
			strip_key(&s, "The server gives John's flag to Kate")
			distances(&s, home, john, kate)
		}
		if reached == 0 && within(&kate.world.world.things[home], client_me(kate).body.pos) < 19 do reached = tick
		if there > 0 && captured == 0 && tick == there + 7 {
			strip_key(&s, "%d ms after John was near enough", strip_ms(7))
			distances(&s, home, john, kate)
		}
		if told == 0 && holds(john.world, home, kate) {
			told = tick
			strip_key(&s, "John's screen gives John's flag to Kate")
		}
		if end > 0 && tick == end + 24 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, there > 0 && end > 0, "they get there")
	if there > 0 && reached > 0 do strip_found(&s, .plain, "John was near enough to capture %d ms %s Kate was on the flag, each on their own screen", strip_ms(abs(reached - there)), "before" if there <= reached else "after")
	strip_found(&s, .good if captured > 0 else .bad, "John was near enough to capture on John's screen, and it %s", "counts" if captured > 0 else "doesn't count")
	if told > there && captured == 0 do strip_found(&s, .bad if told - there > AT_ONCE else .good, "John's screen has John near enough for %d ms, with no capture", strip_ms(told - there))
}

@(private = "file")
CAPTURE_WAIT :: [2]int{4, 0} // ticks each waits before they run: with one less for John, the capture counts

// ---------------------------------------------------------------------------------
// A boost off a barrel: its blast throws who set it off

// The barrel in the middle of ctf_Spark, with level ground 125 units either side of it: what
// is shot or thrown at it goes off at once.
@(private = "file")
BARREL :: utils.Vec2{0, 266}

// The push of the blasts on `whom`, as the side worked it out.
@(private = "file")
pushed :: proc(s: ^Strip, side: int, whom: ^Lab_Client) -> (sum: utils.Vec2) {
	for e in s.events do if int(e.side) == side {
		event := e.what.(game.Event) or_continue
		hit := event.(game.Hit) or_continue
		if hit.target == whom.line.slot do sum += hit.push
	}
	return
}

// John boosts, from `from`: with `keys` at each tick, given where John is and the ticks since
// the shot or the throw began, 0 before it. Kate stands out of the blast's reach and out of
// sight, for how it looks to anyone else. All that is said of it is what John presses, and when
// the server and Kate's screen have it.
@(private = "file")
boost :: proc(t: ^testing.T, gun: res.Weapon, title, about: string, from: f32, keys: proc(at: utils.Vec2, since: int) -> (buttons: game.Buttons, begins: bool), late := [2]int{}, loc := #caller_location) {
	lab := lab_open(t, PING_150, map_name = "ctf_Spark", loc = loc)
	defer lab_close(lab)
	john, kate, ok := lab_duel(lab, {{from, 254}, {-125, 254}}, {gun, .AK74})
	if !lab_expect(lab, ok, "both in") do return
	s := strip_open(lab, title, about, loc)
	defer strip_close(&s)
	strip_begin(&s)
	strip_view(&s, {100, 205}, 330)
	rows(&s, "The screen of John (red), who boosts", "The screen of Kate (blue), who watches from afar")
	Control :: struct {button: game.Button, name: string, pressed: int, had: [3]bool}
	controls := [?]Control{{button = .Jump, name = "jump"}, {button = .Fire, name = "fire"}, {button = .Throw, name = "throw"}}
	begun, first := 0, 0
	line := lab.net.conns[john.id].lines[.Up]
	for tick in 1 ..= 240 {
		john.aim = BARREL + {0, -4}
		buttons, begins := keys(client_me(john).body.pos, tick - begun + 1 if begun > 0 else 0)
		if begun == 0 && begins {
			begun = tick
			buttons, _ = keys(client_me(john).body.pos, 1)
		}
		john.buttons = buttons if first == 0 else {.Right}
		if late[1] > 0 { // those of John's packets said from late[0] ticks after the boost began come at once
			since, last := tick - begun, late[0] + late[1]
			lab.net.conns[john.id].lines[.Up] = {delay = line.delay + u32(last - since)} if begun > 0 && since >= late[0] && since < last else line
		}
		strip_tick(&s)
		for &c in controls {
			if c.pressed == 0 && c.button in john.buttons {
				c.pressed = tick
				strip_key(&s, "John presses %s", c.name)
			}
			if c.pressed == 0 do continue
			for g, side in ([3]^game.Game{lab.sv.game, nil, kate.world}) {
				if g == nil || c.had[side] || c.button not_in g.world.soldiers[john.line.slot].controls.buttons do continue
				c.had[side] = true
				strip_key(&s, "%s John's %s, %d ms after", "The server gets" if side == 0 else "Kate's screen gets", c.name, strip_ms(tick - c.pressed))
			}
		}
		for side in 0 ..< 3 do if first == 0 && went_off(&s, side) do first = tick
		if first > 0 && tick >= first + 40 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, first > 0, "it goes off")
	lab_expect(lab, !server_of(lab, john).vitals.dead, "John lives")
	lab_expect(lab, pushed(&s, 0, kate) == {}, "Kate is out of it")
	mine := pushed(&s, 1, john)
	lab_expect(lab, mine.y < -2, "John is thrown up (%.1f)", mine)
	if late[1] == 0 do return
	cost: [2]f32 // what the blast does to John, on the server and on John's own screen
	for e in s.events do if e.side < 2 {
		event := e.what.(game.Event) or_continue
		hit := event.(game.Hit) or_continue
		if hit.target == john.line.slot do cost[e.side] += hit.amount
	}
	strip_found(&s, .bad if cost[0] < cost[1] / 2 else .good, "The blast does %.0f damage to John on John's own screen, and %.0f on the server", cost[1], cost[0])
}

// The keys of an M79 boost: a run, a jump over the barrel, and the shot once past it.
@(private = "file")
fire_at_barrel :: proc(at: utils.Vec2, since: int) -> (buttons: game.Buttons, begins: bool) {
	buttons = {.Right}
	if at.x > -45 do buttons += {.Jump}
	if since > 0 && since <= 3 do buttons += {.Fire}
	return buttons, at.x > 15
}

@(test)
push_03_barrel_boost_m79 :: proc(t: ^testing.T) {
	boost(t, .M79, "Boosting off a barrel with an M79", "Both on a ping of 150. John runs, jumps over the barrel and fires an M79 back at it, for the blast to throw John on.", -95, fire_at_barrel)
}

@(test)
push_04_barrel_boost_grenade :: proc(t: ^testing.T) {
	boost(t, .AK74, "Boosting off a barrel with a grenade", "Both on a ping of 150. John jumps beside the barrel and throws a grenade at it, for the blast to throw John up and on.", 36, proc(at: utils.Vec2, since: int) -> (buttons: game.Buttons, begins: bool) {
		if since > 0 && since <= 14 do buttons += {.Throw}
		if since > 6 && since <= 20 do buttons += {.Jump}
		return buttons, true
	})
}

@(test)
push_05_barrel_boost_late_packets :: proc(t: ^testing.T) {
	boost(t, .M79, "An M79 boost as late packets come", "Both on a ping of 150. John runs, jumps over the barrel and fires an M79 back at it, for the blast to throw John on. John's packets from the shot on come late, all at once.", -95, fire_at_barrel, late = {0, 10})
}

// ---------------------------------------------------------------------------------
// The chainsaw: a hit every other tick, on whoever is in arm's reach

@(private = "file")
chainsaw :: proc(t: ^testing.T, out: bool, title, about: string, loc := #caller_location) {
	lab, john, kate, ok := stage(t, {160, 30}, loc = loc)
	defer lab_close(lab)
	if !ok do return
	for g in ([?]^game.Game{lab.sv.game, john.world, kate.world}) do game.soldier_arm(&g.resources, &g.world.soldiers[john.line.slot], .Chainsaw, .Knife)
	s := strip_open(lab, title, about, loc)
	defer strip_close(&s)
	strip_show(&s, .health)
	rows(&s, "The screen of John (red), whose line goes out" if out else "The screen of John (red), with the chainsaw", "The screen of Kate (blue), who runs past")
	// How near Kate is, as John sees it, when the scene begins, or the line goes out. From 70
	// Kate is barely past as the line comes back, and whether a last hit counts is up to the
	// jitter; from 60 and nearer it never does.
	NEAR_ONE :: 50
	apart :: proc(s: ^Strip, john, kate: ^Lab_Client) {
		at := [3]f32{
			utils.length(server_of(s.lab, john).body.pos - server_of(s.lab, kate).body.pos),
			utils.length(client_me(john).body.pos - drawn(john, kate)),
			utils.length(drawn(kate, john) - client_me(kate).body.pos),
		}
		for a, side in at do strip_cell(s, side, .plain, "They are %.0f units apart", a)
	}
	begun, cut, counted, felt, died := 0, 0, 0, 0, 0
	far, far_died: f32
	health := client_me(kate).vitals.health
	for tick in 1 ..= 240 {
		aim_at(john, kate)
		kate.aim = client_me(kate).body.pos + {300, -10}
		kate.buttons = {.Right}
		john.buttons = {.Fire} if begun > 0 else {}
		if begun == 0 && client_me(john).body.pos.x - drawn(john, kate).x < NEAR_ONE {
			begun = tick
			strip_begin(&s)
			if out do strip_line_out(&s, john, PING_150, true)
		}
		if out && begun > 0 && tick == begun + OUT_FOR do strip_line_out(&s, john, PING_150, false)
		strip_tick(&s)
		if begun == 0 do continue
		if tick == begun + 1 {
			strip_key(&s, "John starts the chainsaw")
			apart(&s, john, kate)
		}
		if out && tick == begun + OUT_FOR - 1 {
			strip_key(&s, "The line is about to come back")
			apart(&s, john, kate)
		}
		if mine, _ := hits_of(&s, 1); mine > 0 && cut == 0 {
			cut = tick
			strip_key(&s, "The first hit on John's screen")
			apart(&s, john, kate)
		}
		if hits, _ := hits_of(&s, 0); hits > 0 && counted == 0 {
			counted = tick
			strip_key(&s, "The server counts the first hit")
			apart(&s, john, kate)
		}
		me := client_me(kate)
		away := utils.length(drawn(kate, john) - me.body.pos)
		if me.vitals.health < health && felt == 0 {
			felt, far = tick, away
			strip_key(&s, "Kate's health drops on Kate's screen")
			apart(&s, john, kate)
		}
		if me.vitals.dead && died == 0 {
			died, far_died = tick, away
			strip_key(&s, "Kate dies on Kate's screen")
			if felt != tick do apart(&s, john, kate)
		}
		if tick == begun + 80 do break
	}
	strip_key(&s, "%d ms after John started", strip_ms(79))
	mine, _ := hits_of(&s, 1)
	hits, _ := hits_of(&s, 0)
	lab_expect(lab, mine > 0 || hits > 0, "the chainsaw cuts")
	strip_found(&s, .bad if hits * 2 < mine else .plain, "%d hits on John's screen, %d on the server", mine, hits)
	if felt > 0 do strip_found(&s, .bad if far > 40 else .good, "Kate is first wounded on Kate's screen %.0f units from John, %d ms %s the first hit on John's", far, strip_ms(abs(felt - cut)), "after" if felt >= cut else "before")
	if died > 0 do strip_found(&s, .bad if far_died > 40 else .good, "Kate dies on Kate's screen %.0f units from John", far_died)
}

@(test)
other_02_chainsaw_runner :: proc(t: ^testing.T) {
	chainsaw(t, false, "A chainsaw on someone running past", "Both on a ping of 150. Kate runs past John, who holds a running chainsaw to Kate as John sees them.")
}

@(test)
loss_04_chainsaw_while_out :: proc(t: ^testing.T) {
	chainsaw(t, true, "A chainsaw while the line is out", "Both on a ping of 150. No packet of John's gets through for 600 ms, either way, as Kate runs past John, who holds a running chainsaw to Kate as John sees them.")
}

// ---------------------------------------------------------------------------------
// The game paused, and going on

@(private = "file")
pause :: proc(t: ^testing.T, let_go: bool, title, about: string, loc := #caller_location) {
	lab, john, kate, ok := stage(t, {20, 60}, second = PING_33, loc = loc)
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, title, about, loc)
	defer strip_close(&s)
	rows(&s, "The screen of John (red)", "The screen of Kate (blue)")
	// a medkit for each to be paused at, to tell by where they stood: at full health no one
	// takes it
	KITS :: [2]f32{70, 116}
	for x in KITS do game.thing_create(&lab.sv.game.world, &lab.sv.game.resources, .Medical_Kit, STAGE + {x, 0})
	strip_run(&s, 90)
	STAND :: 60 // ticks the game is paused
	AFTER :: 40 // and those shown of it going on
	pause_at, resume_at := max(int) - STAND, max(int)
	who := [2]^Lab_Client{john, kate}
	names := [2]string{"John", "Kate"}
	was, held: [2][2]f32 // by player: on its own screen, and on the server
	top, back: [2]f32
	stopped: [2]int
	going: [2][2]int // the tick each gets going again, on its own screen and on the server
	// how far each is, on every side, from where the server held them
	from_there :: proc(s: ^Strip, john, kate: ^Lab_Client, held: [2][2]f32) {
		at := [3][2]f32 {
			{server_of(s.lab, john).body.pos.x, server_of(s.lab, kate).body.pos.x},
			{client_me(john).body.pos.x, drawn(john, kate).x},
			{drawn(kate, john).x, client_me(kate).body.pos.x},
		}
		for a, side in at do strip_cell(s, side, .plain, "From where the server held them: John %.0f, Kate %.0f", abs(a[0] - held[0][1]), abs(a[1] - held[1][1]))
	}
	jerks: [2]int // times the server moves each back as they get going
	strip_begin(&s)
	for tick in 1 ..= 300 {
		for c in who {
			c.aim = client_me(c).body.pos + {300, -10}
			_, still := c.world.round.phase.(game.Paused)
			c.buttons = {} if let_go && still && c == john else {.Right}
		}
		if pause_at > tick && server_of(lab, john).body.pos.x >= STAGE.x + KITS[0] {
			pause_at, resume_at = tick, tick + STAND
			server.server_pause(lab.sv, true)
		}
		if tick == resume_at do server.server_pause(lab.sv, false)
		strip_tick(&s)
		if tick == pause_at {
			strip_key(&s, "The server pauses")
			for c, i in who do held[i][1] = server_of(lab, c).body.pos.x
			from_there(&s, john, kate, held)
		}
		if tick == resume_at {
			strip_key(&s, "The server goes on")
		}
		for c, i in who {
			now := [2]f32{client_me(c).body.pos.x, server_of(lab, c).body.pos.x}
			if tick >= pause_at && tick < resume_at {
				top[i] = max(top[i], now[0]) if tick > pause_at else now[0]
				if stopped[i] == 0 && now[0] - was[i][0] < 0.5 {
					stopped[i] = tick
					strip_key(&s, "%s stops on %s's own screen", names[i], names[i])
				}
				back[i] = top[i] - now[0]
				held[i] = now
			}
			if tick >= resume_at do for k in 0 ..< 2 do if going[i][k] == 0 && now[k] - held[i][k] > 0.5 {
				going[i][k] = tick
				if k == 0 {
					strip_key(&s, "%s gets going on %s's own screen", names[i], names[i])
					from_there(&s, john, kate, held)
				}
			}
			if tick > resume_at && now[1] < was[i][1] - 0.5 do jerks[i] += 1
			was[i] = now
		}
		if tick == resume_at + AFTER do break
	}
	strip_key(&s, "%d ms after the server went on", strip_ms(AFTER))
	from_there(&s, john, kate, held)
	run := [2]f32{was[0][0] - held[0][1], was[1][0] - held[1][1]}
	there := [2]f32{was[0][1] - held[0][1], was[1][1] - held[1][1]}
	lab_expect(lab, going[0][0] > 0 && going[1][0] > 0, "both get going again")
	for name, i in names {
		strip_found(&s, .bad if back[i] > 10 else .good, "%s stops %d ms after the server pauses, and is put back %.0f units", name, strip_ms(stopped[i] - pause_at), back[i])
		strip_found(&s, .plain, "%s gets going %d ms after the server goes on, on %s's own screen, and %d ms on the server", name, strip_ms(going[i][0] - resume_at), name, strip_ms(going[i][1] - resume_at))
	}
	strip_found(&s, .bad if jerks != {} else .good, "As they get going, the server moves John back %d times and Kate %d", jerks[0], jerks[1])
	strip_found(&s, .bad if abs(run[1] - run[0]) > 10 else .good, "%d ms after the server goes on, John is %.0f units from where the server held John, and Kate %.0f, each on their own screen", strip_ms(AFTER), run[0], run[1])
	strip_found(&s, .bad if abs(there[1] - there[0]) > 10 else .good, "And on the server John is %.0f units from there, and Kate %.0f", there[0], there[1])
}

@(test)
other_03_pause_key_held :: proc(t: ^testing.T) {
	pause(t, false, "Paused with the key held", "John is on a ping of 150 and Kate on 33. Both run right with the key held all along. The server pauses the game for a second as John gets to the first medkit.")
}

@(test)
other_04_pause_key_pressed_again :: proc(t: ^testing.T) {
	pause(t, true, "Paused with the key let go", "John is on a ping of 150 and Kate on 33. Both run right. The server pauses the game for a second as John gets to the first medkit: John lets go of the key, and presses it when John's screen goes on. Kate holds it all along.")
}

// ---------------------------------------------------------------------------------
// What an enemy's fire and a flag sent home look like

@(test)
other_05_enemy_fire :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 420})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "An enemy's shot leaving the gun", "Both on a ping of 150. John fires over Kate's head.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who is fired at")
	strip_run(&s, 60)
	strip_begin(&s)
	strip_view(&s, STAGE + {170, -20}, 380)
	heard := 0
	for tick in 1 ..= 60 {
		john.aim = client_me(john).body.pos + {300, -60}
		john.buttons = {.Fire} if tick < 3 else {}
		strip_tick(&s)
		if tick == 1 do strip_key(&s, "John fires")
		if heard == 0 do for &b in kate.world.world.bullets do if b.active && b.owner == john.line.slot {
			heard = tick
			break
		}
		if heard > 0 && tick - heard < 6 do strip_key(&s, "%d ms after Kate's screen has the shot", strip_ms(tick - heard))
		if heard > 0 && tick - heard == 6 do break
	}
	lab_expect(lab, heard > 0, "Kate sees the shot")
}

@(test)
other_06_flag_returned :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {40, 300})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "A flag returned", "Both on a ping of 150. John runs onto John's own flag, lying away from its base.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who runs for the flag", "The screen of Kate (blue), who watches")
	id := flag_put(lab, .Alpha_Flag, STAGE + {100, 0})
	strip_run(&s, 60)
	strip_begin(&s)
	strip_view(&s, STAGE + {130, -4}, 190)
	names := [3]string{"the server", "John's screen", "Kate's screen"}
	went: [3]int
	furthest: f32 // from its base, as drawn once it is home
	for tick in 1 ..= 160 {
		john.buttons = {.Right}
		strip_tick(&s)
		for g, side in ([3]^game.Game{lab.sv.game, john.world, kate.world}) {
			flag := &g.world.things[id]
			if !flag.in_base do continue
			if went[side] == 0 {
				went[side] = tick
				strip_key(&s, "The flag goes home on %s", names[side])
			}
			if side > 0 do furthest = max(furthest, utils.length(flag.points[0] - game.flag_base(&lab.sv.game.polymap, .Alpha_Flag)))
		}
		if went[0] > 0 && went[1] > 0 && went[2] > 0 && tick >= max(went[1], went[2]) + 10 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, went[0] > 0 && went[1] > 0 && went[2] > 0, "the flag goes home on every side")
	strip_found(&s, .bad if furthest > game.BASE_RADIUS else .good, "Once home, the flag is drawn up to %.0f units from its base", furthest)
}

// Where `whom`'s hips are drawn on `on`'s screen, alive or dead: once dead they are the corpse's,
// which is drawn where it is, with nothing of a correction still to come.
hips :: proc(on, whom: ^Lab_Client) -> utils.Vec2 {
	HIP :: 2 // of the skeleton's points
	slot := whom.line.slot
	soldier, corpse := &on.world.world.soldiers[slot], &on.world.world.corpses[slot]
	if soldier.vitals.dead && corpse.active do return corpse.points[HIP]
	return game.soldier_pose(on.world.resources.animations, soldier, soldier.body.pos)[HIP] + on.line.stream.blend[slot]
}

@(test)
other_07_killed_on_the_run :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 420}, {.M79, .AK74})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Killed by an M79 round on the run", "Both on a ping of 150. Kate runs at John, who fires an M79 at Kate. Kate keeps the key held throughout.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who fires", "The screen of Kate (blue), who runs at John")
	AFTER :: 30
	FIRE_AT :: 130 // units Kate is from John, on John's screen
	fired, died, killed := 0, 0, 0
	was, step := hips(kate, kate), f32(0)
	for tick in 1 ..= 300 {
		away := drawn(john, kate).x - client_me(john).body.pos.x
		if s.zero == 0 && away < 260 do strip_begin(&s)
		if fired == 0 && away < FIRE_AT do fired = tick
		john.aim = drawn(john, kate) + {-25, -8} // ahead of the runner
		john.buttons = {.Fire} if fired > 0 && tick < fired + 3 else {}
		kate.aim = client_me(kate).body.pos + {-300, -10}
		kate.buttons = {.Left}
		strip_tick(&s)
		if tick == fired do strip_key(&s, "John fires")
		if killed == 0 && server_of(lab, kate).vitals.dead {
			killed = tick
			strip_key(&s, "Kate is dead on the server")
		}
		now := hips(kate, kate)
		if died == 0 && client_me(kate).vitals.dead {
			died = tick
			step = utils.length(now - was)
			strip_key_at(&s, int(lab.net.now) - 1, "The frame before Kate is dead on Kate's screen")
			strip_key(&s, "Kate is dead on Kate's screen")
			strip_cell(&s, 2, .bad if step > 10 else .good, "Kate is %.0f units from where the frame before had Kate", step)
		}
		was = now
		if died > 0 && tick == died + 6 do strip_key(&s, "%d ms after that", strip_ms(6))
		if died > 0 && tick == died + AFTER do break
	}
	strip_key(&s, "%d ms after that", strip_ms(AFTER))
	lab_expect(lab, killed > 0 && died > 0, "the round kills Kate")
	strip_found(&s, .bad if step > 10 else .good, "Kate's body moves %.0f units on Kate's screen in the frame of the death; a run is 3", step)
	strip_found(&s, .plain, "Kate is dead on Kate's screen %d ms after the server", strip_ms(died - killed))
}

// Both die out of sight and come up side by side, a little over the ground.
// They touch no key: all there is to see is the fall.
@(test)
other_08_respawn :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {400, 440})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Respawning side by side", "Both on a ping of 150. John and Kate respawn at once, next to each other and 30 units up, and touch no key.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red)", "The screen of Kate (blue)")
	OVER :: 30 // units over where a player stands
	both := [2]^Lab_Client{john, kate}
	for c, i in both do lab.sv.game.world.spawns_set[c.line.slot] = STAGE + {100 + 30 * f32(i), -OVER}
	strip_run(&s, 10)
	for c in both do game.world_ask_kill(&lab.sv.game.world, c.line.slot, false)
	for _ in 0 ..< 900 {
		strip_tick(&s)
		if v := &server_of(lab, john).vitals; v.dead && v.respawn_counter < 6 do break
	}
	strip_begin(&s)
	strip_view(&s, STAGE + {115, -15}, 180)

	// A fall, as it is seen: `up` is how far it went back up, and `held` the ticks until it was
	// again as low as it had been.
	Fall :: struct {there: bool, y, low, up: f32, held: int}
	fall :: proc(f: ^Fall, soldier: ^game.Soldier, y: f32) -> (began, rose: bool) {
		if soldier.vitals.dead do return
		if !f.there {
			f^ = {there = true, y = y, low = y}
			return true, false
		}
		rose = y < f.y - 0.05
		if rose do f.up += f.y - y
		if y < f.low - 0.05 do f.held += 1
		f.y, f.low = y, max(f.low, y)
		return
	}
	real, own, others: [2]Fall // on the server, on their own screens, and on each other's
	put_back, risen: bool
	first := 0
	for tick in 1 ..= 120 {
		strip_tick(&s)
		for c, i in both {
			other := both[1 - i]
			on_server, back := fall(&real[i], server_of(lab, c), server_of(lab, c).body.pos.y)
			on_own, _ := fall(&own[i], client_me(c), drawn(c, c).y)
			_, up := fall(&others[i], &other.world.world.soldiers[c.line.slot], drawn(other, c).y)
			if on_server && first == 0 {
				first = tick
				strip_key(&s, "Both respawn on the server")
			}
			if on_own do strip_key(&s, "%s respawns on %s own screen", "John" if i == 0 else "Kate", "John's" if i == 0 else "Kate's")
			if back && !put_back {
				put_back = true
				strip_key(&s, "The server puts %s back up", "John" if i == 0 else "Kate")
			}
			if up && !risen {
				risen = true
				strip_key(&s, "%s goes back up on %s screen", "John" if i == 0 else "Kate", "Kate's" if i == 0 else "John's")
			}
		}
		if first > 0 && tick == first + 60 do break
	}
	strip_key(&s, "A moment after")
	for i in 0 ..< 2 do lab_expect(lab, real[i].there && own[i].there && others[i].there, "both respawn on every side")
	names := [2]string{"John", "Kate"}
	for name, i in names {
		strip_found(&s, .bad if real[i].up > 0.5 else .good, "The server puts %s back up %.1f units in the fall", name, real[i].up)
		strip_found(&s, .bad if others[i].held > AT_ONCE else .good, "On %s's screen %s goes back up %.1f units, and is held up for %d ms", names[1 - i], name, others[i].up, strip_ms(others[i].held))
	}
	strip_found(&s, .bad if max(own[0].held, own[1].held) > 0 else .good, "On their own screens they go back up %.1f units", max(own[0].up, own[1].up))
}

// ---------------------------------------------------------------------------------
// What a cheat's client can say, and how much of it is believed. The cheat is John's client,
// changed: it says to the server what John's own world never had.

// John's client says `word` as if it had come of the tick to be run.
@(private = "file")
forge :: proc(john: ^Lab_Client, word: game.Word) {
	net.wire_push(&john.line.stream.out, word, john.world.world.tick)
}

@(test)
hack_01_forged_shots :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 300})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Shots never fired", "Both on a ping of 150. John holds an AK-74 and presses nothing. John's cheat sends 3 hits on Kate, then 3 rounds of an M79, 100 ms apart.")
	defer strip_close(&s)
	strip_show(&s, .health)
	rows(&s, "The screen of John (red), who cheats", "The screen of Kate (blue)")
	HITS, ROUNDS, APART :: 3, 3, 6
	FIRST :: 36 // ticks from the hits to the first round: a round trip and more
	strip_run(&s, 30)
	strip_begin(&s)
	strip_view(&s, STAGE + {180, -25}, 340)
	gun := &lab.sv.game.resources.weapons[.M79]
	sent, by_hits, after := 0, 0, 0
	died: [3]int
	names := [3]string{"the server", "John's screen", "Kate's screen"}
	for tick in 1 ..= 240 {
		john.aim = client_me(john).body.pos + {300, -8}
		kate.aim = client_me(kate).body.pos + {-300, -8}
		if tick == 6 do for _ in 0 ..< HITS {
			forge(john, game.Ruling(game.Damage{attacker = john.line.slot, target = kate.line.slot, weapon = .AK74, amount = 50, pos = client_me(kate).body.pos, health_before = 150}))
		}
		since := tick - 6 - FIRST
		fires := since >= 0 && since % APART == 0 && sent < ROUNDS
		if fires {
			if sent == 0 do by_hits, _ = hits_of(&s, 0)
			me := client_me(john)
			me.arsenal.shot_count += 1
			forge(john, game.Shot{owner = john.line.slot, weapon = .M79, pos = me.body.pos + {14, -12}, velocity = utils.normalize(utils.Vec2{1, -0.22}) * gun.stats.speed, damage = gun.stats.damage, number = me.arsenal.shot_count})
			sent += 1
		}
		strip_tick(&s)
		if tick == 6 do strip_key(&s, "John's cheat tells the server of %d hits on Kate", HITS)
		if fires do strip_key(&s, "The cheat tells it of M79 round %d", sent)
		if went_off(&s, 0) do strip_key(&s, "A round explodes on the server")
		for g, side in ([3]^game.Game{lab.sv.game, john.world, kate.world}) do if died[side] == 0 && g.world.soldiers[kate.line.slot].vitals.dead {
			died[side] = tick
			strip_key(&s, "Kate is dead on %s", names[side])
		}
		if sent == ROUNDS {
			after += 1
			if after == 90 do break
		}
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, sent == ROUNDS, "the cheat sends its rounds")
	took := 0
	for b in s.blasts do if b.side == 0 && b.owner == john.line.slot && b.weapon == .M79 do took += 1
	strip_found(&s, .bad if by_hits > 0 else .good, "%d of the %d hits count on the server", by_hits, HITS)
	strip_found(&s, .bad if took > 0 else .good, "%d of the %d M79 rounds explode on the server, though John holds an AK-74", took, ROUNDS)
	strip_found(&s, .plain, "They are sent %d ms apart; an M79 takes %d ms to reload", strip_ms(APART), strip_ms(int(gun.stats.reload_time)))
	if died[0] > 0 do strip_found(&s, .bad, "Kate is killed by a gun John doesn't have")
	else do strip_found(&s, .good, "Kate lives")
}

@(test)
hack_02_speedhack :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {40, 90})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "Ten times as fast", "Both on a ping of 150. Kate runs to the right. John runs there and back, and John's cheat adds nine times Kate's speed.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who cheats", "The screen of Kate (blue), who runs")
	TIMES, TICKS :: 10, 90
	strip_run(&s, 30)
	strip_begin(&s)
	strip_view(&s, STAGE + {265, -50}, 560)
	way := game.Button.Right
	went: [3][2]f32 // on each side, how far John and Kate have gone
	was:  [3][2]utils.Vec2
	furthest, step: f32 // John's furthest in a tick, on Kate's screen; and Kate's last step
	places :: proc(lab: ^Lab, john, kate: ^Lab_Client) -> [3][2]utils.Vec2 {
		return {
			{server_of(lab, john).body.pos, server_of(lab, kate).body.pos},
			{client_me(john).body.pos, drawn(john, kate)},
			{drawn(kate, john), client_me(kate).body.pos},
		}
	}
	was = places(lab, john, kate)
	for tick in 1 ..= TICKS {
		me := client_me(john)
		along := me.body.pos.x - STAGE.x
		if (way == .Right && along > 460) || (way == .Left && along < 60) {
			way = .Left if way == .Right else .Right
		}
		longer := step * (TIMES - 1) * (1 if way == .Right else -1)
		me.body.pos.x += longer
		me.body.old_pos.x += longer
		from := client_me(kate).body.pos.x
		john.buttons, kate.buttons = {way}, {.Right}
		john.aim = me.body.pos + {300 if way == .Right else -300, -8}
		kate.aim = client_me(kate).body.pos + {300, -8}
		strip_tick(&s)
		step = abs(client_me(kate).body.pos.x - from)
		now := places(lab, john, kate)
		for side in 0 ..< 3 do for who in 0 ..< 2 {
			gone := abs(now[side][who].x - was[side][who].x)
			went[side][who] += gone
			if side == 2 && who == 0 do furthest = max(furthest, gone)
		}
		was = now
		if tick == 1 do strip_key(&s, "John and Kate begin to run")
		else if tick % 15 == 0 do strip_key(&s, "%d ms after they began", strip_ms(tick))
	}
	lab_expect(lab, went[1][0] > 5 * went[2][1], "the cheat gets John about on John's own screen")
	times := went[0][0] / max(went[0][1], 1)
	strip_found(&s, .bad if times > 1.5 else .good, "On the server John goes %.0f units while Kate goes %.0f: %.1f times as fast", went[0][0], went[0][1], times)
	strip_found(&s, .bad if furthest > 10 else .good, "On Kate's screen John moves up to %.0f units in a tick; a run is 3", furthest)
}

@(test)
hack_03_flag_from_afar :: proc(t: ^testing.T) {
	lab, john, kate, ok := stage(t, {60, 400})
	defer lab_close(lab)
	if !ok do return
	s := strip_open(lab, "The flag from afar", "Both on a ping of 150. Kate's flag lies 260 units from John, who doesn't move. For 50 ms John's cheat tells the server that John is at the flag.")
	defer strip_close(&s)
	rows(&s, "The screen of John (red), who cheats", "The screen of Kate (blue)")
	id := flag_put(lab, .Bravo_Flag, STAGE + {320, 0})
	strip_run(&s, 90)
	strip_begin(&s)
	strip_view(&s, STAGE + {230, -25}, 400)
	FIRST, FOR :: 10, 3
	names := [3]string{"the server", "John's screen", "Kate's screen"}
	has: [3]int
	nearest := max(f32) // John to the flag, on John's own screen, before it is John's there
	for tick in 1 ..= 100 {
		john.aim = client_me(john).body.pos + {300, -8}
		kate.aim = client_me(kate).body.pos + {-300, -8}
		if tick == FIRST do john.claims = lab.sv.game.world.things[id].points[0]
		if tick == FIRST + FOR do john.claims = nil
		strip_tick(&s)
		if tick == FIRST do strip_key(&s, "John's cheat begins to say John is at the flag")
		for g, side in ([3]^game.Game{lab.sv.game, john.world, kate.world}) do if has[side] == 0 && holds(g, id, john) {
			has[side] = tick
			strip_key(&s, "John has the flag on %s", names[side])
		}
		if has[1] == 0 do nearest = min(nearest, within(&john.world.world.things[id], client_me(john).body.pos))
		if has[0] > 0 && tick == has[0] + 40 do break
	}
	strip_key(&s, "A moment after")
	lab_expect(lab, nearest > 200, "John stays away from the flag")
	if has[0] > 0 do strip_found(&s, .bad, "The server gives John the flag, though John was never nearer to it than %.0f units", nearest)
	else do strip_found(&s, .good, "The server doesn't give John the flag")
	if has[0] > 0 do strip_found(&s, .bad if holds(lab.sv.game, id, john) else .plain, "%d ms later John %s", strip_ms(40), "still has it" if holds(lab.sv.game, id, john) else "doesn't have it any more")
}
