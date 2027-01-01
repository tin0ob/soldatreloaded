package netplay

import "core:net"
import "core:sync"
import "core:time"

import "../../core/game"
import "../../core/nettrace"

// The lines, simulated: every player's packets go to the server and back through a socket
// of the player's own here, which keeps each for half the ping and the jitter, loses some,
// and in a drop loses all. The game and the server at its ends are as they always are:
// ENet meets the delay and the loss as it would on a real line, its resending and its
// timeouts too.
//
// The packets of a line stay in order, as they nearly always do on a real one, so one late
// by the jitter holds up those behind it.

PASS :: 500 * time.Microsecond // between looks at the sockets

Way :: enum {Up, Down} // to the server; to the player

Held :: struct {
	due:  i64, // nanoseconds since the relay opened
	log:  int, // its number in the log
	data: []u8,
}

Relay_Line :: struct {
	front:    net.UDP_Socket, // the player's end
	back:     net.UDP_Socket, // the server's: another each time the player joins
	has_back: bool,
	joins:    int,
	player:   net.Endpoint,
	held:     [Way][dynamic]Held, // by when they are due
	last:     [Way]i64,           // the newest's due

	// shared with the other threads, under the relay's lock
	settings: Line_Settings,
	port:     int,  // the front's
	seen_as:  int,  // the port the server knows the player by, 0 for none yet
	out:      bool, // in a drop now
	carried:  int,
	lost:     int,
}

Relay :: struct {
	lock:   sync.Mutex,
	lines:  [MAX_SEATS]Relay_Line,
	count:  int,
	server: net.Endpoint,
	opened: time.Tick,
	rng:    game.Rng,

	// every datagram of the last `keep` nanoseconds, under the lock (capture.odin)
	log:    [dynamic]nettrace.Datagram,
	gone:   int, // how many there were before log[0]
	seen:   [MAX_SEATS]nettrace.Inspector, // by seat: what those before showed, for the snapshots in it are deltas
	keep:   i64,
}

// A line for each of `settings` to the server on `server_port`; the first's on `first_port`,
// the rest on any. False, and nothing to close, if a socket can't be had.
relay_open :: proc(r: ^Relay, settings: []Line_Settings, server_port, first_port: int) -> bool {
	r^ = {server = {net.IP4_Loopback, server_port}, opened = time.tick_now(), rng = {u64(time.now()._nsec) | 1}}
	for s, i in settings {
		socket, port, ok := socket_open(first_port if i == 0 else 0)
		if !ok {
			relay_close(r)
			return false
		}
		r.lines[i] = {front = socket, settings = s, port = port}
		r.count += 1
		nettrace.inspector_init(&r.seen[i])
	}
	return true
}

relay_close :: proc(r: ^Relay) {
	for &l in r.lines[:r.count] {
		net.close(l.front)
		if l.has_back do net.close(l.back)
		for &held in l.held {
			for h in held do delete(h.data)
			delete(held)
		}
	}
	for d in r.log do delete(d.data)
	delete(r.log)
	for &i in r.seen do nettrace.inspector_destroy(&i)
	r^ = {}
}

@(private = "file")
socket_open :: proc(port: int) -> (socket: net.UDP_Socket, bound: int, ok: bool) {
	err: net.Network_Error
	if socket, err = net.make_bound_udp_socket(net.IP4_Loopback, port); err != nil do return
	end, end_err := net.bound_endpoint(socket)
	if end_err != nil || net.set_blocking(socket, false) != nil {
		net.close(socket)
		return
	}
	return socket, end.port, true
}

// Whether a line with `s` is in a drop `now` nanoseconds in. The first comes when a whole
// `drop_every` has passed, and each seat's a little after the last's, so they aren't all
// out together.
drop_on :: proc(s: Line_Settings, seat: int, now: i64) -> bool {
	if s.drop_for <= 0 || s.drop_every <= 0 do return false
	every := i64(s.drop_every) * i64(time.Second)
	since := now - i64(seat) * every * 3 / 8 % every
	return since >= 0 && since % every >= every - min(i64(s.drop_for) * i64(time.Millisecond), every)
}

