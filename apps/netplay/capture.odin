package netplay

import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/timezone"

import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"

// A moment marked, by a key in my game or the window's button, kept for the netview: how
// the server, my game and the bots each had the world, some seconds before and after, and
// what every line carried. The last seconds of it all are always in hand: a side's ticks in
// a ring (nettrace/live.odin), my game's sent here as it plays (nettrace/tap.odin), and the
// lines' datagrams in the relay's log. A while after the mark, a thread makes one trace of
// them, a tick for a tick.

CAPTURES_DIR :: "../build/netlab" // from assets/, where the netview lists them
CAPTURES_DIR_ELSE :: "netplay"    // in an install, which has no build/

MARKS_MOST :: 8     // being kept at a time
AGAIN_AFTER :: 500 * time.Millisecond // a mark sooner after the last is that one

Marked :: struct {
	s:      ^Session,
	at:     i64, // time.tick_now's
	before, after: i32,
	thread: ^thread.Thread,
	done:   bool,
}

Capture :: struct {
	locks:    [nettrace.SIDES]sync.Mutex,
	rings:    [nettrace.SIDES]nettrace.Ring, // the server, me, the bots: seat i is side i + 1
	server:   nettrace.Sampler, // the server's thread's
	bots:     [nettrace.SIDES]nettrace.Sampler, // each its bot's thread's
	keep:     i64, // nanoseconds, grown as more is asked for
	stopping: bool,

	lock:     sync.Mutex, // of the rest
	before, after: i32,
	marks:    [dynamic]i64, // every one, for those near another
	kept:     [dynamic]^Marked,
	said:     string, // of the last mark
	bad:      bool,
	path:     string, // the last kept

	listener: net.TCP_Socket,
	listens:  bool,
	tap:      nettrace.Tap, // the tap's thread's
	tapped:   bool, // my game is on it
	tell:     string, // for my game, to go by the tap
	taps:     ^thread.Thread,
}

@(private)
capture_open :: proc(s: ^Session, setup: ^Setup, port: int) {
	c := &s.capture
	capture_set(s, setup.before, setup.after)
	s.sv.hooks = {user = s, ticked = proc(user: rawptr) {
		s := (^Session)(user)
		capture_see(s, 0, s.sv.game, utils.short_string_text(&s.sv.map_name), nil)
	}}
	err: net.Network_Error
	c.listener, err = net.listen_tcp({net.IP4_Loopback, port})
	c.listens = err == nil && net.set_blocking(c.listener, false) == nil
	if !c.listens do log.warnf("port %d is taken: your own screen won't be in the moments you mark", port)
	c.taps = thread.create_and_start_with_poly_data(s, taps_run, context)
}

// The seconds a mark is to be kept with, from now.
capture_set :: proc(s: ^Session, before, after: i32) {
	c := &s.capture
	sync.guard(&c.lock)
	c.before, c.after = before, after
	// what is asked for of a mark not yet made, and some for the making
	keep := max(sync.atomic_load(&c.keep), i64(before + after + 3) * i64(time.Second))
	sync.atomic_store(&c.keep, keep)
	sync.guard(&s.relay.lock)
	s.relay.keep = keep
}

// The marks being kept are kept now, with what there is.
@(private)
capture_finish :: proc(s: ^Session) {
	c := &s.capture
	sync.atomic_store(&c.stopping, true)
	sync.lock(&c.lock) // none is begun after it
	sync.unlock(&c.lock)
	for m in c.kept do thread.destroy(m.thread)
}

// After every thread that tells it anything.
@(private)
capture_close :: proc(s: ^Session) {
	c := &s.capture
	thread.destroy(c.taps)
	for m in c.kept do free(m)
	nettrace.tap_close(&c.tap)
	if c.listens do net.close(c.listener)
	for &r in c.rings do nettrace.ring_destroy(&r)
	nettrace.sampler_destroy(&c.server)
	for &b in c.bots do nettrace.sampler_destroy(&b)
	delete(c.kept)
	delete(c.marks)
	delete(c.said)
	delete(c.path)
	delete(c.tell)
}

