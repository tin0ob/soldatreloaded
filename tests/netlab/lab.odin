package netlab_test

import "core:fmt"
import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/demo"
import "../../apps/client/online"
import "../../apps/server"
import "../../core/game"
import "../../core/bots"
import net "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"

// The netlab: a real server and real clients in one process, on a network made up in
// memory (core/nettrace/fake_net.odin), a tick at a time. Nothing in it reads a clock or
// opens a socket, so a run is the same every time, and the tests run side by side.
//
//   odin test tests/netlab
//   odin test tests/netlab -define:NETLAB_SAVE=true     and every run kept, for apps/netview
//
// A tick (lab_tick) is the network's, then the server's (it hears what has come, ticks,
// and says its snapshots), then each client's in order: hears, ticks on its buttons and
// aim, says its state. So over a line of no delay a client has a snapshot the tick it is
// made, and the server a client's state the tick after.

SEED :: u64(0x5EED)
NETLAB_NEURAL :: #config(NETLAB_NEURAL, false) // the clients' bots play by the network they learned with

Lab_Client :: struct {
	line:    online.Line,
	world:   ^game.Game, // made on the first Map
	made:    bool,       // a world to play in
	id:      int,        // its connection on the network
	sequence: u32,
	buttons: game.Buttons, // held until changed
	aim:     utils.Vec2,
	loadout: game.Loadout,
	interp:  int, // the player's cl_interp: frames kept in hand
	claims:  Maybe(utils.Vec2), // a cheat's: where it tells the server it stands, wherever it does
	rulings: [dynamic]game.Ruling, // the server's, as they came out here
	corrections: sa.Small_Array(64, Correction), // what the server's word moved on this screen in the last tick (corrections.odin)
	watched: bool, // for those to be kept: hits_tick asks for it, and the cost benchmarks don't pay for it
	demo:    demo.Recorder, // the round as this client's own game would have recorded it (demos.odin)
	brain:   ^bots.Bots, // a bot's that plays it from what it shows, instead of buttons and aim (lab_play)
	aside:   proc "c" (), // called before and after the brain's part of a tick, which is no part of a client's cost; and no demo is kept (tests/benchmark/cpu_cost_test.odin)
}

Lab :: struct {
	t:       ^testing.T,
	net:     nettrace.Fake_Net,
	config:  res.Server_Config,
	sv:      ^server.Server,
	clients: [dynamic]^Lab_Client,
	frames:  [dynamic]Lab_Frame,   // every tick's end (trace.odin)
	rulings: [dynamic]game.Ruling, // the server's
	told:    bool,                 // a failure's trace has been written
	trace:   nettrace.Trace,       // the run whole, for the viewer (trace.odin)
	name:    string,               // its files' name
}

// `note` tells a test's runs on the same line apart, in what is kept of them. With `gather` it is a
// gather server, its accounts in a database in memory, and it picks its maps itself.
lab_open :: proc(t: ^testing.T, line: nettrace.Fake_Line = {}, seed := SEED, note := "", map_name := "ctf_Ash", gather := false, loc := #caller_location) -> ^Lab {
	lab := new(Lab)
	lab_name(lab, loc.procedure, line, note)
	utils.short_string_set(&lab.trace.map_name, map_name)
	lab.t = t
	nettrace.fake_net_init(&lab.net, seed, {.Up = line, .Down = line})
	net.stand_in = &lab.net
	nettrace.words_ready()
	lab.config = res.DEFAULT_SERVER_CONFIG
	lab.config.server.hostname = "Netlab"
	lab.config.bots.alpha, lab.config.bots.bravo = 0, 0
	lab.sv = new(server.Server)
	ok := server.server_init(lab.sv, {config = &lab.config, data_dir = game.DATA_DIR, first_map = map_name, weapons = res.GATHER_WEAPONS, gather = gather, gather_db = ":memory:"})
	assert(ok, "the lab's server starts")
	lab.sv.rng = {seed} // not the clock's, and its first round again of it
	if gather {
		lab.sv.gather.rng = {seed + 1}
		lab.sv.profiles = res.bot_profiles_load(game.DATA_DIR) // for lab_play: such a server has no bots of its own
		assert(server.round_start(lab.sv, utils.short_string_text(&lab.sv.gather.dm_maps[0]))) // the waiting room, and not on a map of the clock's
		game.round_pause(&lab.sv.game.round, true) // as it is until two play there
	} else do assert(game.game_start_round(lab.sv.game, map_name, seed = game.rng_next(&lab.sv.rng)))
	return lab
}

