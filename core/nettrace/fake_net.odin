package nettrace

import enet "vendor:ENet"

import "../game"
import "../network"

// A network made up in memory, for the tests: a server's Link and its clients' joined
// without sockets or a clock, every packet kept with what became of it. A tick passes when
// fake_net_step says so, and the line's faults come of a seed, so the same run is the same
// packets in the same ticks every time.
//
// While it is the thread's network.stand_in, every Link opened there is on it. The game
// can't tell: a Link has a host and peers as ENet's has, which hold nothing but the round
// trip and the address, and net_send, net_poll and the rest come here for them. It keeps ENet's promises, so what the game never sees on
// a real line it never sees here:
//
// - an unreliable packet comes once or not at all, and never after a newer one: a late one
//   is thrown away (Stale), as ENet throws it;
// - a reliable one always comes, in order, those behind it waiting: a lost one is sent
//   again after ENet's timeout, the round trip and four times its variance, doubled each
//   time;
// - the round trip is measured twice a second and smoothed as ENet smooths it.
//
// What it leaves out: ENet's throttle, its timeouts (a dead line stays open), datagrams
// shared by several messages, and loss of the acknowledgements alone.

// The line one way, as it is now: changed whenever a test likes.
Fake_Line :: struct {
	delay:     u32, // ticks
	jitter:    u32, // ticks a packet may come later still, at random
	loss:      u32, // percent lost; 100 is a line that is out
	duplicate: u32, // percent that come twice
}

Fake_Way :: enum u8 {
	Up,   // client to server
	Down, // server to client
}

Fake_Side :: enum u8 {
	Client,
	Server,
}

Fake_Fate :: enum u8 {
	Flying,    // on its way, or waiting to be sent again
	Delivered,
	Lost,
	Stale,     // came after a newer one: thrown away
	Duplicate, // came a second time: thrown away
	Unheard,   // the far side had closed
}

Fake_What :: enum u8 {
	Message,
	Connect,
	Disconnect,
}

Fake_Packet :: struct {
	id:       u32, // from 1, in the order sent
	conn:     int, // whose line: the client's number, from 0
	way:      Fake_Way,
	what:     Fake_What,
	reliable: bool,
	copy_of:  u32,      // the packet it came a second time of, 0 for none
	kind:     network.Msg_Kind, // of a message
	data:     []u8,
	seq:      u32, // among its way's and channel's, from 1
	sent:     u32, // the tick it was first sent
	due:      u32, // the tick it reaches the far side
	came:     u32, // the tick the far side polled it, when it did or threw it away
	tries:    u32, // times sent
	fate:     Fake_Fate,
	waiting:  bool, // lost, to be sent again at `retry`
	retry:    u32,
	timeout:  u32,  // ticks
}

Fake_Conn :: struct {
	net:     ^Fake_Net,
	id:      int,
	lines:   [Fake_Way]Fake_Line,
	peers:   [Fake_Side]enet.Peer, // the far end, as each side holds it
	ends:    [Fake_Side]Fake_End,
	open:    [Fake_Side]bool,
	flying:  [Fake_Way][dynamic]^Fake_Packet, // in the order sent
	sent:    [Fake_Way][2]u32, // the last seq sent, by channel
	newest:  [Fake_Way]u32,    // the newest unreliable seq delivered
	measured: bool,
}

// What a peer's `data` points at, which ENet leaves nil: whose end it is.
Fake_End :: struct {
	conn: ^Fake_Conn,
	side: Fake_Side,
}

Fake_Net :: struct {
	using stand_in: network.Stand_In,
	now:      u32,
	rng:      game.Rng,
	lines:    [Fake_Way]Fake_Line, // what a new connection begins with
	conns:    [dynamic]^Fake_Conn,
	packets:  [dynamic]^Fake_Packet, // every one sent, by id - 1
	listening: bool,
	port:     u16,
}

FAKE_PING_TICKS :: game.TICK_RATE / 2 // ENet's ping interval

fake_net_init :: proc(f: ^Fake_Net, seed: u64, lines: [Fake_Way]Fake_Line = {}) {
	f^ = {rng = {seed}, lines = lines}
	f.stand_in = {listen = fake_listen, connect = fake_connect, close = fake_close, poll = fake_poll, send = fake_send, disconnect = fake_disconnect_peer}
	f.conns = make([dynamic]^Fake_Conn)
	f.packets = make([dynamic]^Fake_Packet)
}

// After every Link on it is closed.
fake_net_destroy :: proc(f: ^Fake_Net) {
	for conn in f.conns {
		for flying in conn.flying do delete(flying)
		free(conn)
	}
	for p in f.packets {
		if p.copy_of == 0 do delete(p.data) // a copy shares its first's
		free(p)
	}
	delete(f.conns)
	delete(f.packets)
	f^ = {}
}

