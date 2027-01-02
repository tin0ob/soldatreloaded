package benchmark_test

import "core:fmt"
import "core:reflect"
import "core:strings"
import "core:testing"

import "../../apps/client/online"
import "../../apps/server"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"
import netlab "../netlab"

// This test is to give you rough idea how much you've affected payloads sizes between player and the server..
// It makes bots play exactly the same game every time and counts the bytes sent.
// Feel free to update the numbers in EXPECTED_PAYLOADS if you changed the netcode and you think its alright.
// If you dont know why this test broke, you're probably doing something wrong.
//
// It's off by default, to keep the normal test run fast. To run it:
//
//   odin test tests/benchmark -define:NETLAB_PAYLOAD=true

NETLAB_PAYLOAD :: #config(NETLAB_PAYLOAD, false)

Payload :: struct {
	player: f64, // sent by a player, on average
	server: f64, // sent by the server, to both together
}

EXPECTED_PAYLOADS :: Payload{
	player = 77.922, // bytes sent per player, per tick, on average
	server = 697.835 // bytes sent by the server to both players per tick
 }

@(private = "file")
LAST_TICK :: 2000 // just the start of a round, to keep it fast

@(private = "file")
ROUND :: 600 // ticks until both get their next guns, so that two players go through all of them

// Only two players, so that a snapshot always fits in a packet. With six it sometimes didn't,
// and then the server leaves things out: the bytes looked fine, but players got old data.
@(private = "file")
PAYLOAD_LINES := [2]nettrace.Fake_Line{{delay = 4, jitter = 1}, {delay = 4, jitter = 2, loss = 2, duplicate = 1}}
@(private = "file")
PRIMARIES := [6]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Steyr_AUG, .Spas12, .Ruger77}
@(private = "file")
SECONDARIES := [?]res.Weapon{.LAW, .USSOCOM, .Knife, .Chainsaw, .Shuriken}

@(test)
r13_payload :: proc(t: ^testing.T) {
	if !NETLAB_PAYLOAD do return
	lab := netlab.lab_open(t, {delay = 1}, map_name = "ctf_Mint")
	defer netlab.lab_close(lab)
	base := game.flag_base(&lab.sv.game.polymap, .Alpha_Flag) // they all fight here, because the ground is flat
	_, _, ok := netlab.lab_duel(lab, {base + {-80, -5}, base + {80, -5}})
	if !netlab.lab_expect(lab, ok, "both in") do return
	netlab.lab_lines(lab, PAYLOAD_LINES[:])
	netlab.lab_run(lab, 120)

	first := len(lab.net.packets)
	ruled := len(lab.rulings)
	squeezed := snapshots_squeezed(lab)
	word := lab.sv.words.next
	fired: [res.Weapon]int
	keys := game.Rng{netlab.SEED}
	moves: [2]game.Buttons
	ticks := 0
	for ; lab.net.now < LAST_TICK; ticks += 1 {
		payload_stage(lab, ticks)
		for c, i in lab.clients do payload_play(c, &moves[i], &keys, base, ticks % ROUND - i * 5)
		netlab.lab_tick(lab)
		if !snapshots_fit(lab, squeezed) do return
		for ; word < lab.sv.words.next; word += 1 {
			if shot, is := lab.sv.words.items[word % net.WIRE_QUEUE].word.(game.Shot); is do fired[shot.weapon] += 1
		}
	}

	seen: map[string]int // what happened on the server, and how many times
	defer delete(seen)
	for ruling in lab.rulings[ruled:] do seen[fmt.tprint(reflect.union_variant_typeid(ruling))] += 1
	bytes, count: [nettrace.Fake_Way][net.Msg_Kind]int
	most: [nettrace.Fake_Way]int
	total: [nettrace.Fake_Way]int
	for p in lab.net.packets[first:] {
		if p.what != .Message || p.copy_of != 0 do continue // duplicates are made by the fake network, we didn't send them
		bytes[p.way][p.kind] += len(p.data) * int(p.tries)
		count[p.way][p.kind] += int(p.tries)
		total[p.way] += len(p.data) * int(p.tries)
		most[p.way] = max(most[p.way], len(p.data))
	}

	now := Payload{player = f64(total[.Up]) / f64(len(lab.clients) * ticks), server = f64(total[.Down]) / f64(ticks)}
	said := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&said, "payload: a player sends %.3f bytes a tick on average, the server %.3f to both, over %d ticks", now.player, now.server, ticks)
	for way in nettrace.Fake_Way do for kind in net.Msg_Kind do if n := count[way][kind]; n > 0 {
		fmt.sbprintfln(&said, "  %-4v %-12v %6d sent, %8d bytes, %6.1f each", way, kind, n, bytes[way][kind], f64(bytes[way][kind]) / f64(n))
	}
	fmt.sbprintfln(&said, "  the largest: %d up, %d down; %v, %v", most[.Up], most[.Down], seen, fired)
	fmt.print(strings.to_string(said))

	if ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	// Make sure the match had everything we want to weigh in it, or the numbers mean little.
	for what in ([?]typeid{game.Damage, game.Kill, game.Respawn, game.Gun_Drop, game.Flag_Grab, game.Flag_Capture, game.Pickup}) {
		netlab.lab_expect(lab, seen[fmt.tprint(what)] > 0, "a %v in it", what)
	}
	for gun in SECONDARIES do netlab.lab_expect(lab, fired[gun] > 0, "the %v is used", gun)
	for gun in PRIMARIES[1:] do netlab.lab_expect(lab, fired[gun] > 0, "the %v is used", gun) // not the Eagles: that player switches guns before firing them
	netlab.lab_expect(lab, fired[.Frag_Grenade] > 0, "a grenade is thrown")
	for kind in ([?]net.Msg_Kind{.Client_State, .Chat}) do netlab.lab_expect(lab, count[.Up][kind] > 0, "a %v up", kind)
	for kind in ([?]net.Msg_Kind{.Snapshot, .Chat, .Text}) do netlab.lab_expect(lab, count[.Down][kind] > 0, "a %v down", kind)

	if payload_same(now.player, EXPECTED_PAYLOADS.player) && payload_same(now.server, EXPECTED_PAYLOADS.server) do return
	testing.expectf(t, false, `the bytes sent in play have changed:

  a player, on average      %s
  the server, to both       %s

  This test is here to give you rough idea how much you've affected payloads sizes between player and the server..
  It makes bots play exactly the same game every time and counts the bytes sent.
  Feel free to update the numbers in EXPECTED_PAYLOADS if you changed the netcode and you think its alright.
  If you dont know why this test broke, you're probably doing something wrong.

  EXPECTED_PAYLOADS :: Payload{{player = %.3f, server = %.3f}}
`, payload_change(now.player, EXPECTED_PAYLOADS.player), payload_change(now.server, EXPECTED_PAYLOADS.server), now.player, now.server)
}

