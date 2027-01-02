package benchmark_test

import "core:fmt"
import "core:hash"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import "../../core/nettrace"
import net "../../core/network"
import netlab "../netlab"

// The match that the cpu_cost and time benchmarks play: 3v3 CTF on ctf_Ash, bots on every client.
// Same seed, same match. That way, two builds can be compared on exactly the same work.

CTF_SECONDS :: #config(CTF_SECONDS, 15)
CTF_SEED :: #config(CTF_SEED, 7) // picked because this match has kills and a flag grab
CTF_TICKS :: CTF_SECONDS * game.TICK_RATE

@(private = "file")
CTF_LINES := [6]nettrace.Fake_Line {
	{delay = 1}, {delay = 2, jitter = 1}, {delay = 4, jitter = 1}, // Alpha: 33, 85 and 150 ms ping
	{delay = 1}, {delay = 2, jitter = 1}, {delay = 3, jitter = 1, loss = 1}, // Bravo: 33, 85 and 120 ms, the last with 1% loss
}
@(private = "file")
CTF_LOADOUTS := [6]game.Loadout {
	{.AK74, .USSOCOM, .Jets}, {.M79, .USSOCOM, .Jets}, {.Barrett, .USSOCOM, .Jets},
	{.Desert_Eagles, .USSOCOM, .Jets}, {.MP5, .USSOCOM, .Jets}, {.Spas12, .USSOCOM, .Jets},
}

// What happened in the match. Used to tell whether two runs played the same one.
Ctf_Played :: struct {
	shots, wounds, deaths, grabs, captures: int,
	packets:  int, // packets sent before we started measuring
	squeezed: int, // the same, of snapshots that didn't fit
	sum:     u64, // hash of everyone's position and health on every tick
}

// Starts the match and plays the first 3 seconds, so that joining and spawning aren't measured.
// `aside` is called before and after each bot thinks, so that a benchmark can leave that out.
// Check t.error_count after it: the match may have failed to start.
ctf_open :: proc(t: ^testing.T, aside: proc "c" ()) -> ^netlab.Lab {
	lab := netlab.lab_open(t, {delay = 1}, CTF_SEED)
	rng := game.Rng{CTF_SEED}
	if !netlab.lab_six(lab, CTF_LOADOUTS[:]) do return lab
	netlab.lab_lines(lab, CTF_LINES[:])
	netlab.lab_play_all(lab, &rng)
	netlab.lab_run(lab, 3 * game.TICK_RATE)
	for c in lab.clients do c.aside, c.line.tap = aside, nil
	return lab
}

ctf_played :: proc(lab: ^netlab.Lab) -> Ctf_Played {
	return {packets = len(lab.net.packets), squeezed = snapshots_squeezed(lab), sum = 0xcbf29ce484222325}
}

// Call after every tick: counts what happened in it.
ctf_see :: proc(p: ^Ctf_Played, lab: ^netlab.Lab) {
	for ruling in sa.slice(&lab.sv.game.output.rulings) do #partial switch _ in ruling {
	case game.Damage:       p.wounds += 1
	case game.Kill:         p.deaths += 1
	case game.Flag_Grab:    p.grabs += 1
	case game.Flag_Capture: p.captures += 1
	}
	for c in lab.clients {
		for event in sa.slice(&c.world.output.events) do if fired, is := event.(game.Shot_Fired); is && fired.shot.owner == c.line.slot do p.shots += 1
		for s in netlab.sides_of(lab, c) {
			seen := [3]f32{s.body.pos.x, s.body.pos.y, s.vitals.health}
			p.sum = hash.fnv64a(([^]u8)(&seen)[:size_of(seen)], p.sum)
		}
	}
}

// Call at the end: prints the match as one line. The scripts read it.
ctf_say :: proc(p: ^Ctf_Played, lab: ^netlab.Lab, name: string) {
	sent: int
	for packet in lab.net.packets[p.packets:] do sent += len(packet.data)
	fmt.printfln("%s: ticks=%d clients=%d shots=%d wounds=%d deaths=%d grabs=%d captures=%d packets=%d bytes=%d game=%016x",
		name, CTF_TICKS, len(lab.clients), p.shots, p.wounds, p.deaths, p.grabs, p.captures, len(lab.net.packets) - p.packets, sent, p.sum)
	testing.expect(lab.t, p.shots > 0 && p.deaths > 0, "they fought")
	snapshots_fit(lab, p.squeezed)
}

// Fails the benchmark if a snapshot was too big for a packet since there were `before` of them.
// The server then leaves things out until it fits, so the numbers look better than they are.
snapshots_fit :: proc(lab: ^netlab.Lab, before: int, loc := #caller_location) -> bool {
	squeezed := snapshots_squeezed(lab) - before
	return testing.expectf(lab.t, squeezed == 0, `A SNAPSHOT DIDN'T FIT IN A PACKET (%d so far, by tick %d).

  A packet takes %d bytes. When a snapshot is bigger, the server doesn't split it: it leaves out
  events, soldiers and things until it fits. Players get those late, and they are missing from
  the numbers here, which makes them look better than they are. So this run is worth nothing.

  If you made the snapshots bigger, make them smaller again.
`, squeezed, lab.net.now, net.MTU, loc = loc)
}

// How many snapshots so far were too big for a packet, so that the server left something out.
snapshots_squeezed :: proc(lab: ^netlab.Lab) -> (n: int) {
	for c in lab.clients do n += int(lab.sv.streams[c.line.slot].stats.squeezed)
	return
}
