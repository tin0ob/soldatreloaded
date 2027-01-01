package bots_test

// The bots that learned to play (core/neural): they beat the original's at capture the
// flag, play the same game the same way twice, and leave to the original's what they never
// learned.

import sa "core:container/small_array"
import "core:log"
import "core:mem"
import "core:testing"

import "../../core/bots"
import "../../core/game"
import "../../core/neural"
import res "../../core/resources"
import "../../core/utils"

@(private = "file")
Outcome :: struct {
	kills, captures: [2]int, // the neural bots', the original's
	at:              [6]utils.Vec2, // where they all ended
}

// Two minutes of three on three, the neural bots on Alpha.
@(private = "file")
neural_match :: proc(t: ^testing.T, map_name: string, neural_difficulty: i32 = 10) -> (o: Outcome) {
	g := new(game.Game)
	defer {game.game_destroy(g); free(g)}
	learned, original := new(bots.Bots), new(bots.Bots)
	defer {bots.bots_destroy(learned); free(learned); free(original)}
	profiles := res.bot_profiles_load(game.DATA_DIR)
	defer delete(profiles)
	if !testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true) && game.game_start_round(g, map_name, seed = 5)) do return
	bots.bots_init(learned, {difficulty = neural_difficulty, neural = true}, nil, nil, game.DATA_DIR)
	bots.bots_init(original, {difficulty = bots.DIFFICULTY_NORMAL}, nil, nil)
	if !testing.expect(t, learned.neural != nil, "the network is read") do return
	for i in 0 ..< 6 {
		profile := &profiles[i % len(profiles)]
		bots.bots_attach(learned if i < 3 else original, game.Soldier_Id(i), profile, u64(i + 1))
		g.world.soldiers[i].player.bot = true
		g.world.soldiers[i].loadout = {profile.favourite, profile.secondary, .Jets}
		game.soldier_place(g, game.Soldier_Id(i), .Alpha if i < 3 else .Bravo, remote = false)
	}
	for _ in 0 ..< 120 * game.TICK_RATE {
		commands: [game.MAX_PLAYERS]game.Command
		bots.bots_commands(learned, g, nil, &commands)
		bots.bots_commands(original, g, nil, &commands)
		game.game_tick(g, &commands)
		bots.bots_hear(original, g)
		for ruling in sa.slice(&g.output.rulings) do #partial switch v in ruling {
		case game.Kill:         if v.killer != v.target do o.kills[int(v.killer) / 3] += 1
		case game.Flag_Capture: o.captures[int(v.soldier) / 3] += 1
		}
		free_all(context.temp_allocator)
	}
	for &at, i in o.at do at = g.world.soldiers[i].body.pos
	return
}

@(test)
the_neural_bots_beat_the_originals :: proc(t: ^testing.T) {
	o: Outcome // of four maps, as a match alone is as much luck
	for name in ([]string{"ctf_Ash", "ctf_Voland", "ctf_Steel", "ctf_Laos"}) {
		one := neural_match(t, name)
		o.kills += one.kills
		o.captures += one.captures
	}
	log.infof("kills %v, captures %v", o.kills, o.captures)
	testing.expect(t, o.captures[0] > o.captures[1], "more captures")
	testing.expect(t, o.kills[0] > o.kills[1], "more kills")
}

@(test)
the_neural_bots_play_the_same_twice :: proc(t: ^testing.T) {
	a, b := neural_match(t, "ctf_Voland"), neural_match(t, "ctf_Voland")
	testing.expect_value(t, a, b)
}