lab_close :: proc(lab: ^Lab) {
	if NETLAB_SAVE && len(lab.frames) > 0 do lab_save(lab) // none of a gather's are kept: a trace has one map
	net.stand_in = &lab.net
	defer net.stand_in = nil
	nettrace.destroy(&lab.trace)
	delete(lab.name)
	for c in lab.clients {
		online.line_shutdown_extra(&c.line)
		if c.world != nil {
			game.game_destroy(c.world)
			free(c.world)
		}
		demo.recorder_close(&c.demo)
		delete(c.rulings)
		if c.brain != nil do bots.bots_destroy(c.brain)
		free(c.brain)
		free(c)
	}
	delete(lab.clients)
	delete(lab.frames)
	delete(lab.rulings)
	server.server_destroy(lab.sv)
	free(lab.sv)
	nettrace.fake_net_destroy(&lab.net)
	free(lab)
}

// How the two of the scenes look, told apart by more than their shirts.
JOHN :: game.Look{skin = {0xE6, 0xB4, 0x78, 255}, hair = {0x4A, 0x30, 0x20, 255}, hair_style = .Army}
KATE :: game.Look{gostek = .Female, skin = {0xF0, 0xC8, 0xA0, 255}, hair = {0xF2, 0xC8, 0x4B, 255}, hair_style = .Mullet}

// A client connecting from now.
lab_join :: proc(lab: ^Lab, name: string, token := "") -> ^Lab_Client {
	c := new(Lab_Client)
	c.loadout = {primary = .AK74, secondary = .Knife}
	online.line_init_extra(&c.line)
	hello := net.Msg_Hello{primary = .AK74, secondary = .Knife}
	utils.short_string_set(&hello.name, name)
	utils.short_string_set(&hello.token, token)
	hello.look = KATE if name == "Kate" else JOHN
	lab_connect(lab, c, hello)
	append(&lab.clients, c)
	if side := len(lab.clients); side < nettrace.SIDES {
		lab.trace.sides[side].conn = c.id
		utils.short_string_set(&lab.trace.sides[side].name, name)
		lab.trace.side_count = side + 1
	}
	return c
}

// On a new connection from now; its old one closed, if it had one.
lab_connect :: proc(lab: ^Lab, c: ^Lab_Client, hello: net.Msg_Hello) {
	net.stand_in = &lab.net
	online.line_disconnect(&c.line)
	c.id, c.made = len(lab.net.conns), false
	online.line_connect(&c.line, fmt.tprintf("lab:%d", server.server_port(lab.sv)), hello)
}

lab_tick :: proc(lab: ^Lab) {
	lab_step(lab)
	lab_see(lab)
	free_all(context.temp_allocator)
}

// A tick that isn't kept.
lab_step :: proc(lab: ^Lab) {
	net.stand_in = &lab.net // of the labs this thread has open, this one's
	nettrace.fake_net_step(&lab.net)
	server.server_pump(lab.sv, server.TICK_SECONDS)
	for c in lab.clients do client_tick(c)
}

lab_run :: proc(lab: ^Lab, ticks: int) {
	for _ in 0 ..< ticks do lab_tick(lab)
}

// Run until `done` of the client; false if `most` ticks go by first.
lab_until :: proc(lab: ^Lab, c: ^Lab_Client, done: proc(lab: ^Lab, c: ^Lab_Client) -> bool, most := 600) -> bool {
	for _ in 0 ..< most {
		lab_tick(lab)
		if done(lab, c) do return true
	}
	return false
}

// The client through the join and onto a team, its soldier placed. False if it isn't in
// time.
lab_enter :: proc(lab: ^Lab, c: ^Lab_Client, team: int) -> bool {
	lab_until(lab, c, proc(lab: ^Lab, c: ^Lab_Client) -> bool {return c.made && c.line.stream.stats.arrived > 0}) or_return
	online.line_say(&c.line, fmt.tprintf("/team %d", team), false, false) or_return
	return lab_until(lab, c, playing)
}

// The client played from now by one of the game's own bots, on what the client shows: as
// late as a player on its line would see it.
lab_play :: proc(c: ^Lab_Client, profile: ^res.Bot_Profile, seed: u64, difficulty: i32 = bots.DIFFICULTY_NORMAL, neural := NETLAB_NEURAL) {
	if c.brain != nil do bots.bots_destroy(c.brain)
	else do c.brain = new(bots.Bots)
	bots.bots_init(c.brain, {difficulty = difficulty, neural = neural}, nil, nil, game.DATA_DIR)
	bots.bots_attach(c.brain, c.line.slot, profile, seed)
}

