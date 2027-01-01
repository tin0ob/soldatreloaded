package netplay

import "core:fmt"
import "core:time"

import "../../apps/client/online"
import "../../core/bots"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"

// A bot as a player is one: a client of its own, joined to the server over its line, which
// a neural bot plays from what that client shows. So its ping is a player's: it sees the
// others late, and is itself where it says it is.

Bot :: struct {
	line:    online.Line,
	world:   ^game.Game, // made on the first Map
	made:    bool,       // a world to play in
	brain:   bots.Bots,
	profile: ^res.Bot_Profile,
	rng:     game.Rng,
	loadout: game.Loadout,
	sequence: u32, // its last command's
	armed:   int, // the life the loadout is of, -1 for none
	asked:   int, // ticks since it last asked for its team
}

RETRY :: 2 * time.Second // before joining again, the line having gone

// A bot's whole life, on a thread of its own.
bot_run :: proc(s: ^Session, seat: int) {
	b := new(Bot)
	defer free(b)
	want := session_seat(s, seat)
	b.profile = &s.profiles[profile_named(s.profiles, want.name)]
	b.rng = {u64(time.now()._nsec) * u64(seat + 1) | 1}
	b.armed = -1
	bots.bots_init(&b.brain, {difficulty = s.difficulty, neural = true}, nil, nil, game.DATA_DIR)
	defer bots.bots_destroy(&b.brain)
	online.line_init_extra(&b.line)
	defer online.line_shutdown_extra(&b.line) // says goodbye
	defer if b.world != nil {
		game.game_destroy(b.world)
		free(b.world)
	}

	last := time.tick_now()
	joined_at: time.Tick
	owed: f64
	for !session_over(s) {
		if b.line.state == .Off && (joined_at == {} || time.tick_since(joined_at) > RETRY) {
			joined_at = time.tick_now()
			b.made = false
			bot_join(b, s, seat)
		}
		owed = min(owed + time.duration_seconds(time.tick_lap_time(&last)), 0.25)
		online.line_poll(&b.line, b.world if b.made else nil)
		if online.line_take_map(&b.line) do bot_map(b)
		ticked := false
		for owed >= 1.0 / game.TICK_RATE {
			owed -= 1.0 / game.TICK_RATE
			if !b.made || !online.line_live(&b.line) do continue
			bot_tick(b, session_seat(s, seat), s.off)
			at := nettrace.client_at(&b.line.stream, b.line.link.peer, b.line.slot, b.world)
			capture_see(s, seat + 1, b.world, utils.short_string_text(&b.line.map_name), &at)
			ticked = true
		}
		if ticked do online.line_flush(&b.line)
		free_all(context.temp_allocator)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
bot_join :: proc(b: ^Bot, s: ^Session, seat: int) {
	hello := net.Msg_Hello{look = bots.profile_look(b.profile), primary = .Punch, secondary = .USSOCOM}
	hello.name = utils.short_string(net.NAME_LEN, utils.short_string_text(&b.profile.name))
	online.line_connect(&b.line, fmt.tprintf("127.0.0.1:%d", session_port(s, seat)), hello)
}

// The round on the server's map, as the game's match makes it (match.world_make).
@(private = "file")
bot_map :: proc(b: ^Bot) {
	n := &b.line
	if b.world == nil {
		b.world = new(game.Game)
		if !game.game_init(b.world, game.DEFAULT_GAME_SETTINGS, authority = false) {
			free(b.world)
			b.world = nil
			return
		}
	}
	g := b.world
	g.settings.max_grenades = n.grenades
	g.settings.guns_off = n.guns_off
	g.settings.rope = n.rope
	g.settings.downroll = n.downroll
	g.settings.mode = n.mode
	b.made = game.game_start_round(g, utils.short_string_text(&n.map_name), seed = 1, data_dir = n.map_dir)
	if !b.made do return
	game.clear_output(&g.output)
	online.line_weapons_apply(n, g)
	online.line_clock_apply(n, g)
	g.settings.capture_limit = n.limit
	for slot in 0 ..< game.MAX_PLAYERS do if game.Soldier_Id(slot) != n.slot do bots.bots_detach(&b.brain, game.Soldier_Id(slot))
	if !bots.bots_has(&b.brain, n.slot) do bots.bots_attach(&b.brain, n.slot, b.profile, game.rng_next(&b.rng))
	bots.bots_new_round(&b.brain)
	b.armed = -1
}

// A tick of its client, as the game's match has it (match.online_step).
@(private = "file")
bot_tick :: proc(b: ^Bot, want: Seat, off: res.Weapon_Set) {
	n, g := &b.line, b.world
	me := &g.world.soldiers[n.slot]
	b.asked += 1
	if (!me.active || me.team != want.team) && b.asked > 2 * game.TICK_RATE {
		b.asked = 0
		online.line_say(n, "/team 1" if want.team == .Alpha else "/team 2", false, false)
	}
	// its weapons are of the life to come: picked as it dies, or before its first
	if life := int(me.vitals.life) + 1 if me.active && me.vitals.dead else 0; b.armed < 0 || (life > 0 && b.armed != life) {
		primaries, secondaries := PRIMARIES, SECONDARIES
		b.armed = life
		b.loadout = {gun_pick(want.primary, primaries[:], off, &b.rng), gun_pick(want.secondary, secondaries[:], off, &b.rng), .Jets}
	}

	me.loadout = b.loadout
	online.line_begin_tick(n, g, 0)
	commands: [game.MAX_PLAYERS]game.Command
	for &s, i in g.world.soldiers {
		s.remote = game.Soldier_Id(i) != n.slot
		if s.remote do commands[i] = game.soldier_last_command(&s, online.line_quiet(n, game.Soldier_Id(i)))
	}
	names: [game.MAX_PLAYERS]string
	own: [game.MAX_PLAYERS]game.Command
	bots.bots_commands(&b.brain, g, &names, &own)
	b.sequence += 1
	commands[n.slot] = {sequence = b.sequence, buttons = own[n.slot].buttons, aim = own[n.slot].aim}
	game.game_tick(g, &commands)
	bots.bots_hear(&b.brain, g)
	online.line_tick(n, g)
}
