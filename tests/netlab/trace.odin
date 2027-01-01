package netlab_test

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/demo"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import "../../core/utils"

// What a lab's run was, tick by tick: how the server and each client had the world, and
// every packet, said as text. A check that fails (lab_expect) says the last packets before
// it on the console and writes the whole run to build/netlab/<test>.txt; and to
// <test>.nettrace, for the viewer (apps/netview), as every run is with NETLAB_SAVE; and with
// it a demo of each client's (demos.odin).

NETLAB_SAVE :: #config(NETLAB_SAVE, false)

TRACE_DIR :: "../build/netlab" // the tests run in assets/
TRACE_NEAR :: 6                // ticks before a failure said on the console

Soldier_Seen :: struct {
	active, dead: bool,
	life:         u8,
	health:       f32,
	pos, vel:     utils.Vec2,
}

// A world at a lab tick's end. The stream's are a client's.
Side_Seen :: struct {
	there:    bool,
	tick:     u32, // the world's: a client's is its view
	soldiers: [game.MAX_PLAYERS]Soldier_Seen,
	bullets:  int,
	newest, applied: u32,
	interp:   int,
	stats:    net.Client_Stream_Stats,
}

LAB_CLIENTS :: 6

Lab_Frame :: struct {
	server:  Side_Seen,
	clients: [LAB_CLIENTS]Side_Seen,
}

@(private = "file")
side_see :: proc(side: ^Side_Seen, g: ^game.Game) {
	side.there = true
	side.tick = g.world.tick
	for &s, i in g.world.soldiers {
		if s.active do side.soldiers[i] = {true, s.vitals.dead, s.vitals.life, s.vitals.health, s.body.pos, s.body.velocity}
	}
	for &b in g.world.bullets do side.bullets += int(b.active)
}

// The tick just run, kept: frame i is the network's tick i + 1.
lab_see :: proc(lab: ^Lab) {
	resize(&lab.frames, len(lab.frames) + 1)
	frame := &lab.frames[len(lab.frames) - 1]
	side_see(&frame.server, lab.sv.game)
	nettrace.record_tick(&lab.trace)
	nettrace.record_side(&lab.trace, 0, &lab.sv.game.world, {round = lab.sv.game.round})
	stops_see(lab, 0, lab.sv.game)
	for ruling in sa.slice(&lab.sv.game.output.rulings) {
		append(&lab.rulings, ruling)
		#partial switch r in ruling {
		case game.Damage:
			if r.attacker != r.target do append(&lab.trace.blows, nettrace.Blow{lab.net.now, 0, r.attacker, r.target, r.amount, r.pos})
		case game.Kill:    lab_mark(lab, .Event, "%d killed by %d's %v", r.target, r.killer, r.weapon)
		case game.Respawn: lab_mark(lab, .Event, "%d placed, life %d", r.target, r.life)
		}
	}
	for c, i in lab.clients {
		if i >= LAB_CLIENTS || !c.made do continue
		side := &frame.clients[i]
		side_see(side, c.world)
		if i + 1 < nettrace.SIDES {
			stops_see(lab, i + 1, c.world)
			for event in sa.slice(&c.world.output.events) {
				hit := event.(game.Hit) or_continue
				if hit.shooter == c.line.slot && hit.target != hit.shooter && hit.amount > 0 do append(&lab.trace.blows, nettrace.Blow{lab.net.now, i + 1, hit.shooter, hit.target, hit.amount, hit.pos})
			}
			nettrace.record_side(&lab.trace, i + 1, &c.world.world, nettrace.client_at(&c.line.stream, c.line.link.peer, c.line.slot, c.world))
		}
		side.newest, side.applied, side.interp, side.stats = c.line.stream.newest, c.line.stream.applied, c.line.stream.interp, c.line.stream.stats
	}
}

@(private = "file")
stops_see :: proc(lab: ^Lab, side: int, g: ^game.Game) {
	for event in sa.slice(&g.output.events) {
		if ended, is_end := event.(game.Bullet_Ended); is_end do append(&lab.trace.stops, nettrace.Bullet_Stop{lab.net.now, side, ended.bullet, ended.pos})
	}
}

