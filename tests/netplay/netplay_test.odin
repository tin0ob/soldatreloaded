package netplay_test

// The netplay (apps/netplay): its lines, and a session of bots on them. On real sockets and
// the clock, each test on ports of its own, so they can run at once.
//
//   odin test tests/netplay

import "core:mem"
import "core:net"
import "core:os"
import "core:testing"
import "core:time"

import "../../apps/netplay"
import "../../core/game"
import network "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"

// What came of packets sent down a line, one every 5 ms, and answered by an echo at once.
@(private = "file")
Sent :: struct {
	at, back: time.Duration, // back is 0 for never
}

@(private = "file")
echoed :: proc(t: ^testing.T, port: int, line: netplay.Line_Settings, count: int) -> []Sent {
	server, server_err := net.make_bound_udp_socket(net.IP4_Loopback, port)
	player, player_err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
	testing.expect(t, server_err == nil && player_err == nil, "sockets")
	net.set_blocking(server, false)
	net.set_blocking(player, false)
	defer net.close(server)
	defer net.close(player)
	r := new(netplay.Relay)
	defer free(r)
	testing.expect(t, netplay.relay_open(r, {line}, port, port + 1), "the relay opens")
	defer netplay.relay_close(r)

	sent := make([]Sent, count)
	next, newest := 0, -1
	began := time.tick_now()
	for {
		now := time.tick_since(began)
		if next < count && now >= time.Duration(next) * 5 * time.Millisecond {
			number := [2]u8{u8(next), u8(next >> 8)}
			sent[next].at = now
			net.send_udp(player, number[:], {net.IP4_Loopback, port + 1})
			next += 1
		}
		if next == count && now > sent[count - 1].at + time.Second do break
		netplay.relay_step(r)
		buf: [16]u8
		for {
			n, from, err := net.recv_udp(server, buf[:])
			if err != nil do break
			net.send_udp(server, buf[:n], from)
		}
		netplay.relay_step(r)
		for {
			_, _, err := net.recv_udp(player, buf[:])
			if err != nil do break
			i := int(buf[0]) | int(buf[1]) << 8
			testing.expectf(t, i > newest, "in order: %d after %d", i, newest)
			newest = i
			sent[i].back = time.tick_since(began)
		}
		time.sleep(200 * time.Microsecond)
	}
	return sent
}

@(test)
ping_and_jitter :: proc(t: ^testing.T) {
	sent := echoed(t, 23180, {ping = 150, jitter = 40}, 200)
	defer delete(sent)
	least, most := time.Duration(max(i64)), time.Duration(0)
	for s in sent {
		if !testing.expect(t, s.back != 0, "none is lost") do return
		least, most = min(least, s.back - s.at), max(most, s.back - s.at)
	}
	testing.expectf(t, least >= 150 * time.Millisecond && least < 180 * time.Millisecond, "the least is the ping: %v", least)
	testing.expectf(t, most > 165 * time.Millisecond && most < 200 * time.Millisecond, "the most, the jitter over it: %v", most)
}

@(test)
loss :: proc(t: ^testing.T) {
	sent := echoed(t, 23182, {ping = 20, loss = 20}, 600)
	defer delete(sent)
	back := 0
	for s in sent do if s.back != 0 do back += 1
	testing.expectf(t, back > 324 && back < 444, "a fifth lost each way leaves 384 of 600: %d", back)
}

// 200 ms out at the end of every second, and nothing lost else.
@(test)
drops :: proc(t: ^testing.T) {
	sent := echoed(t, 23184, {ping = 20, drop_for = 200, drop_every = 1}, 600)
	defer delete(sent)
	for s in sent {
		into := s.at % time.Second
		// 20 ms either side of a drop, where it is out on the way back alone, or the clocks differ
		if into > 820 * time.Millisecond && into < 980 * time.Millisecond do testing.expectf(t, s.back == 0, "out at %v", s.at)
		if into > 20 * time.Millisecond && into < 770 * time.Millisecond do testing.expectf(t, s.back != 0, "through at %v", s.at)
	}
}

// Bots join over their lines, on their teams, with their weapons, and play; the server has
// each at the ping it was given.
@(test)
a_session :: proc(t: ^testing.T) {
	testing.expect(t, network.net_init(), "ENet")
	defer network.net_shutdown()
	setup := netplay.setup_default()
	setup.guns.m79 = false
	seats := [?]netplay.Seat {
		{name = "You"},
		{"Dutch", .Alpha, .Barrett, .Knife, {ping = 40, drop_every = 5}},
		{"Blain", .Bravo, .M79, .LAW, {ping = 150, drop_every = 5}},
		{"Poncho", .Bravo, .Minimi, .USSOCOM, {ping = 100, jitter = 10, drop_for = 100, drop_every = 1}},
	}
	s, why := netplay.session_start(&setup, seats[:], 23186, 23187, 23188)
	if !testing.expect(t, s != nil, why) do return
	time.sleep(12 * time.Second)
	now := netplay.session_now(s)
	for seat, i in seats[1:] {
		it := now[i + 1]
		if !testing.expectf(t, it.playing, "%s is in", seat.name) do continue
		over := it.ping - int(seat.line.ping)
		testing.expectf(t, over >= 0 && over < 45, "%s has a ping of %d: %d", seat.name, seat.line.ping, it.ping)
	}
	alpha, bravo := 0, 0
	for &soldier in s.sv.game.world.soldiers do if soldier.active {
		if soldier.team == .Alpha {
			alpha += 1
			testing.expect_value(t, soldier.loadout.primary, res.Weapon.Barrett)
		} else if soldier.team == .Bravo {
			bravo += 1
			testing.expect(t, soldier.loadout.primary != .M79, "nobody has what isn't allowed")
		}
	}
	testing.expect_value(t, alpha, 1)
	testing.expect_value(t, bravo, 2)
	netplay.session_stop(s)
}

