package netlab_test

import "core:testing"

import "../../core/nettrace"
import net "../../core/network"

// The made-up network keeps ENet's promises.

@(private = "file")
Pair :: struct {
	f:              nettrace.Fake_Net,
	server, client: net.Link,
	peer:           net.Peer, // the client, as the server has it
}

@(private = "file")
pair_open :: proc(t: ^testing.T, p: ^Pair, seed: u64 = 1) {
	nettrace.fake_net_init(&p.f, seed)
	net.stand_in = &p.f
	testing.expect(t, net.net_listen(&p.server, "", 1, 1))
	testing.expect(t, !net.net_connect(&p.client, "lab", 2), "nobody listens there")
	testing.expect(t, net.net_connect(&p.client, "lab", 1))
	testing.expect(t, !net.net_send(p.client.peer, .Chat, {u8(net.Msg_Kind.Chat)}), "nothing goes before the line is up")
	e: net.Event
	testing.expect_value(t, net.net_poll(&p.server, &e, 0), net.Event_Kind.Connect)
	p.peer = e.peer
	testing.expect_value(t, net.net_poll(&p.client, &e, 0), net.Event_Kind.Connect)
}

@(private = "file")
pair_close :: proc(p: ^Pair) {
	net.net_close(&p.client)
	net.net_close(&p.server)
	net.stand_in = nil
	nettrace.fake_net_destroy(&p.f)
}

// `count` numbered packets sent one a tick, and the numbers as they came.
@(private = "file")
stream :: proc(p: ^Pair, count: int, reliable: bool, extra: int) -> [dynamic]u8 {
	got := make([dynamic]u8)
	for i in 0 ..< count + extra {
		nettrace.fake_net_step(&p.f)
		if i < count do net.net_send_reliable(p.client.peer, {u8(net.Msg_Kind.Chat), u8(i)}, reliable)
		e: net.Event
		for net.net_poll(&p.server, &e, 0) == .Message do append(&got, e.data[1])
	}
	return got
}

@(test)
unreliable_never_goes_back :: proc(t: ^testing.T) {
	p := new(Pair)
	defer free(p)
	pair_open(t, p)
	defer pair_close(p)
	nettrace.fake_net_line(&p.f, 0, .Up)^ = {delay = 3, jitter = 5, loss = 10, duplicate = 20}
	got := stream(p, 200, false, 20)
	defer delete(got)
	for i in 1 ..< len(got) do testing.expect(t, got[i] > got[i - 1], "each newer than the last")
	fates: [nettrace.Fake_Fate]int
	for packet in p.f.packets do if packet.what == .Message do fates[packet.fate] += 1
	testing.expect_value(t, fates[.Delivered], len(got))
	testing.expect(t, fates[.Lost] > 0 && fates[.Stale] > 0 && fates[.Duplicate] > 0, "some of each fault")
	testing.expect_value(t, fates[.Flying], 0)
}

@(test)
reliable_all_in_order :: proc(t: ^testing.T) {
	p := new(Pair)
	defer free(p)
	pair_open(t, p)
	defer pair_close(p)
	nettrace.fake_net_line(&p.f, 0, .Up)^ = {delay = 3, jitter = 5, loss = 30}
	got := stream(p, 200, true, 2000)
	defer delete(got)
	testing.expect_value(t, len(got), 200)
	for number, i in got do testing.expect_value(t, int(number), i)
}

// A line out for a second: what is reliable waits for it and comes.
@(test)
reliable_past_an_outage :: proc(t: ^testing.T) {
	p := new(Pair)
	defer free(p)
	pair_open(t, p)
	defer pair_close(p)
	line := nettrace.fake_net_line(&p.f, 0, .Up)
	line^ = {delay = 3, loss = 100}
	out := stream(p, 3, true, 57)
	defer delete(out)
	testing.expect_value(t, len(out), 0)
	line.loss = 0
	back := stream(p, 0, true, 200)
	defer delete(back)
	testing.expect_value(t, len(back), 3)
}

@(test)
delay_and_ping :: proc(t: ^testing.T) {
	p := new(Pair)
	defer free(p)
	pair_open(t, p)
	defer pair_close(p)
	for way in nettrace.Fake_Way do nettrace.fake_net_line(&p.f, 0, way)^ = {delay = 6}
	got := stream(p, 10, false, 1800)
	defer delete(got)
	testing.expect_value(t, len(got), 10)
	for packet in p.f.packets do if packet.what == .Message do testing.expect_value(t, packet.came - packet.sent, 6)
	ping := net.peer_ping(p.peer)
	testing.expectf(t, ping >= 190 && ping <= 200, "200 ms there and back (%d)", ping)
}

// Either side's goodbye is heard by the other, and answered.
@(test)
goodbyes :: proc(t: ^testing.T) {
	e: net.Event
	{
		p := new(Pair)
		defer free(p)
		pair_open(t, p)
		defer pair_close(p)
		net.peer_disconnect_later(p.peer)
		testing.expect_value(t, net.net_poll(&p.client, &e, 0), net.Event_Kind.Disconnect)
		testing.expect_value(t, net.net_poll(&p.server, &e, 0), net.Event_Kind.Disconnect)
	}
	{
		p := new(Pair)
		defer free(p)
		pair_open(t, p)
		defer pair_close(p)
		net.net_close(&p.client)
		testing.expect_value(t, net.net_poll(&p.server, &e, 0), net.Event_Kind.Disconnect)
	}
}