// Six in, three on three: the first three on Alpha, the others on Bravo, with `loadouts` from
// their first life and each on its own of `lines` once it is in, if given. False, and the test
// failed, if one isn't in in time.
lab_six :: proc(lab: ^Lab, loadouts: []game.Loadout = nil, lines: []nettrace.Fake_Line = nil, loc := #caller_location) -> bool {
	for i in 0 ..< 6 {
		c := lab_join(lab, fmt.tprintf("P%d", i))
		if loadouts != nil do c.loadout = loadouts[i]
		lab_expect(lab, lab_enter(lab, c, 1 if i < 3 else 2), "client %d in", i, loc = loc) or_return
		if lines != nil do lab.net.conns[c.id].lines = {.Up = lines[i], .Down = lines[i]}
	}
	return true
}

// Each client's own line, both ways, from now.
lab_lines :: proc(lab: ^Lab, lines: []nettrace.Fake_Line) {
	for c, i in lab.clients do lab.net.conns[c.id].lines = {.Up = lines[i], .Down = lines[i]}
}

// Every client played by a bot (lab_play), each of a profile that `rng` picks.
lab_play_all :: proc(lab: ^Lab, rng: ^game.Rng) {
	profiles := lab.sv.profiles
	for c in lab.clients {
		profile := &profiles[game.rng_next(rng) % u64(len(profiles))]
		lab_play(c, profile, game.rng_next(rng))
	}
}

// The client's part of a tick, as the game's match has it (match.online_step).
client_tick :: proc(c: ^Lab_Client) {
	n := &c.line
	if c.aside == nil do n.tap, n.tap_user = demo_tap, c
	online.line_poll(n, c.world if c.made else nil)
	if online.line_take_map(n) {
		if c.world == nil {
			c.world = new(game.Game)
			assert(game.game_init(c.world, game.DEFAULT_GAME_SETTINGS, authority = false))
		}
		c.made = world_make(n, c.world)
		assert(c.made, "the client makes the map's world")
		if c.brain != nil do bots.bots_new_round(c.brain)
	}
	if c.made && online.line_live(n) {
		c.world.world.soldiers[n.slot].player.look = n.hello.look // as the game's client has its own
		client_me(c).loadout = c.loadout
		if c.aside == nil do demo_follow(c)
		before := new_clone(c.world.world, context.temp_allocator) if c.watched else nil
		online.line_begin_tick(n, c.world, c.interp)
		if c.watched do corrections_see(c, before)
		view := c.world.world.tick
		commands := commands_of_others(n, c.world)
		if c.brain != nil {
			if c.aside != nil do c.aside()
			names: [game.MAX_PLAYERS]string
			own := new([game.MAX_PLAYERS]game.Command, context.temp_allocator)
			bots.bots_commands(c.brain, c.world, &names, own)
			c.buttons, c.aim = own[n.slot].buttons, own[n.slot].aim
			if c.aside != nil do c.aside()
		}
		c.sequence += 1
		commands[n.slot] = {sequence = c.sequence, buttons = c.buttons, aim = c.aim}
		game.game_tick(c.world, &commands)
		if c.brain != nil {
			if c.aside != nil do c.aside()
			bots.bots_hear(c.brain, c.world)
			if c.aside != nil do c.aside()
		}
		for ruling in sa.slice(&c.world.output.rulings) do append(&c.rulings, ruling)
		if at, lies := c.claims.?; lies {
			me := client_me(c)
			really := me.body.pos
			me.body.pos = at
			online.line_tick(n, c.world)
			me.body.pos = really
		} else do online.line_tick(n, c.world)
		online.line_smooth(n, 1.0 / game.TICK_RATE, f32(res.DEFAULT_CLIENT_CONFIG.network.smooth) / 1000) // the frame drawn after it
		if c.aside == nil do demo_tick(c, view, commands[n.slot])
	}
	online.line_flush(n)
}

// The client's soldier as it has it, and as the server has it.
client_me :: proc(c: ^Lab_Client) -> ^game.Soldier {
	return &c.world.world.soldiers[c.line.slot]
}

server_of :: proc(lab: ^Lab, c: ^Lab_Client) -> ^game.Soldier {
	return &lab.sv.game.world.soldiers[c.line.slot]
}

// Both, for a scene to set up: some of a soldier is its client's to say and the rest the
// server's, and what is changed on the wrong side alone is put back.
sides_of :: proc(lab: ^Lab, c: ^Lab_Client) -> [2]^game.Soldier {
	return {server_of(lab, c), client_me(c)}
}

// In the game: its soldier alive on both sides.
playing :: proc(lab: ^Lab, c: ^Lab_Client) -> bool {
	if !c.made || !online.line_live(&c.line) do return false
	me, there := client_me(c), server_of(lab, c)
	return me.active && !me.vitals.dead && there.active && me.vitals.life == there.vitals.life
}

// Where a duel stands: the flat middle of ctf_Ash, in the open.
DUEL := [2]utils.Vec2{{-60, -130}, {60, -130}}
SOLO := utils.Vec2{-60, -130} // and one alone: its left