// What has come taken in, and what is due sent on. By one thread alone.
relay_step :: proc(r: ^Relay) {
	now := i64(time.tick_since(r.opened))
	for &l, seat in r.lines[:r.count] {
		sync.lock(&r.lock)
		s := l.settings
		sync.unlock(&r.lock)
		out := drop_on(s, seat, now)
		carried, lost := 0, 0
		buf: [2048]u8
		for {
			n, from, err := net.recv_udp(l.front, buf[:])
			if err == .Connection_Refused do continue // Windows', of a packet sent before
			if err != nil do break
			if !l.has_back || from != l.player do line_begin(r, &l, from) or_break
			if hold(r, seat, .Up, s, out, buf[:n], now) do carried += 1
			else do lost += 1
		}
		if l.has_back do for {
			n, _, err := net.recv_udp(l.back, buf[:])
			if err == .Connection_Refused do continue
			if err != nil do break
			if hold(r, seat, .Down, s, out, buf[:n], now) do carried += 1
			else do lost += 1
		}
		for &held, way in l.held {
			due := 0
			for due < len(held) && held[due].due <= now {
				if way == .Up do net.send_udp(l.back, held[due].data, r.server)
				else do net.send_udp(l.front, held[due].data, l.player)
				delete(held[due].data)
				log_came(r, held[due].log)
				due += 1
			}
			if due > 0 do remove_range(&held, 0, due)
		}
		sync.lock(&r.lock)
		l.out = out
		l.carried += carried
		l.lost += lost
		sync.unlock(&r.lock)
	}
	log_trim(r)
}

// The player joins, or joins again: the server's end is a new one, so it isn't taken for
// the player of before, and nothing of that one's goes on.
@(private = "file")
line_begin :: proc(r: ^Relay, l: ^Relay_Line, from: net.Endpoint) -> bool {
	back, port := socket_open(0) or_return
	if l.has_back do net.close(l.back)
	for &held in l.held {
		for h in held do delete(h.data)
		clear(&held)
	}
	l.back, l.has_back, l.player = back, true, from
	l.joins += 1
	sync.guard(&r.lock)
	l.seen_as = port
	return true
}

// A packet onto the line; false if it is lost.
@(private = "file")
hold :: proc(r: ^Relay, seat: int, way: Way, s: Line_Settings, out: bool, data: []u8, now: i64) -> bool {
	l := &r.lines[seat]
	lost := out || (s.loss > 0 && game.rng_below(&r.rng, 100) < int(s.loss))
	number := log_sent(r, seat, way, data, lost)
	if lost do return false
	late := i64(s.ping) * i64(time.Millisecond) / 2
	if s.jitter > 0 do late += i64(game.rng_below(&r.rng, int(s.jitter) * 1000 + 1)) * i64(time.Microsecond) / 2
	due := max(now + late, l.last[way] if len(l.held[way]) > 0 else 0)
	l.last[way] = due
	kept := make([]u8, len(data))
	copy(kept, data)
	append(&l.held[way], Held{due, number, kept})
	return true
}

// ---------------------------------------------------------------------------------
// The log

@(private = "file")
log_sent :: proc(r: ^Relay, seat: int, way: Way, data: []u8, lost: bool) -> int {
	kept := make([]u8, len(data))
	copy(kept, data)
	sync.guard(&r.lock)
	append(&r.log, nettrace.Datagram {
		conn = seat, join = r.lines[seat].joins, way = .Up if way == .Up else .Down, fate = .Lost if lost else .Flying,
		sent = time.tick_now()._nsec, data = kept,
	})
	return r.gone + len(r.log) - 1
}

@(private = "file")
log_came :: proc(r: ^Relay, number: int) {
	sync.guard(&r.lock)
	if number < r.gone do return
	d := &r.log[number - r.gone]
	d.fate, d.came = .Delivered, time.tick_now()._nsec
}

@(private = "file")
log_trim :: proc(r: ^Relay) {
	sync.guard(&r.lock)
	since := time.tick_now()._nsec - r.keep
	old := 0
	for old < len(r.log) && r.log[old].sent < since do old += 1
	if old < 16 do return // some at a time
	for &d in r.log[:old] {
		nettrace.datagram_see(&r.seen[d.conn], &d)
		delete(d.data)
	}
	free_all(context.temp_allocator)
	remove_range(&r.log, 0, old)
	r.gone += old
}

// A copy of the log, and of what was seen before it, the caller's.
relay_log :: proc(r: ^Relay, seen: ^[MAX_SEATS]nettrace.Inspector) -> []nettrace.Datagram {
	sync.guard(&r.lock)
	for i in 0 ..< r.count {
		nettrace.inspector_init(&seen[i])
		seen[i].snaps^ = r.seen[i].snaps^
		seen[i].states^ = r.seen[i].states^
	}
	copied := make([]nettrace.Datagram, len(r.log))
	copy(copied, r.log[:])
	for &d in copied {
		data := make([]u8, len(d.data))
		copy(data, d.data)
		d.data = data
	}
	return copied
}
