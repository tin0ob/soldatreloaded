package netlab_test

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"

import sa "core:container/small_array"

import "../../core/game"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"

// A strip: a run told in a few key frames, for apps/netview to draw as one picture, a row
// a side and a column a frame (scripts/netcode-strips.sh). The test picks the frames as it
// goes, says what is to be seen in them, and what it measured: what came out well and what
// didn't, which a change to the netcode should turn.
//
// It is drawn as the game draws it, and nothing laid over that but what the test asks for
// (strip_show): what the players don't see is only there when the scene is about it.
//
// It is kept beside the run, build/netlab/strips/<test>.strip, a line for each thing said,
// its fields apart by tabs; and with it <test>.events, every side's events (Strip_Event), which
// the game's explosions, flashes and blood come of:
//
//   title <text>, about <text>
//   row <side> <title>
//   zero <tick>                             the times are from here
//   ping <side> <ms>                        a player's
//   out <tick> <from|to> <side>             no packet of the player's got through from the one to the other
//   key <tick> <caption>                    a frame, in any order; two of a tick are one
//   cell <tick> <side> <good|bad|plain> <text>
//   blast <tick> <side> <x> <y> <radius>    an explosion as the side had it
//   view <x> <y> <width>                    what is shown of the world, or all that matters if unsaid
//   show <overlay>                          one of Overlay, laid over the game's own picture
//   found <good|bad|plain> <text>

NETLAB_STRIPS :: #config(NETLAB_STRIPS, false) // the strips' files written

STRIPS_DIR :: "../build/netlab/strips"

// Whether what is said is as it should be, or a fault to be mended.
Verdict :: enum {plain, good, bad}

Overlay :: enum {
	truth,   // where the others really are, on their own screens
	shots,   // the flights
	numbers, // and their numbers
	blasts,  // how far an explosion reaches
	health,  // everyone's, and the hits
	polygons, // the map's, their edges
	speed,   // the flights tick by tick, coloured by how fast
	path,    // the row's own player's way since the beginning, the same
}

// As it is in the file. apps/netview has the same.
Strip_Event :: struct {
	tick, side: u32,
	what: union {game.Event, game.Respawn}, // a respawn is a ruling, but it has its flash
}

Strip_Blast :: struct {
	tick:   int,
	side:   int,
	owner:  game.Soldier_Id,
	weapon: res.Weapon,
	pos:    utils.Vec2,
}

Strip :: struct {
	lab:    ^Lab,
	name:   string,
	said:   strings.Builder,
	blasts: [dynamic]Strip_Blast,
	events: [dynamic]Strip_Event,
	key:    int, // the last one's tick
	zero:   int,
	hits:   Hits, // counted from strip_begin on
	uncounted: [6]int, // hits on a player's screen that the server never counted, by lab.clients
	too_late: [6]int, // and those it didn't as the target died meanwhile, which is no fault
	settled: bool, // strip_counts has run
}

strip_open :: proc(lab: ^Lab, title, about: string, loc := #caller_location) -> (s: Strip) {
	s = {lab = lab, name = loc.procedure, said = strings.builder_make(), blasts = make([dynamic]Strip_Blast), events = make([dynamic]Strip_Event)}
	fmt.sbprintf(&s.said, "title\t%s\nabout\t%s\n", title, about)
	return
}

// The rows, in order: a side, 0 the server's and then the clients', and its title.
strip_row :: proc(s: ^Strip, side: int, title: string) {
	fmt.sbprintf(&s.said, "row\t%d\t%s\n", side, title)
}

// The times are from now, and what went before is dropped.
strip_begin :: proc(s: ^Strip) {
	lab_cut(s.lab)
	s.zero = int(s.lab.net.now)
	s.hits.counts, s.uncounted, s.too_late = {}, {}, {}
	fmt.sbprintf(&s.said, "zero\t%d\n", s.zero)
	for c, i in s.lab.clients {
		up, down := s.lab.net.conns[c.id].lines[.Up], s.lab.net.conns[c.id].lines[.Down]
		fmt.sbprintf(&s.said, "ping\t%d\t%d\n", i + 1, int(2 * (up.delay + down.delay) + up.jitter + down.jitter) * 1000 / game.TICK_RATE / 2)
	}
}