// Equal to 3 decimals, as that's how EXPECTED_PAYLOADS is written.
@(private = "file")
payload_same :: proc(now, was: f64) -> bool {return abs(now - was) < 0.00051}

@(private = "file")
payload_change :: proc(now, was: f64) -> string {
	if payload_same(now, was) do return "as it was"
	return fmt.tprintf("%.3f -> %.3f bytes a tick (%+.3f, %+.2f%%)", was, now, now - was, (now - was) / max(was, 1) * 100)
}

// Scripted events: gives out guns, a flag and kits, and sends chat, at fixed ticks.
// Without them, the bots might never send some kinds of messages.
@(private = "file")
payload_stage :: proc(lab: ^netlab.Lab, at: int) {
	red, blue := lab.clients[0], lab.clients[1]
	if at % ROUND == 0 {
		for c, i in lab.clients {
			k := (at / ROUND * 2 + i) % len(PRIMARIES)
			c.loadout = {PRIMARIES[k], SECONDARIES[k % len(SECONDARIES)], .Rope if k == 3 else .Jets}
			for s in netlab.sides_of(lab, c) {
				s.loadout = c.loadout
				s.arsenal.primary = game.weapon_state(&lab.sv.game.resources, c.loadout.primary)
				s.arsenal.secondary = game.weapon_state(&lab.sv.game.resources, c.loadout.secondary)
				s.arsenal.primary.fire_count = 0
			}
		}
	}
	switch at % ROUND { // more than once, because John is often killed on his way home with it
	case 20, 320, 470:
		if me := netlab.server_of(lab, red); !me.vitals.dead do netlab.flag_put(lab, .Bravo_Flag, me.body.pos)
	}
	switch at {
	case 60:
		online.line_say(&red.line, "here they all come!", false, false)
		online.line_say(&red.line, "/victory", false, false)
	case 100:
		m := net.Msg_Text{place = .Screen, seconds = 2, scale = 1, color = {255, 255, 255, 255}}
		utils.short_string_set(&m.text, "a script's word")
		server.text_send(lab.sv, &m)
	case 140:
		online.line_say(&red.line, "cover me", true, false)
	case 220:
		game.thing_create(&lab.sv.game.world, &lab.sv.game.resources, .Medical_Kit, netlab.server_of(lab, blue).body.pos)
		game.thing_create(&lab.sv.game.world, &lab.sv.game.resources, .Grenade_Kit, netlab.server_of(lab, red).body.pos)
	}
}

// Presses a player's keys: moves at random near the base, shoots at the nearest enemy, takes a flag
// home. Throws a grenade, reloads, switches and drops guns at fixed ticks, so that each one happens.
@(private = "file")
payload_play :: proc(c: ^netlab.Lab_Client, move: ^game.Buttons, keys: ^game.Rng, base: utils.Vec2, at: int) {
	choices := [?]game.Buttons{{.Left}, {.Right}, {.Left, .Jump}, {.Right, .Jump}, {.Left, .Jet}, {.Right, .Jet}, {.Crouch}, {.Right, .Prone}, {}}
	if (at + 60) % 15 == 0 do move^ = choices[game.rng_below(keys, len(choices))]
	me := netlab.client_me(c)
	c.buttons = move^
	if off := me.body.pos.x - base.x; abs(off) > 250 || me.carrying.held != nil && me.team == .Alpha {
		c.buttons = c.buttons - {.Left, .Right, .Crouch, .Prone} + {.Left if off > 0 else .Right}
	}

	if me.arsenal.primary.weapon == .LAW do c.buttons = {.Crouch} // the LAW only fires while crouching

	near := f32(1e9)
	for &other in c.world.world.soldiers {
		if !other.active || other.vitals.dead || other.team == me.team do continue
		if d := utils.length(other.body.pos - me.body.pos); d < near do near, c.aim = d, other.body.pos + {0, -8}
	}
	switch at {
	case 40 ..< 70:   c.buttons += {.Throw}
	case 150 ..< 153: c.buttons += {.Reload}
	case 210 ..< 213, 310 ..< 313: c.buttons += {.Change}
	case 250 ..< 280: c.buttons += {.Drop} if me.arsenal.primary.weapon == .Shuriken else {.Fire} // shurikens are thrown with the drop key
	case 330 ..< 333: c.buttons += {.Drop}
	case 120 ..< 123: // don't shoot for a moment
	case:             if near < 600 && at %% 50 < 44 do c.buttons += {.Fire} // released now and then, because some guns need a new press for every shot
	}
}