// A moment marked from my game, kept with what every side had and every line carried: my
// game here is a world that only counts its ticks, two of them every other frame.
@(test)
a_moment_marked :: proc(t: ^testing.T) {
	testing.expect(t, network.net_init(), "ENet")
	defer network.net_shutdown()
	setup := netplay.setup_default()
	setup.before, setup.after = 2, 1
	seats := [?]netplay.Seat {
		{name = "You"},
		{"Dutch", .Alpha, .AK74, .Knife, {ping = 60, drop_every = 5}},
		{"Blain", .Bravo, .AK74, .Knife, {ping = 100, loss = 10, drop_every = 5}},
	}
	s, why := netplay.session_start(&setup, seats[:], 23190, 23191, 23192)
	if !testing.expect(t, s != nil, why) do return
	defer netplay.session_stop(s)

	mine: nettrace.Tap
	defer nettrace.tap_close(&mine)
	testing.expect(t, nettrace.tap_join(&mine, 23192), "my game is on the tap")
	sampler: nettrace.Sampler
	defer nettrace.sampler_destroy(&sampler)
	g := new(game.Game)
	defer free(g)
	began := time.tick_now()
	marked := false
	path: string
	heard := 0
	for path == "" && time.tick_since(began) < 25 * time.Second {
		due := u32(time.duration_seconds(time.tick_since(began)) * game.TICK_RATE / 2) * 2
		for g.world.tick < due {
			g.world.tick += 1
			at := nettrace.Side_At{slot = 7}
			testing.expect(t, nettrace.tap_send(&mine, .Sample, nettrace.sample(&sampler, g, "ctf_Ash", time.tick_now()._nsec, &at)), "a tick is told")
		}
		if !marked && time.tick_since(began) > 6 * time.Second {
			marked = true
			now := time.tick_now()._nsec
			for _ in 0 ..< 2 do nettrace.tap_send(&mine, .Mark, mem.ptr_to_bytes(&now)) // the key bounced: one all the same
		}
		for {
			kind, _ := nettrace.tap_take(&mine) or_break
			heard += int(kind == .Text)
		}
		_, bad, kept := netplay.capture_said(s)
		if !testing.expect(t, !bad, "it is kept") do return
		if kept != "" do path = kept
		time.sleep(2 * time.Millisecond)
	}
	if !testing.expect(t, path != "", "a file is made") do return
	defer os.remove(path)
	testing.expect(t, heard >= 1, "my game is told")

	it := new(nettrace.Trace)
	defer free(it)
	if error := nettrace.load(it, path); !testing.expect_value(t, error, "") do return
	defer nettrace.destroy(it)
	testing.expect_value(t, it.side_count, 4)
	count := len(it.ticks)
	testing.expectf(t, abs(count - 3 * game.TICK_RATE) <= 1, "two seconds and one: %d ticks", count)
	if testing.expect_value(t, len(it.marks), 1) do testing.expectf(t, abs(int(it.marks[0].tick) - 2 * game.TICK_RATE) <= 2, "the mark is in its place: %d", it.marks[0].tick)
	world := new(game.World)
	defer free(world)
	for side in 0 ..< it.side_count {
		last: u32
		odd := 0
		for i in 0 ..< count {
			if !testing.expectf(t, nettrace.world_next(it, side, i, world), "side %d has tick %d", side, i) do return
			if i > 0 && world.tick != last + 1 do odd += 1
			last = world.tick
		}
		testing.expectf(t, odd * 20 <= count, "side %d goes a tick a tick: %d don't", side, odd)
	}
	inspectors: [2]nettrace.Inspector
	for &i, bot in inspectors do nettrace.inspector_of(it, &i, bot + 1)
	defer for &i in inspectors do nettrace.inspector_destroy(&i)
	came, lost, wrong: [2]int
	for &p in it.packets {
		if !testing.expect(t, p.conn == 1 || p.conn == 2, "a bot's line") do return
		bot := p.conn - 1
		if p.fate == .Lost do lost[bot] += 1
		if p.fate == .Delivered do came[bot] += 1
		if p.what != .Message do continue
		if said := nettrace.inspect(&inspectors[bot], nettrace.packet_bytes(it, &p)); said.error != "" do wrong[bot] += 1
	}
	for bot in 0 ..< 2 do testing.expectf(t, came[bot] > count && wrong[bot] == 0, "bot %d's messages came (%d) and are read (%d not)", bot, came[bot], wrong[bot])
	testing.expectf(t, lost[0] == 0 && lost[1] * 100 >= 4 * came[1] && lost[1] * 100 <= 20 * came[1], "what the lines lost is there: %v of %v", lost, came)
}

// What the window keeps is what it reads.
@(test)
the_setup_is_kept :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // a setup's strings are for the program's life
	path := "../build/netplay_test.mjson"
	defer os.remove(path)
	first := netplay.setup_load("../build/there_is_none.mjson")
	testing.expect_value(t, len(first.bots), len(netplay.FIRST_BOTS))
	setup := netplay.setup_default()
	setup.map_name = "ctf_Mint"
	setup.guns.barrett = false
	setup.me = {150, 10, 2, 100, 5}
	testing.expect(t, netplay.setup_save(&setup, path), "written")
	read := netplay.setup_load(path)
	testing.expect_value(t, read.map_name, "ctf_Mint")
	testing.expect_value(t, read.guns, setup.guns)
	testing.expect_value(t, read.me, setup.me)
	if testing.expect_value(t, len(read.bots), len(setup.bots)) do for seat, i in read.bots do testing.expect_value(t, seat, setup.bots[i])
}