// A check: a failure is told with the run around it, the first of a lab's with it all.
lab_expect :: proc(lab: ^Lab, ok: bool, format: string, args: ..any, loc := #caller_location) -> bool {
	if ok do return true
	testing.expectf(lab.t, false, "tick %d: %s", lab.net.now, fmt.tprintf(format, ..args), loc = loc)
	lab_mark(lab, .Failure, format, ..args)
	if lab.told do return false
	lab.told = true
	log.infof("the last %d ticks:\n%s", TRACE_NEAR, lab_said(lab, max(lab.net.now, TRACE_NEAR) - TRACE_NEAR + 1, false), location = loc)
	os.make_directory_all(TRACE_DIR)
	path := fmt.tprintf("%s/%s.txt", TRACE_DIR, lab.name)
	if err := os.write_entire_file(path, transmute([]u8)lab_said(lab, 0, true)); err != nil do log.errorf("could not write %s: %v", path, err, location = loc)
	else do log.infof("the whole run: %s", path[3:], location = loc)
	if saved := lab_save(lab); saved != "" do log.infof("to see it: odin run apps/netview -- %s", saved[3:], location = loc)
	return false
}

lab_name :: proc(lab: ^Lab, test: string, line: nettrace.Fake_Line, note: string) {
	title := fmt.tprintf("%s: %s%s%s", test, line_said(line), ", " if note != "" else "", note)
	utils.short_string_set(&lab.trace.title, title)
	utils.short_string_set(&lab.trace.sides[0].name, "Server")
	lab.trace.sides[0].conn = -1
	lab.trace.side_count = 1
	lab.name = fmt.aprintf("%s_d%dj%dl%d", test, line.delay, line.jitter, line.loss)
	if note != "" {
		spaced := fmt.tprintf("%s_%s", lab.name, note)
		delete(lab.name)
		dashed, _ := strings.replace_all(spaced, " ", "-", context.temp_allocator)
		lab.name = strings.clone(dashed) // replace_all gives back what it was given when there is none
	}
}

line_said :: proc(line: nettrace.Fake_Line) -> string {
	return fmt.tprintf("%d ms each way, jitter %d ms, %d%% lost, %d%% twice", line.delay * 1000 / game.TICK_RATE, line.jitter * 1000 / game.TICK_RATE, line.loss, line.duplicate)
}

// What the test does from here, for whoever watches it.
lab_note :: proc(lab: ^Lab, format: string, args: ..any) {
	lab_mark(lab, .Note, format, ..args)
}

lab_mark :: proc(lab: ^Lab, kind: nettrace.Mark_Kind, format: string, args: ..any) {
	nettrace.mark(&lab.trace, max(lab.net.now, 1), kind, fmt.tprintf(format, ..args))
}

// The same of a tick gone by.
lab_mark_at :: proc(lab: ^Lab, tick: int, kind: nettrace.Mark_Kind, text: string) {
	at := len(lab.trace.marks)
	for at > 0 && int(lab.trace.marks[at - 1].tick) > tick do at -= 1
	mark := nettrace.Mark{tick = u32(max(tick, 1)), kind = kind}
	utils.short_string_set(&mark.text, text)
	inject_at(&lab.trace.marks, at, mark)
}

// What is kept of the run is from here alone: its worlds and its demos.
lab_cut :: proc(lab: ^Lab) {
	nettrace.cut(&lab.trace)
	for c in lab.clients do if demo.recording(&c.demo) do demo_begin(c)
}

// The run so far, for the viewer: its path, or none if it couldn't be written.
lab_save :: proc(lab: ^Lab) -> string {
	nettrace.packets_take(&lab.trace, &lab.net)
	os.make_directory_all(TRACE_DIR)
	path := fmt.tprintf("%s/%s%s", TRACE_DIR, lab.name, nettrace.EXTENSION)
	demos_save(lab)
	if nettrace.save(&lab.trace, path) do return path
	log.errorf("could not write %s", path)
	return ""
}