// The tick just run on `side`, by its own thread. The server's has no `client`.
@(private)
capture_see :: proc(s: ^Session, side: int, g: ^game.Game, map_name: string, client: ^nettrace.Side_At) {
	if side >= nettrace.SIDES do return // more bots than a trace has room for
	c := &s.capture
	sampler := &c.server if client == nil else &c.bots[side]
	ring_add(c, side, nettrace.sample(sampler, g, map_name, time.tick_now()._nsec, client))
}

@(private = "file")
ring_add :: proc(c: ^Capture, side: int, bytes: []u8) {
	sync.guard(&c.locks[side])
	nettrace.ring_push(&c.rings[side], bytes, time.tick_now()._nsec - sync.atomic_load(&c.keep))
}

// My game's line: what it sees goes in its ring, and its marks are made.
@(private = "file")
taps_run :: proc(s: ^Session) {
	c := &s.capture
	welcome := false
	for !sync.atomic_load(&s.done) {
		if c.listens do if socket, _, err := net.accept_tcp(c.listener); err == nil {
			nettrace.tap_over(&c.tap, socket) // the last to join is my game
			welcome = false
		}
		for {
			kind, data := nettrace.tap_take(&c.tap) or_break
			switch kind {
			case .Hello:
				version := nettrace.layout()
				welcome = len(data) == size_of(version) && mem.compare(data, mem.ptr_to_bytes(&version)) == 0
				if welcome {
					sync.guard(&c.locks[1])
					nettrace.ring_destroy(&c.rings[1])
				} else {
					said(c, true, "Your game is of another build: its screen won't be in what you mark. Run scripts/netplay.sh again.")
				}
			case .Sample:
				if welcome && nettrace.sample_sound(data) do ring_add(c, 1, data)
			case .Mark:
				at: i64
				if len(data) != size_of(at) do continue
				mem.copy(&at, raw_data(data), size_of(at))
				capture_mark(s, at)
			case .Text:
			}
		}
		sync.lock(&c.lock)
		c.tapped = c.tap.open && welcome
		tell := c.tell
		c.tell = ""
		sync.unlock(&c.lock)
		if tell != "" {
			nettrace.tap_send(&c.tap, .Text, transmute([]u8)tell)
			delete(tell)
		}
		free_all(context.temp_allocator)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
said :: proc(c: ^Capture, bad: bool, format: string, args: ..any) {
	sync.guard(&c.lock)
	delete(c.said)
	delete(c.tell)
	c.said = fmt.aprintf(format, ..args)
	c.tell = strings.clone(c.said)
	c.bad = bad
}

// How the last mark stands, for the window, in the temp allocator; and where it is, once
// it is.
capture_said :: proc(s: ^Session) -> (text: string, bad: bool, path: string) {
	c := &s.capture
	sync.guard(&c.lock)
	return strings.clone(c.said, context.temp_allocator), c.bad, strings.clone(c.path, context.temp_allocator)
}

capture_mark :: proc(s: ^Session, at: i64) {
	c := &s.capture
	m: ^Marked
	{
		sync.guard(&c.lock)
		if len(c.marks) > 0 && at - c.marks[len(c.marks) - 1] < i64(AGAIN_AFTER) do return
		keeping := 0
		for k in c.kept do if !sync.atomic_load(&k.done) do keeping += 1
		if keeping >= MARKS_MOST || sync.atomic_load(&c.stopping) do return
		append(&c.marks, at)
		m = new(Marked)
		m^ = {s = s, at = at, before = c.before, after = c.after}
		m.thread = thread.create_and_start_with_poly_data(m, marked_run, context)
		append(&c.kept, m)
	}
	said(c, false, "Marked: %d seconds before it, and the next %d", m.before, m.after)
}

@(private = "file")
marked_run :: proc(m: ^Marked) {
	c := &m.s.capture
	defer free_all(context.temp_allocator)
	defer sync.atomic_store(&m.done, true)
	over := m.at + i64(m.after) * i64(time.Second)
	for time.tick_now()._nsec < over + i64(200 * time.Millisecond) && !sync.atomic_load(&c.stopping) do time.sleep(20 * time.Millisecond)
	path, ok := marked_save(m, min(over, time.tick_now()._nsec))
	if !ok {
		said(c, true, "The moment couldn't be kept (%s)", path)
		return
	}
	said(c, false, "Kept: %s", os.base(path))
	sync.guard(&c.lock)
	delete(c.path)
	c.path = strings.clone(path)
}

// The trace of the moment, from its first tick to `to`, in a file: its path.
@(private = "file")
marked_save :: proc(m: ^Marked, to: i64) -> (path: string, ok: bool) {
	s, c := m.s, &m.s.capture
	rings: [nettrace.SIDES]nettrace.Ring
	defer for &r in rings do nettrace.ring_destroy(&r)
	for &r, side in rings {
		sync.guard(&c.locks[side])
		r = nettrace.ring_copy(&c.rings[side])
	}
	seen: [MAX_SEATS]nettrace.Inspector
	datagrams := relay_log(&s.relay, &seen)
	defer {
		for &i in seen do nettrace.inspector_destroy(&i)
		for d in datagrams do delete(d.data)
		delete(datagrams)
	}
	if len(rings[0].samples) == 0 do return "the server hasn't played yet", false

	first := nettrace.sample_head(rings[0].samples[0]) // the server's oldest in hand
	from := max(m.at - i64(m.before) * i64(time.Second), first.at)
	map_name := first.map_name // the map played as it was marked
	for bytes in rings[0].samples {
		head := nettrace.sample_head(bytes)
		if head.at <= m.at do map_name = head.map_name
	}

	t := new(nettrace.Trace)
	defer {
		nettrace.destroy(t)
		free(t)
	}
	// the sides there are: a trace's are the server and then clients, with none missing
	played: [nettrace.SIDES]nettrace.Ring
	lines := strings.builder_make(context.temp_allocator)
	played[0] = rings[0]
	t.side_count = 1
	t.sides[0].conn = -1
	utils.short_string_set(&t.sides[0].name, "Server")
	for side in 1 ..< nettrace.SIDES {
		seat := side - 1
		if seat >= s.count || len(rings[side].samples) == 0 do continue
		if nettrace.sample_head(rings[side].samples[len(rings[side].samples) - 1]).at < from do continue
		it := session_seat(s, seat)
		played[t.side_count] = rings[side]
		t.sides[t.side_count].conn = seat
		utils.short_string_set(&t.sides[t.side_count].name, it.name)
		t.side_count += 1
		fmt.sbprintf(&lines, "%s %s %d ms", "," if seat > 0 else "", it.name, it.line.ping)
	}
	if t.side_count < 2 do return "nobody is in the game", false
	t.map_name = map_name
	name := utils.short_string_text(&map_name)
	utils.short_string_set(&t.title, fmt.tprintf("netplay on %s:%s", name, strings.to_string(lines)))

	count := max(int((to - from) * game.TICK_RATE / i64(time.Second)), 1)
	nettrace.live_worlds(t, played[:t.side_count], name, from, count)
	nettrace.datagrams_take(t, datagrams, seen[:], from)
	{
		sync.guard(&c.lock)
		for at in c.marks {
			tick := nettrace.tick_of(from, at) + 1
			if tick >= 1 && tick <= count do nettrace.mark(t, u32(tick), .Moment, "marked")
		}
	}

	dir := CAPTURES_DIR if os.exists("../build") else CAPTURES_DIR_ELSE
	os.make_directory_all(dir)
	// when it was marked, by the clock on the wall
	at, _ := time.time_to_datetime(time.time_add(time.now(), time.Duration(m.at - time.tick_now()._nsec)))
	zone, _ := timezone.region_load("local", context.temp_allocator)
	if shifted, shifted_ok := timezone.datetime_to_tz(at, zone); shifted_ok do at = shifted
	path = fmt.tprintf("%s/netplay_%04d-%02d-%02d_%02d-%02d-%02d_%s%s", dir, at.year, at.month, at.day, at.hour, at.minute, at.second, name, nettrace.EXTENSION)
	return path, nettrace.save(t, path)
}
