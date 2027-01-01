package netplay

import "core:fmt"
import "core:log"
import "core:sync"
import "core:thread"
import "core:time"

import "../../apps/server"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"

// A session: the game's own server, the lines (relay.odin) and the bots (bot.odin), each on
// a thread, in this program. My game is the game itself, a program of its own, joined to
// the port of my line.

SERVER_PORT :: 23090
MY_PORT :: 23080 // my line's, the same every time, so a game left open can join again
TAP_PORT :: 23091 // where my game says how it has the world (capture.odin)

// How a player is doing now, for the window.
Seat_Now :: struct {
	playing: bool, // on the server
	ping:    int,  // as the server measures it
	out:     bool, // in a drop
	kills:   i32,
	deaths:  i32,
}

Session :: struct {
	config:     res.Server_Config,
	maps:       [1]string,
	sv:         ^server.Server,
	relay:      Relay,
	profiles:   []res.Bot_Profile,
	difficulty: i32,
	off:        res.Weapon_Set, // the weapons not allowed
	count:      int, // of the seats taken
	lock:       sync.Mutex,
	seats:      [MAX_SEATS]Seat,     // as they are to be from now, under the lock
	now:        [MAX_SEATS]Seat_Now, // under the lock
	over:       bool, // the bots stop
	done:       bool, // and then the server and the lines
	bots:       [MAX_SEATS]^thread.Thread,
	host:       ^thread.Thread,
	lines:      ^thread.Thread,
	capture:    Capture,
}

// Everything up, on `setup`: `seats` are me and the bots. Nil, with why, if it can't be.
session_start :: proc(setup: ^Setup, seats: []Seat, server_port := SERVER_PORT, my_port := MY_PORT, tap_port := TAP_PORT) -> (s: ^Session, why: string) {
	nettrace.words_ready()
	s = new(Session)
	s.count = len(seats)
	copy(s.seats[:], seats)
	s.difficulty = setup.difficulty
	s.off = setup_off(setup.guns, setup.shuriken)
	s.maps[0] = setup.map_name
	s.config = res.DEFAULT_SERVER_CONFIG
	s.config.server.hostname = "Netplay"
	s.config.server.rcon = false
	s.config.server.shuriken = setup.shuriken
	s.config.guns = setup.guns
	s.config.maps = s.maps[:]
	s.config.network.flooding_packets = 100_000 // a line back from a drop isn't flooding
	admins := [?]res.Admin_Entry{{"127.0.0.1", "Netplay"}} // /map, /pause and the rest are mine
	s.config.admins = admins[:]
	s.sv = new(server.Server)
	if !server.server_init(s.sv, {config = &s.config, data_dir = game.DATA_DIR, first_map = setup.map_name, port = u16(server_port), ip = "127.0.0.1", weapons = res.GATHER_WEAPONS}) {
		free(s.sv)
		free(s)
		return nil, fmt.tprintf("The server didn't start. Is another netplay open? (port %d)", server_port)
	}
	s.config.admins = nil // read by now, and not kept
	s.profiles = res.bot_profiles_load(game.DATA_DIR)
	lines: [MAX_SEATS]Line_Settings
	for seat, i in seats do lines[i] = seat.line
	if len(s.profiles) == 0 {
		why = "There are no bots in data/bots."
	} else if !relay_open(&s.relay, lines[:len(seats)], server_port, my_port) {
		why = fmt.tprintf("My line couldn't be opened. Is another netplay open? (port %d)", my_port)
	}
	if why != "" {
		server.server_destroy(s.sv)
		free(s.sv)
		delete(s.profiles)
		free(s)
		return nil, why
	}
	capture_open(s, setup, tap_port)
	s.host = thread.create_and_start_with_poly_data(s, host_run, context)
	s.lines = thread.create_and_start_with_poly_data(s, lines_run, context)
	for i in 1 ..< s.count do s.bots[i] = thread.create_and_start_with_poly_data2(s, i, bot_run, context)
	return s, ""
}

session_stop :: proc(s: ^Session) {
	capture_finish(s) // a moment still being kept is, as far as it got
	sync.atomic_store(&s.over, true)
	for t in s.bots do if t != nil do thread.destroy(t) // waits for it
	sync.atomic_store(&s.done, true)
	thread.destroy(s.host)
	thread.destroy(s.lines)
	capture_close(s)
	relay_close(&s.relay)
	server.server_destroy(s.sv)
	free(s.sv)
	delete(s.profiles)
	free(s)
}

session_over :: proc(s: ^Session) -> bool {
	return sync.atomic_load(&s.over)
}

// The seat as it is to be: a line set takes at once, a weapon on the next life.
session_seat :: proc(s: ^Session, seat: int) -> Seat {
	sync.guard(&s.lock)
	return s.seats[seat]
}

session_set :: proc(s: ^Session, seats: []Seat) {
	sync.lock(&s.lock)
	copy(s.seats[:s.count], seats)
	sync.unlock(&s.lock)
	sync.guard(&s.relay.lock)
	for seat, i in seats[:min(len(seats), s.count)] do s.relay.lines[i].settings = seat.line
}

session_now :: proc(s: ^Session) -> [MAX_SEATS]Seat_Now {
	sync.guard(&s.lock)
	return s.now
}

// The port the seat's player joins.
session_port :: proc(s: ^Session, seat: int) -> int {
	return s.relay.lines[seat].port // set before the threads began
}

@(private = "file")
host_run :: proc(s: ^Session) {
	last := time.tick_now()
	for !sync.atomic_load(&s.done) {
		if !server.server_pump(s.sv, time.duration_seconds(time.tick_lap_time(&last))) {
			log.error("the server has stopped: its map couldn't be loaded")
			return
		}
		now_see(s)
		free_all(context.temp_allocator)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
lines_run :: proc(s: ^Session) {
	for !sync.atomic_load(&s.done) {
		relay_step(&s.relay)
		time.sleep(PASS)
	}
}

// Who is on the server and how they do, told from one another by the port of their line.
@(private = "file")
now_see :: proc(s: ^Session) {
	ports: [MAX_SEATS]int
	now: [MAX_SEATS]Seat_Now
	{
		sync.guard(&s.relay.lock)
		for &l, i in s.relay.lines[:s.count] do ports[i], now[i].out = l.seen_as, l.out
	}
	for &player, slot in s.sv.players {
		if player.peer == nil || !player.joined do continue
		for port, i in ports[:s.count] {
			if port == 0 || int(player.peer.address.port) != port do continue
			tally := &s.sv.game.world.soldiers[slot].tally
			now[i].playing = true
			now[i].ping = int(net.peer_ping(player.peer))
			now[i].kills, now[i].deaths = tally.kills, tally.deaths
		}
	}
	sync.guard(&s.lock)
	s.now = now
}