// Whether nothing of the client's joining is still going on, so that a scene shows the line
// and not the join: its soldier stands where the server has it, with the same gun as ready;
// its view has no more frames waiting than it means to keep. It begins with too many, on a
// short line above all, and is rid of them a few at a time over a second or more. What jitter does to them goes on for as long as the line does.
settled :: proc(lab: ^Lab, c: ^Lab_Client) -> bool {
	me, there := client_me(c), server_of(lab, c)
	if me.body.pos != there.body.pos || there.body.pos != there.body.old_pos do return false
	if me.arsenal.primary != there.arsenal.primary || me.vitals.cease_fire != there.vitals.cease_fire do return false
	view := &c.line.stream
	return int(view.newest) - int(c.world.world.tick) < view.interp + net.STREAM_VIEW_SLACK
}

// Two on opposite teams facing each other across the flat, without their spawn protection,
// their guns loaded, standing still. They are placed there every life, at DUEL or where `at`
// says, with `guns` in hand; the second on a line of its own if `second` is given, from the
// start. False if they aren't in and settled in time.
lab_duel :: proc(lab: ^Lab, at := DUEL, guns := [2]res.Weapon{.AK74, .AK74}, second: Maybe(nettrace.Fake_Line) = nil) -> (a, b: ^Lab_Client, ok: bool) {
	at := at
	a, b = lab_join(lab, "John"), lab_join(lab, "Kate")
	if line, given := second.?; given do lab.net.conns[b.id].lines = {.Up = line, .Down = line}
	a.loadout.primary, b.loadout.primary = guns[0], guns[1]
	ok = lab_place(lab, at[:])
	return
}

// One alone, John, as either of a duel is: for what takes no one else to happen or to see it.
lab_solo :: proc(lab: ^Lab, at := SOLO, gun := res.Weapon.AK74) -> (john: ^Lab_Client, ok: bool) {
	john = lab_join(lab, "John")
	john.loadout.primary = gun
	ok = lab_place(lab, {at})
	return
}

// The lab's clients in, each on a team of its own and at its place in `at`, ready and settled.
@(private = "file")
lab_place :: proc(lab: ^Lab, at: []utils.Vec2) -> bool {
	for c, i in lab.clients {
		lab_until(lab, c, proc(lab: ^Lab, c: ^Lab_Client) -> bool {return c.made && c.line.stream.stats.arrived > 0}) or_return
		lab.sv.game.world.spawns_set[c.line.slot] = at[i]
		lab_enter(lab, c, i + 1) or_return
	}
	for c in lab.clients {
		for s in sides_of(lab, c) {
			s.vitals.cease_fire = -1
			s.arsenal.primary.ammo = lab.sv.game.resources.weapons[s.arsenal.primary.weapon].stats.ammo // the M79 comes empty
			s.arsenal.primary.fire_count = 0
		}
	}
	return lab_until(lab, lab.clients[0], proc(lab: ^Lab, _: ^Lab_Client) -> bool {
		for c in lab.clients do if !settled(lab, c) do return false
		return true
	})
}

// The client's soldier aimed at `target`'s middle as the client has it.
aim_at :: proc(c, target: ^Lab_Client) {
	c.aim = c.world.world.soldiers[target.line.slot].body.pos + {0, -8}
}

say :: proc(lab: ^Lab, c: ^Lab_Client, text: string) {
	lab_note(lab, "client %d says %s", c.id, text)
	online.line_say(&c.line, text, false, false)
}

// Everyone's line, both ways, from now.
line_all :: proc(lab: ^Lab, line: nettrace.Fake_Line) {
	lab_note(lab, "the line: %s", line_said(line))
	for conn in lab.net.conns do conn.lines = {.Up = line, .Down = line}
}

// The round on the server's map in `g`, as the game's match makes it (match.world_make).
world_make :: proc(n: ^online.Line, g: ^game.Game) -> bool {
	g.settings.max_grenades = n.grenades
	g.settings.guns_off = n.guns_off
	g.settings.rope = n.rope
	g.settings.downroll = n.downroll
	g.settings.mode = n.mode
	game.game_start_round(g, utils.short_string_text(&n.map_name), seed = 1, data_dir = n.map_dir) or_return
	game.clear_output(&g.output)
	online.line_weapons_apply(n, g)
	online.line_clock_apply(n, g)
	g.settings.capture_limit = n.limit
	return true
}

// Everyone but me on the keys they were last heard with (match.online_step).
commands_of_others :: proc(n: ^online.Line, g: ^game.Game) -> (commands: [game.MAX_PLAYERS]game.Command) {
	for &s, i in g.world.soldiers {
		s.remote = game.Soldier_Id(i) != n.slot
		if s.remote do commands[i] = game.soldier_last_command(&s, online.line_quiet(n, game.Soldier_Id(i)))
	}
	return
}