// A tick of the lab's, its explosions kept.
strip_tick :: proc(s: ^Strip) {
	lab_tick(s.lab)
	now := int(s.lab.net.now)
	see :: proc(s: ^Strip, side, now: int, g: ^game.Game) {
		for ruling in sa.slice(&g.output.rulings) {
			if respawn, is_respawn := ruling.(game.Respawn); is_respawn do append(&s.events, Strip_Event{u32(now), u32(side), respawn})
		}
		for event in sa.slice(&g.output.events) {
			append(&s.events, Strip_Event{u32(now), u32(side), event})
			x := event.(game.Explosion) or_continue
			append(&s.blasts, Strip_Blast{now, side, x.owner, x.weapon, x.pos})
			fmt.sbprintf(&s.said, "blast\t%d\t%d\t%.1f\t%.1f\t%.0f\n", now, side, x.pos.x, x.pos.y, x.radius)
			lab_mark(s.lab, .Event, "%d's %v goes off on side %d at %.0f", x.owner, x.weapon, side, x.pos)
		}
	}
	see(s, 0, now, s.lab.sv.game)
	for c, i in s.lab.clients do if c.made do see(s, i + 1, now, c.world)
	count(s)
}

strip_run :: proc(s: ^Strip, ticks: int) {
	for _ in 0 ..< ticks do strip_tick(s)
}

// The last tick is a key frame.
strip_key :: proc(s: ^Strip, caption: string, args: ..any) {
	s.key = int(s.lab.net.now)
	fmt.sbprintf(&s.said, "key\t%d\t%s\n", s.key, fmt.tprintf(caption, ..args))
}

// A tick gone by is one.
strip_key_at :: proc(s: ^Strip, tick: int, caption: string, args: ..any) {
	fmt.sbprintf(&s.said, "key\t%d\t%s\n", tick, fmt.tprintf(caption, ..args))
}

// What to see on a side in the last key frame.
strip_cell :: proc(s: ^Strip, side: int, verdict: Verdict, text: string, args: ..any) {
	fmt.sbprintf(&s.said, "cell\t%d\t%d\t%v\t%s\n", s.key, side, verdict, fmt.tprintf(text, ..args))
}

strip_found :: proc(s: ^Strip, verdict: Verdict, text: string, args: ..any) {
	fmt.sbprintf(&s.said, "found\t%v\t%s\n", verdict, fmt.tprintf(text, ..args))
}

// No packet gets through on the client's line, either way, from now; and is it back.
strip_line_out :: proc(s: ^Strip, c: ^Lab_Client, line: nettrace.Fake_Line, out: bool) {
	now := line
	if out do now.loss = 100
	s.lab.net.conns[c.id].lines = {.Up = now, .Down = now}
	side := 0
	for client, i in s.lab.clients do if client == c do side = i + 1
	fmt.sbprintf(&s.said, "out\t%d\t%s\t%d\n", s.lab.net.now + 1, "from" if out else "to", side)
}

strip_view :: proc(s: ^Strip, middle: utils.Vec2, width: f32) {
	fmt.sbprintf(&s.said, "view\t%.0f\t%.0f\t%.0f\n", middle.x, middle.y, width)
}

strip_show :: proc(s: ^Strip, overlays: ..Overlay) {
	for overlay in overlays do fmt.sbprintf(&s.said, "show\t%v\n", overlay)
}

// The first blast of a side's since tick `from`.
strip_blast :: proc(s: ^Strip, side: int, from := 0) -> (blast: Strip_Blast, ok: bool) {
	for b in s.blasts do if b.side == side && b.tick >= from do return b, true
	return
}

strip_ms :: proc(ticks: int) -> int {return ticks * 1000 / game.TICK_RATE}

// The tick's hits. What the server never counted is the game's own word (core/network/eats.odin), as in
// the quality benchmark.
@(private = "file")
count :: proc(s: ^Strip) {
	hits_tick(&s.hits, s.lab, int(s.lab.net.now))
	for c, k in s.lab.clients do if c.made {
		for eat in sa.slice(&c.line.stream.eats.recent) {
			if eat.cause == .Target_Gone do s.too_late[k] += 1
			else {
				s.uncounted[k] += 1
				hits_uncounted(&s.hits, k, eat)
			}
		}
		sa.clear(&c.line.stream.eats.recent)
	}
}