// A tick passes: what was lost and is due to be sent again goes, and the round trips are
// measured.
fake_net_step :: proc(f: ^Fake_Net) {
	f.now += 1
	for conn in f.conns {
		for way in Fake_Way {
			for p in conn.flying[way] {
				if p.waiting && f.now >= p.retry do launch(conn, p)
			}
		}
		if conn.measured && f.now % FAKE_PING_TICKS == 0 do measure(conn)
	}
}

// The line of client `id`, one way.
fake_net_line :: proc(f: ^Fake_Net, id: int, way: Fake_Way) -> ^Fake_Line {
	return &f.conns[id].lines[way]
}

@(private = "file")
fake_listen :: proc(s: ^network.Stand_In, l: ^network.Link, port: u16) -> bool {
	f := (^Fake_Net)(s)
	l^ = {}
	if f.listening do return false
	f.listening = true
	f.port = port
	l^ = {host = new(enet.Host)}
	return true
}

// False at once with nobody listening on `port`.
@(private = "file")
fake_connect :: proc(s: ^network.Stand_In, l: ^network.Link, port: u16) -> bool {
	f := (^Fake_Net)(s)
	l^ = {}
	if !f.listening || f.port != port do return false
	conn := new(Fake_Conn)
	conn.net = f
	conn.id = len(f.conns)
	conn.lines = f.lines
	for side in Fake_Side {
		conn.ends[side] = {conn, side}
		conn.peers[side].data = &conn.ends[side]
		conn.peers[side].roundTripTime = enet.PEER_DEFAULT_ROUND_TRIP_TIME
	}
	conn.peers[.Server].address = {host = u32(10) | u32(conn.id + 1) << 24, port = u16(50000 + conn.id)} // 10.0.0.n
	conn.peers[.Client].address = {host = u32(10), port = port}
	append(&f.conns, conn)
	l^ = {host = new(enet.Host), peer = &conn.peers[.Client]}
	post(conn, .Up, .Connect, .Invalid, nil, true)
	return true
}

@(private = "file")
fake_end :: proc(peer: network.Peer) -> ^Fake_End {
	return (^Fake_End)(peer.data) if peer != nil else nil
}

@(private = "file")
fake_send :: proc(peer: network.Peer, data: []u8, reliable: bool) -> bool {
	end := fake_end(peer)
	conn := end.conn
	if !conn.open[end.side] do return false
	buf: [network.MTU]u8
	kind, kept := message_kept(data, buf[:])
	post(conn, .Up if end.side == .Client else .Down, .Message, kind, kept, reliable)
	return true
}

// A goodbye behind what is queued already.
@(private = "file")
fake_disconnect_peer :: proc(peer: network.Peer) {
	fake_disconnect(fake_end(peer))
}

@(private = "file")
fake_disconnect :: proc(end: ^Fake_End) {
	if !end.conn.open[end.side] do return
	post(end.conn, .Up if end.side == .Client else .Down, .Disconnect, .Invalid, nil, true)
	end.conn.open[end.side] = false
}

@(private = "file")
fake_close :: proc(s: ^network.Stand_In, l: ^network.Link) {
	f := (^Fake_Net)(s)
	if l.peer != nil {
		end := fake_end(l.peer)
		if end.conn.open[.Client] do fake_disconnect(end)
		unheard(end.conn, .Down)
	} else {
		for conn in f.conns {
			fake_disconnect(&conn.ends[.Server])
			unheard(conn, .Up)
		}
		f.listening = false
	}
	free(l.host)
	l^ = {}
}

// The next thing come to this link, if any.
@(private = "file")
fake_poll :: proc(s: ^network.Stand_In, l: ^network.Link, e: ^network.Event) -> network.Event_Kind {
	if l.peer != nil do return conn_poll(fake_end(l.peer).conn, .Client, e)
	for conn in (^Fake_Net)(s).conns {
		if conn_poll(conn, .Server, e) != .None do return e.kind
	}
	return .None
}

@(private = "file")
conn_poll :: proc(conn: ^Fake_Conn, side: Fake_Side, e: ^network.Event) -> network.Event_Kind {
	f := conn.net
	way: Fake_Way = .Down if side == .Client else .Up
	flying := &conn.flying[way]
	for {
		p := next_come(flying, f.now)
		if p == nil do return .None
		p.came = f.now
		if !p.reliable {
			if p.seq <= conn.newest[way] {
				p.fate = .Duplicate if p.copy_of != 0 else .Stale
				if p.seq == conn.newest[way] do p.fate = .Duplicate
				continue
			}
			conn.newest[way] = p.seq
		}
		p.fate = .Delivered
		e.peer = &conn.peers[side]
		switch p.what {
		case .Connect:
			e.kind = .Connect
			conn.open[side] = true
			if side == .Server do post(conn, .Down, .Connect, .Invalid, nil, true)
			else {
				conn.measured = true
				measure(conn, first = true)
			}
		case .Disconnect:
			e.kind = .Disconnect
			fake_disconnect(&conn.ends[side]) // answered, so the side that asked hears it is over too
		case .Message:
			e.kind = .Message
			e.msg = p.kind
			e.size = copy(e.data[:], p.data)
		}
		return e.kind
	}
}