// The run from tick `from` in words; with every packet's fields if `whole`.
lab_said :: proc(lab: ^Lab, from: u32, whole: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	said := make([]nettrace.Inspected, len(lab.net.packets), context.temp_allocator)
	inspectors := make([]nettrace.Inspector, len(lab.net.conns), context.temp_allocator)
	for &i in inspectors do nettrace.inspector_init(&i)
	defer for &i in inspectors do nettrace.inspector_destroy(&i)
	for p, i in lab.net.packets { // from the first, for the bases
		if p.what == .Message do said[i] = nettrace.inspect(&inspectors[p.conn], p.data)
	}
	came := make(map[u32][dynamic]^nettrace.Fake_Packet, context.temp_allocator)
	for p in lab.net.packets {
		if p.came == 0 do continue
		if p.came not_in came do came[p.came] = make([dynamic]^nettrace.Fake_Packet, context.temp_allocator)
		append(&came[p.came], p)
	}
	next := 0
	for tick := u32(0); tick <= lab.net.now; tick += 1 {
		first := next
		for next < len(lab.net.packets) && lab.net.packets[next].sent == tick do next += 1
		if tick < from do continue
		fmt.sbprintf(&b, "== tick %d\n", tick)
		arrived := came[tick] // iterated in place, a tick with none is a nil read
		for p in arrived do fmt.sbprintf(&b, "  < %s sent %d, %v\n", packet_named(p, &said[p.id - 1]), p.sent, p.fate)
		if tick > 0 && int(tick) <= len(lab.frames) {
			frame := &lab.frames[tick - 1]
			side_say(&b, "server", &frame.server)
			for &client, i in frame.clients {
				if !client.there do continue
				side_say(&b, fmt.tprintf("client %d", i), &client)
				s := &client.stats
				fmt.sbprintf(&b, "      newest %d applied %d interp %d; late %d missed %d held %d skipped %d resyncs %d, corrected %.1f in all\n",
					client.newest, client.applied, client.interp, s.late, s.misses, s.held, s.skipped, s.resyncs, s.correction)
			}
		}
		for p in lab.net.packets[first:next] {
			it := &said[p.id - 1]
			fmt.sbprintf(&b, "  > %s ", packet_named(p, it))
			#partial switch p.fate {
			case .Flying: fmt.sbprintf(&b, "on its way")
			case .Lost:   fmt.sbprintf(&b, "LOST")
			case:         fmt.sbprintf(&b, "%v at %d", p.fate, p.came)
			}
			if p.tries > 1 do fmt.sbprintf(&b, " after %d tries", p.tries)
			if p.copy_of != 0 do fmt.sbprintf(&b, ", a copy of %d", p.copy_of)
			if it.head != "" do fmt.sbprintf(&b, ": %s", it.head)
			if it.error != "" do fmt.sbprintf(&b, " UNREADABLE: %s", it.error)
			strings.write_byte(&b, '\n')
			for line in it.details {
				if whole do fmt.sbprintf(&b, "      %s\n", line)
				else if strings.has_prefix(line, "word ") do fmt.sbprintf(&b, "      %.160s\n", line)
			}
		}
	}
	return strings.to_string(b)
}

@(private = "file")
packet_named :: proc(p: ^nettrace.Fake_Packet, said: ^nettrace.Inspected) -> string {
	way := "client %d to server" if p.way == .Up else "server to client %d"
	what := fmt.tprintf("%v", p.kind) if p.what == .Message else fmt.tprintf("(%v)", p.what)
	return fmt.tprintf("%d %s: %s, %d bytes,", p.id, fmt.tprintf(way, p.conn), what, len(p.data))
}

@(private = "file")
side_say :: proc(b: ^strings.Builder, name: string, side: ^Side_Seen) {
	fmt.sbprintf(b, "  %s at %d, %d bullets\n", name, side.tick, side.bullets)
	for s, i in side.soldiers {
		if s.active do fmt.sbprintf(b, "      soldier %d life %d %s %.0f at (%.1f, %.1f) going (%.2f, %.2f)\n", i, s.life, "dead" if s.dead else "health", s.health, s.pos.x, s.pos.y, s.vel.x, s.vel.y)
	}
}