// They try their moves out in a world of their own (neural/look.odin): the game's is as it
// was, whatever they thought.
@(test)
looking_ahead_changes_nothing :: proc(t: ^testing.T) {
	g, before := new(game.Game), new(game.World)
	defer {game.game_destroy(g); free(g); free(before)}
	b := new(bots.Bots)
	defer {bots.bots_destroy(b); free(b)}
	if !testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true) && game.game_start_round(g, "ctf_Ash", seed = 2)) do return
	bots.bots_init(b, {difficulty = 10, neural = true}, nil, nil, game.DATA_DIR)
	if !testing.expect(t, b.neural != nil && b.neural.look != nil, "they look ahead") do return
	for i in 0 ..< 6 {
		bots.bots_attach(b, game.Soldier_Id(i), &{accuracy = 10}, u64(i + 1))
		g.world.soldiers[i].loadout = {.AK74, .USSOCOM, .Jets}
		game.soldier_place(g, game.Soldier_Id(i), .Alpha if i < 3 else .Bravo, remote = false)
	}
	for _ in 0 ..< 30 * game.TICK_RATE {
		mem.copy(before, &g.world, size_of(game.World))
		commands: [game.MAX_PLAYERS]game.Command
		bots.bots_commands(b, g, nil, &commands)
		if !testing.expect(t, mem.compare_ptrs(before, &g.world, size_of(game.World)) == 0, "the world is as it was") do return
		game.game_tick(g, &commands)
		free_all(context.temp_allocator)
	}
}

// A deathmatch map has no flags, which they know nothing without: the original's thinking
// plays, and walks its waypoints.
@(test)
without_flags_the_originals_play :: proc(t: ^testing.T) {
	g := new(game.Game)
	defer {game.game_destroy(g); free(g)}
	b := new(bots.Bots)
	defer {bots.bots_destroy(b); free(b)}
	settings := game.DEFAULT_GAME_SETTINGS
	settings.mode = .Deathmatch
	if !testing.expect(t, game.game_init(g, settings, authority = true) && game.game_start_round(g, "Arena", seed = 1)) do return
	bots.bots_init(b, {neural = true}, nil, nil, game.DATA_DIR)
	bots.bots_attach(b, 0, &{accuracy = 10}, 3)
	game.soldier_place(g, 0, .None, remote = false)
	start := g.world.soldiers[0].body.pos
	far: f32
	for _ in 0 ..< 600 {
		commands: [game.MAX_PLAYERS]game.Command
		bots.bots_commands(b, g, nil, &commands)
		game.game_tick(g, &commands)
		far = max(far, utils.length(g.world.soldiers[0].body.pos - start))
	}
	testing.expect(t, b.brains[0].current_waypoint != 0, "on the waypoints")
	testing.expect(t, far > 100, "it goes somewhere")
}

// No file, and files that aren't a network of these bots.
@(test)
a_network_must_be_of_these_bots :: proc(t: ^testing.T) {
	_, err := neural.net_load(nil)
	testing.expect_value(t, err, neural.Net_Error.Not_A_Network)
	header := neural.Net_Header{neural.NET_MAGIC, neural.SENSES + 1, 8, neural.CHOICES}
	_, err = neural.net_load(mem.ptr_to_bytes(&header))
	testing.expect_value(t, err, neural.Net_Error.Other_Senses)
	header.senses -= 1
	_, err = neural.net_load(mem.ptr_to_bytes(&header))
	testing.expect_value(t, err, neural.Net_Error.Cut_Short)
}

// From anywhere a soldier is placed on any capture the flag map there is a way to both
// flags.
@(test)
every_map_has_its_ways :: proc(t: ^testing.T) {
	names := utils.list_files(game.DATA_DIR + "/maps", ".pms")
	defer {for name in names do delete(name); delete(names)}
	for name in names {
		if len(name) < 4 || name[:4] != "ctf_" do continue
		m, ok := res.map_load(game.DATA_DIR, name)
		if !testing.expect(t, ok, name) do continue
		defer res.map_destroy(&m)
		c := neural.chart_make(&m)
		defer neural.chart_destroy(c)
		for team in ([2]res.Team{.Alpha, .Bravo}) {
			way := neural.way_to(c, neural.flag_home(&m, team))
			for s in m.spawnpoints do if s.active && (s.kind == .Alpha || s.kind == .Bravo) {
				testing.expectf(t, neural.way_cost(c, way, s.pos) < neural.FAR, "%s: no way from %v to %v's flag", name, s.pos, team)
			}
		}
	}
}