// The first come by `now`, taken off the line: the reliable ones in order, none past one
// still missing; then the unreliable, oldest first.
@(private = "file")
next_come :: proc(flying: ^[dynamic]^Fake_Packet, now: u32) -> ^Fake_Packet {
	at := -1
	for p, i in flying {
		if !p.reliable do continue
		if !p.waiting && p.due <= now do at = i
		break
	}
	if at < 0 {
		for p, i in flying {
			if !p.reliable && p.due <= now && (at < 0 || p.seq < flying[at].seq) do at = i
		}
	}
	if at < 0 do return nil
	p := flying[at]
	ordered_remove(flying, at)
	return p
}

@(private = "file")
post :: proc(conn: ^Fake_Conn, way: Fake_Way, what: Fake_What, kind: network.Msg_Kind, data: []u8, reliable: bool) {
	f := conn.net
	channel := network.CHANNEL_RELIABLE if reliable else network.CHANNEL_UNRELIABLE
	conn.sent[way][channel] += 1
	p := new(Fake_Packet)
	p^ = {
		id = u32(len(f.packets) + 1), conn = conn.id, way = way, what = what, kind = kind, reliable = reliable,
		seq = conn.sent[way][channel], sent = f.now,
	}
	if len(data) > 0 {
		p.data = make([]u8, len(data))
		copy(p.data, data)
	}
	from := &conn.peers[.Client if way == .Up else .Server]
	p.timeout = max((from.roundTripTime + 4 * from.roundTripTimeVariance) * game.TICK_RATE / 1000, 1)
	append(&f.packets, p)
	append(&conn.flying[way], p)
	launch(conn, p)
	if !reliable && p.fate == .Flying && chance(f, conn.lines[way].duplicate) {
		twin := new(Fake_Packet)
		twin^ = p^
		twin.id = u32(len(f.packets) + 1)
		twin.copy_of = p.id
		twin.due = arrival(f, &conn.lines[way])
		append(&f.packets, twin)
		append(&conn.flying[way], twin)
	}
}

// Onto the line, as the line is now: lost, or due.
@(private = "file")
launch :: proc(conn: ^Fake_Conn, p: ^Fake_Packet) {
	f := conn.net
	line := &conn.lines[p.way]
	p.tries += 1
	p.waiting = false
	if !chance(f, line.loss) {
		p.due = arrival(f, line)
		return
	}
	if p.reliable {
		p.waiting = true
		p.retry = f.now + p.timeout
		p.timeout *= 2
		return
	}
	p.fate = .Lost
	pop(&conn.flying[p.way]) // just put there
}

@(private = "file")
arrival :: proc(f: ^Fake_Net, line: ^Fake_Line) -> u32 {
	return f.now + line.delay + u32(game.rng_below(&f.rng, int(line.jitter) + 1))
}

@(private = "file")
chance :: proc(f: ^Fake_Net, percent: u32) -> bool {
	return percent > 0 && game.rng_below(&f.rng, 100) < int(percent)
}

@(private = "file")
unheard :: proc(conn: ^Fake_Conn, way: Fake_Way) {
	for p in conn.flying[way] do p.fate = .Unheard
	clear(&conn.flying[way])
}

// The round trip as a ping would find it now, smoothed as ENet does.
@(private = "file")
measure :: proc(conn: ^Fake_Conn, first := false) {
	f := conn.net
	if conn.lines[.Up].loss >= 100 || conn.lines[.Down].loss >= 100 do return
	ticks := arrival(f, &conn.lines[.Up]) + arrival(f, &conn.lines[.Down]) - 2 * f.now
	trip := max(ticks * 1000 / game.TICK_RATE, 1)
	for &peer in conn.peers {
		if first {
			peer.roundTripTime = trip
			peer.roundTripTimeVariance = (trip + 1) / 2
			continue
		}
		peer.roundTripTimeVariance -= peer.roundTripTimeVariance / 4
		if trip >= peer.roundTripTime {
			peer.roundTripTimeVariance += (trip - peer.roundTripTime) / 4
			peer.roundTripTime += (trip - peer.roundTripTime) / 8
		} else {
			peer.roundTripTimeVariance += (peer.roundTripTime - trip) / 4
			peer.roundTripTime -= (peer.roundTripTime - trip) / 8
		}
	}
}