// Every player's hits counted, and said under the strip. At the end of a scene: it lets go of the keys
// and plays on, off the record, until all the words of the hits have had time to come. strip_close does
// it if the scene didn't.
strip_counts :: proc(s: ^Strip) {
	if s.settled do return
	s.settled = true
	lab := s.lab
	nettrace.packets_take(&lab.trace, &lab.net) // those of the scene, and none after
	for c in lab.clients do c.buttons = {}
	waiting :: proc(lab: ^Lab) -> bool {
		for c in lab.clients do if c.made && sa.len(c.line.stream.eats.pending) > 0 do return true
		return false
	}
	for tick := 0; tick < SETTLE || waiting(lab) && tick < SETTLE_MOST; tick += 1 {
		lab_step(lab)
		count(s)
		free_all(context.temp_allocator)
	}
	for c, k in lab.clients {
		n, lost := s.hits.counts[k], s.uncounted[k]
		if n.hits + n.told == 0 do continue
		who := utils.short_string_text(&c.line.hello.name)
		dead := fmt.tprintf(" (and %d as the target died meanwhile)", s.too_late[k]) if s.too_late[k] > 0 else ""
		verdict := Verdict.good
		switch {
		case strings.has_prefix(s.name, "hack_"): verdict = .plain // a cheat's hits are meant to go wrong
		case lost + n.unseen + n.early > 0:       verdict = .bad
		case s.too_late[k] > 0:                   verdict = .plain
		}
		how := ""
		if n.back > 0 do how = " (as the server looked back)"
		if n.flying > 0 do how = " (as it flew on the server)" if n.back == 0 else fmt.tprintf(" (%d as the server looked back, %d as they flew there)", n.back, n.flying)
		strip_found(s, verdict, "%s's hits on the living: %d on %s's screen, %d on the server. Uncounted %d%s%s, unseen %d, early %d", who, n.hits, who, n.told, lost, how, dead, n.unseen, n.early)
	}
	all: Hit_Count // of everyone's
	for n in s.hits.counts {
		all.blasts += n.blasts
		all.double += n.double
		all.others += n.others
		all.elsewhere += n.elsewhere
		all.on_someone += n.on_someone
		all.on_me += n.on_me
		all.wounds += n.wounds
		all.twice += n.twice
		all.guns += n.guns
		all.guns_twice += n.guns_twice
	}
	if shots := all.blasts - all.double; shots > 0 do strip_found(s, .bad if all.double > 0 else .good, "Shots that explode twice on the server: %d of %d", all.double, shots)
	if all.others > 0 do strip_found(s, .good if all.elsewhere == 0 else .plain if strings.has_prefix(s.name, "hack_") else .bad, "Explosions of someone else's shot that aren't where the server's are: %d of %d%s", all.elsewhere, all.others, fmt.tprintf(" (%d on someone as the screen heard of the shot, %d on oneself later)", all.on_someone, all.on_me) if all.elsewhere > 0 else "")
	for c, k in lab.clients {
		said := ""
		for n, what in s.hits.counts[k].corrected do if n.times > 0 {
			said = fmt.tprintf("%s%s%s %d (%.0f units)", said, ", " if said != "" else "", CORRECTED_SAID[what], n.times, n.by)
		}
		if said != "" do strip_found(s, .plain, "Moved by the server's word on %s's screen: %s", utils.short_string_text(&c.line.hello.name), said)
	}
	if all.wounds > 0 do strip_found(s, .bad if all.twice > 0 else .good, "Wounds taken off twice on a screen: %d of %d", all.twice, all.wounds)
	if all.guns > 0 do strip_found(s, .bad if all.guns_twice > 0 else .good, "Guns let go of that are on a screen twice: %d of %d", all.guns_twice, all.guns)
}
@(private = "file", rodata)
CORRECTED_SAID := [Corrected]string {
	.Me = "their own soldier", .Others = "the other's soldier", .Flags = "flags", .Items = "guns and kits", .Shots = "shots in flight",
}
@(private = "file")
SETTLE :: 30       // ticks: for the word of a hit that is on its way
@(private = "file")
SETTLE_MOST :: 240 // and for the game to give up on one that isn't

strip_close :: proc(s: ^Strip) {
	strip_counts(s)
	hits_destroy(&s.hits)
	if NETLAB_STRIPS {
		os.make_directory_all(STRIPS_DIR)
		told := fmt.tprintf("%s/%s.strip", STRIPS_DIR, s.name)
		run := fmt.tprintf("%s/%s%s", STRIPS_DIR, s.name, nettrace.EXTENSION)
		events := fmt.tprintf("%s/%s.events", STRIPS_DIR, s.name)
		if os.write_entire_file(told, s.said.buf[:]) != nil || os.write_entire_file(events, slice.to_bytes(s.events[:])) != nil || !nettrace.save(&s.lab.trace, run) do log.errorf("could not write %s", told)
	}
	strings.builder_destroy(&s.said)
	delete(s.blasts)
	delete(s.events)
}
