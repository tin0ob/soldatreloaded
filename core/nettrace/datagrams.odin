package nettrace

import "core:encoding/endian"

import "../network"

// What a real line carried, ENet's datagrams (its protocol.h), read for the messages in
// them: for the packets of a trace of a game on real sockets (live.odin), given as they
// would be by the network made up in memory.

// A datagram on its line.
Datagram :: struct {
	conn: int,
	join: int, // of the conn's, whose numbers begin again with each
	way:  Fake_Way,
	fate: Fake_Fate, // .Flying, .Delivered or .Lost
	sent, came: i64, // time.tick_now's
	data: []u8,
}

@(private = "file")
COMMAND_SIZES := [13]int{0, 8, 48, 44, 8, 4, 6, 8, 24, 8, 12, 16, 24} // by command, its data not in it
@(private = "file", rodata)
COMMAND_KINDS := [13]Command{1 = .Other, 2 = .Connect, 3 = .Other, 4 = .Disconnect, 5 = .Other, 6 = .Reliable, 7 = .Unreliable, 8 = .Fragment, 9 = .Unsequenced, 10 = .Other, 11 = .Other, 12 = .Fragment, 0 = .Other}

@(private = "file")
Command :: enum u8 {Other, Connect, Disconnect, Reliable, Unreliable, Unsequenced, Fragment}

// What ENet put in a datagram, one after another.
@(private = "file")
Part :: struct {
	command: Command,
	seq:     u16,
	data:    []u8, // a message's
}

// A datagram's parts from here: none for one that isn't ENet's.
@(private = "file")
parts_begin :: proc(data: []u8) -> []u8 {
	if len(data) < 4 do return nil
	flags, _ := endian.get_u16(data, .Big)
	if flags & 0x4000 != 0 do return nil // compressed, which ours never are: a server's query (network/query.odin)
	return data[4 if flags & 0x8000 != 0 else 2:]
}

@(private = "file")
part_next :: proc(rest: ^[]u8) -> (part: Part, ok: bool) {
	if len(rest) < 4 do return
	command := int(rest[0] & 0x0f)
	if command == 0 || command >= len(COMMAND_SIZES) || len(rest) < COMMAND_SIZES[command] do return
	size, held := COMMAND_SIZES[command], u16(0)
	part.seq, _ = endian.get_u16(rest[2:], .Big)
	part.command = COMMAND_KINDS[command]
	switch part.command {
	case .Reliable:                            held, _ = endian.get_u16(rest[4:], .Big)
	case .Unreliable, .Unsequenced, .Fragment: held, _ = endian.get_u16(rest[6:], .Big)
	case .Other, .Connect, .Disconnect:
	}
	if len(rest) < size + int(held) do return
	part.data = rest[size:][:held]
	rest^ = rest[size + int(held):]
	return part, true
}

// The streams' messages in a datagram seen by its line's inspector.
datagram_see :: proc(i: ^Inspector, d: ^Datagram) {
	rest := parts_begin(d.data)
	for part in part_next(&rest) do if part.command == .Unreliable do inspector_see(i, part.data)
}

// The messages of `datagrams`, in the order sent, onto the trace, whose tick 1 begins at
// `from` and which has all its ticks. One sent again is one packet, sent twice.
// `inspectors`, by connection, have seen what went before them all, and are used up.
datagrams_take :: proc(t: ^Trace, datagrams: []Datagram, inspectors: []Inspector, from: i64) {
	Sent :: struct {conn, join: int, way: Fake_Way, seq: u16}
	reliable := make(map[Sent]int, context.temp_allocator) // the packet it went in
	based := make([]bool, len(inspectors), context.temp_allocator) // its bases are taken
	for &d in datagrams {
		sent := tick_of(from, d.sent) + 1
		if sent < 1 {
			datagram_see(&inspectors[d.conn], &d)
			continue
		}
		if sent > len(t.ticks) do break
		if !based[d.conn] {
			based[d.conn] = true
			bases_take(t, d.conn, &inspectors[d.conn])
		}
		came := tick_of(from, d.came) + 1 if d.fate == .Delivered else 0
		fate := d.fate
		if came > len(t.ticks) do came, fate = 0, .Flying // after the end
		rest := parts_begin(d.data)
		for part in part_next(&rest) {
			p := Packet{conn = d.conn, way = d.way, fate = fate, reliable = part.command != .Unreliable, sent = u32(sent), came = u32(came), tries = 1}
			switch part.command {
			case .Other, .Unsequenced, .Fragment: continue // the game sends neither of those
			case .Connect:               p.what = .Connect
			case .Disconnect:            p.what = .Disconnect
			case .Reliable, .Unreliable: p.what = .Message
			}
			if part.command == .Reliable {
				key := Sent{d.conn, d.join, d.way, part.seq}
				if at, again := reliable[key]; again {
					first := &t.packets[at]
					first.tries += 1
					if first.came == 0 do first.came, first.fate = p.came, p.fate
					continue
				}
				reliable[key] = len(t.packets)
			}
			buf: [network.MTU]u8
			kept := part.data
			if p.what == .Message do p.kind, kept = message_kept(part.data, buf[:], secrets = false)
			p.id, p.at, p.len = u32(len(t.packets) + 1), len(t.bytes), len(kept)
			append(&t.bytes, ..kept)
			append(&t.packets, p)
		}
	}
}

// The newest snapshots and states `i` has seen, which those to come may be deltas on.
@(private = "file")
bases_take :: proc(t: ^Trace, conn: int, i: ^Inspector) {
	newest: u32
	for &frame in i.snaps do newest = max(newest, frame.tick)
	for &frame in i.snaps do if frame.tick != 0 && newest - frame.tick < network.STREAM_RING do append(&t.bases, Base{conn, frame})
	last: u32
	for &frame in i.states do last = max(last, frame.seq)
	for &frame in i.states do if frame.seq != 0 && last - frame.seq < network.STREAM_RING do append(&t.states, State_Base{conn, frame})
}

// A message's kind, and its bytes as they are kept: this machine's own ID is no part of a
// run, nor of a file kept of it; nor, unless `secrets`, are a password and a token. In `buf` if they aren't as they were.
@(private)
message_kept :: proc(data, buf: []u8, secrets := true) -> (kind: network.Msg_Kind, kept: []u8) {
	b := network.buffer_reader(data)
	network.msg_kind(&b, &kind)
	if !network.buffer_ok(&b) do return .Invalid, data
	if kind != .Hello do return kind, data
	m: network.Msg_Hello
	network.msg_hello(&b, &m)
	m.hwid = {}
	if !secrets do m.password, m.token = {}, {}
	return kind, network.build(buf, .Hello, network.msg_hello, &m)
}
