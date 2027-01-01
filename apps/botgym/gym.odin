package botgym

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

import sa "core:container/small_array"

import "../../core/bots"
import "../../core/game"
import "../../core/neural"
import res "../../core/resources"
import "../../core/utils"

// Many games at once for the bots to learn in, as a library the trainer (train.py) loads:
//
//   odin build apps/botgym -build-mode:shared -o:speed -no-bounds-check -out:build/botgym.so
//
// Every game has two teams of the same size, and a team is played by the trainer or by the
// game's own scripted bots. A step is THINK_TICKS of every game: the trainer's choices in,
// what each soldier senses and earned out. A soldier is a row: game * 2 * team size + its
// place, Alpha's first.

Reward :: enum {
	Kill,
	Death,
	Damage,   // a whole health's worth, dealt
	Hurt,     // the same, taken
	Grab,
	Return,
	Capture,  // the capturer's
	Team_Capture, // everyone's on the team; the other team loses it
	Way,      // a thousand units nearer the goal
	Suicide,
	Idle,     // a step alive
	Race,     // Way's, in a race
	Grenade,  // over Damage's, for a whole health's dealt by one
}

Player :: enum u8 {
	Learner,
	Scripted,
}

Tally :: struct #packed {
	kills, deaths, captures, against_kills, against_captures, shots, hits, suicides, grabs, returns, damage, ticks, grenade_kills, way: f32,
}

Env :: struct {
	g:        ^game.Game,
	scripts:  ^bots.Bots,
	minds:    [game.MAX_PLAYERS]neural.Mind,
	commands: [game.MAX_PLAYERS]game.Command,
	players:  [2]Player,
	race:     bool, // no enemies, no flags: from one place to the next, as fast as may be
	map_id:   int,
	left:     int, // ticks of this round yet
	rng:      game.Rng,
	cost:     [game.MAX_PLAYERS]f32, // of the way to the goal a soldier was on
	goal:     [game.MAX_PLAYERS]int, // which that was; -1 none
	shots:    [game.MAX_PLAYERS]u32,
	tally:    [2]Tally, // by team
	size:     int, // soldiers a side this round
	looks:    [2]^neural.Look, // the sides that look before they leap
}

Map :: struct {
	polymap: res.Poly_Map,
	chart:   ^neural.Chart,
	name:    string,
}

Gym :: struct {
	envs:     []Env,
	team:     int, // soldiers a team
	maps:     []Map,
	profiles: []res.Bot_Profile,
	rewards:  [Reward]f32,
	round_ticks: int,
	scatter:  f32, // the share of lives that begin anywhere on the map
	difficulty: i32, // the scripted bots'; below zero, that much with the aimbot; 0, any
	fewer:    f32, // the share of rounds with fewer than the team's soldiers a side
	guns:     res.Weapon_Set, // those given out; none for all
	// a step's
	choices:  [^]i32,
	senses:   [^]f32,
	earned:   [^]f32,
	ended:    [^]u8,
	alive:    [^]u8,
	resetting: bool,
	next:     int,
	threads:  []^thread.Thread,
	start:    sync.Sema,
	done:     sync.Sema,
	quit:     bool,
	racer:    neural.Net,
}

@(export)
gym_senses :: proc "c" () -> c.int {return neural.SENSES}

@(export)
gym_choices :: proc "c" () -> c.int {return neural.CHOICES}

@(export)
gym_tally :: proc "c" () -> c.int {return size_of(Tally) / size_of(f32)}

@(export)
gym_new :: proc "c" (envs, team, threads: c.int, seed: u64, maps, data: cstring) -> ^Gym {
	context = runtime.default_context()
	if os.set_working_directory(string(data)) != nil do return nil
	y := new(Gym)
	y.team = int(team)
	y.round_ticks = 90 * game.TICK_RATE
	y.difficulty = bots.DIFFICULTY_NORMAL
	y.profiles = res.bot_profiles_load("data")
	names := strings.split(string(maps), ",")
	y.maps = make([]Map, len(names))
	for name, i in names {
		polymap, ok := res.map_load("data", name)
		if !ok do return nil
		y.maps[i] = {polymap = polymap, name = strings.clone(name)}
		y.maps[i].chart = neural.chart_make(&y.maps[i].polymap)
	}
	y.envs = make([]Env, int(envs))
	for &e, i in y.envs {
		e.rng = {seed * 1000003 + u64(i) * 7919 + 1}
		e.g = new(game.Game)
		settings := game.DEFAULT_GAME_SETTINGS
		if i % 2 == 0 do settings.weapons = res.GATHER_WEAPONS
		if !game.game_init(e.g, settings, authority = true) do return nil
		e.scripts = new(bots.Bots)
	}
	y.threads = make([]^thread.Thread, int(threads))
	for &t in y.threads do t = thread.create_and_start_with_data(y, worker)
	return y
}

@(export)
gym_close :: proc "c" (y: ^Gym) {
	context = runtime.default_context()
	y.quit = true
	sync.sema_post(&y.start, len(y.threads))
	for t in y.threads {
		thread.join(t)
		thread.destroy(t)
	}
}

@(export)
gym_players :: proc "c" (y: ^Gym, env: c.int, alpha, bravo: u8) {
	y.envs[env].players = {Player(alpha), Player(bravo)}
}

@(export)
gym_race :: proc "c" (y: ^Gym, env: c.int, on: bool) {
	y.envs[env].race = on
}

// A side that looks before it leaps, by the racer of this file, trying so many ways.
@(export)
gym_look :: proc "c" (y: ^Gym, env, side: c.int, path: cstring, tries: c.int, dodges: bool) -> bool {
	context = runtime.default_context()
	if y.racer.width == 0 {
		data, read_err := os.read_entire_file(string(path), context.allocator)
		if read_err != nil do return false
		defer delete(data)
		err: neural.Net_Error
		if y.racer, err = neural.net_load(data); err != .None do return false
	}
	y.envs[env].looks[side] = neural.look_make(y.racer, int(tries))
	y.envs[env].looks[side].dodges = dodges
	return true
}

@(export)
gym_set :: proc "c" (y: ^Gym, rewards: [^]f32, round_seconds, scatter: f32, difficulty: c.int, guns: u32, fewer: f32) {
	for &r, i in y.rewards do r = rewards[int(i)]
	y.round_ticks = int(round_seconds * game.TICK_RATE)
	y.scatter = scatter
	y.difficulty = i32(difficulty)
	y.fewer = fewer
	y.guns = {}
	for w in res.Weapon do if guns & (1 << uint(w)) != 0 do y.guns += {w}
}

@(export)
gym_reset :: proc "c" (y: ^Gym, senses: [^]f32, alive: [^]u8) {
	y.senses, y.alive, y.resetting = senses, alive, true
	run(y)
}

@(export)
gym_step :: proc "c" (y: ^Gym, choices: [^]i32, senses, earned: [^]f32, ended, alive: [^]u8) {
	context = runtime.default_context()
	for &m in y.maps do neural.ways_trim(m.chart, 400) // nobody is at work now
	y.choices, y.senses, y.earned, y.ended, y.alive, y.resetting = choices, senses, earned, ended, alive, false
	run(y)
}

// The tallies since last asked, by env and team, Tally's numbers each.
@(export)
gym_tallies :: proc "c" (y: ^Gym, out: [^]Tally) {
	for &e, i in y.envs do for &t, k in e.tally {
		out[i * 2 + k] = t
		t = {}
	}
}

@(export)
gym_map :: proc "c" (y: ^Gym, env: c.int) -> c.int {return c.int(y.envs[env].map_id)}

@(private = "file")
run :: proc "contextless" (y: ^Gym) {
	sync.atomic_store(&y.next, 0)
	sync.sema_post(&y.start, len(y.threads))
	for _ in y.threads do sync.sema_wait(&y.done)
}

@(private = "file")
worker :: proc(data: rawptr) {
	y := (^Gym)(data)
	for {
		sync.sema_wait(&y.start)
		if y.quit do return
		for {
			i := sync.atomic_add(&y.next, 1)
			if i >= len(y.envs) do break
			if y.resetting {
				round_begin(y, &y.envs[i])
				look(y, i)
			} else do step(y, i)
			free_all(context.temp_allocator)
		}
		sync.sema_post(&y.done)
	}
}

@(private = "file")
gun_pick :: proc(y: ^Gym, e: ^Env) -> game.Loadout {
	pick :: proc(y: ^Gym, e: ^Env, first, last: res.Weapon) -> res.Weapon {
		for _ in 0 ..< 100 {
			gun := res.Weapon(int(first) + game.rng_below(&e.rng, int(last) - int(first) + 1))
			if y.guns == {} || gun in y.guns do return gun
		}
		return first
	}
	// a few come with a sidearm alone, as the game lets them
	return {primary = .Punch if game.rng_below(&e.rng, 30) == 0 else pick(y, e, .Desert_Eagles, .Minigun), secondary = pick(y, e, .USSOCOM, .Shuriken)}
}

// Somewhere open with ground under it.
@(private = "file")
anywhere :: proc(c: ^neural.Chart, rng: ^game.Rng) -> utils.Vec2 {
	for _ in 0 ..< 1000 {
		x, y := game.rng_below(rng, c.w), game.rng_below(rng, c.h)
		at := y * c.w + x
		if !c.solid[at] && c.clearance[at] >= 2 * neural.CELL && c.height[at] < 80 do return neural.cell_middle(c, x, y)
	}
	return {}
}

@(private = "file")
life_prepare :: proc(y: ^Gym, e: ^Env, i: int) {
	e.g.world.soldiers[i].loadout = gun_pick(y, e)
	e.g.world.spawns_set[i] = nil
	if f32(game.rng_below(&e.rng, 1000)) < y.scatter * 1000 {
		at := anywhere(y.maps[e.map_id].chart, &e.rng)
		if at != {} do e.g.world.spawns_set[i] = at
	}
}

@(private = "file")
round_begin :: proc(y: ^Gym, e: ^Env) {
	g := e.g
	e.map_id = game.rng_below(&e.rng, len(y.maps))
	// game_start_round, on a map shared by the games
	g.polymap = y.maps[e.map_id].polymap
	g.round = game.round_init(&g.settings)
	game.world_init(&g.world, &y.maps[e.map_id].polymap, g.settings.gravity, game.rng_next(&e.rng))
	g.world.rules = game.game_rules(g)
	game.things_place(&g.world, &g.resources)
	difficulty := y.difficulty
	if difficulty == 0 {
		any_of := [?]i32{100, 100, 50, 10, -100, -50}
		difficulty = any_of[game.rng_below(&e.rng, len(any_of))]
	}
	bots.bots_init(e.scripts, {difficulty = abs(difficulty), aimbot = difficulty < 0, miss_chance = 5}, nil, nil)
	e.size = y.team
	if f32(game.rng_below(&e.rng, 1000)) < y.fewer * 1000 do e.size = 1 + game.rng_below(&e.rng, y.team)
	if e.race do for &thing in g.world.things do if thing.kind == .Alpha_Flag || thing.kind == .Bravo_Flag do thing = {}
	n_even := game.rng_below(&e.rng, 2) == 0
	for i in 0 ..< 2 * y.team {
		id := game.Soldier_Id(i)
		e.minds[i] = {}
		e.goal[i] = -1
		if i % y.team >= e.size do continue
		life_prepare(y, e, i)
		g.world.soldiers[i].player.bot = true
		side := i / y.team
		if e.players[side] == .Scripted {
			profile := &y.profiles[game.rng_below(&e.rng, len(y.profiles))]
			bots.bots_attach(e.scripts, id, profile, game.rng_next(&e.rng))
		}
		team: res.Team = .Alpha if side == 0 else .Bravo
		if e.race do team = .Alpha if n_even else .Bravo // all of one, so none is an enemy
		game.soldier_place(g, id, team, remote = false)
		if e.race do race_on(y, e, i)
		e.shots[i] = g.world.soldiers[i].arsenal.shot_count
	}
	// not all rounds end at once
	e.left = y.round_ticks / 2 + game.rng_below(&e.rng, max(y.round_ticks, 1))
}

RACING :: 100 // for a goal

// The next place to run to: mostly a flag's, else anywhere.
@(private = "file")
race_on :: proc(y: ^Gym, e: ^Env, i: int) {
	mind := &e.minds[i]
	m := &y.maps[e.map_id]
	pos := e.g.world.soldiers[i].body.pos
	e.goal[i] = -1
	mind.homing = game.rng_below(&e.rng, 2) == 0
	for _ in 0 ..< 10 {
		at := anywhere(m.chart, &e.rng) if game.rng_below(&e.rng, 3) == 0 else neural.flag_home(&m.polymap, .Alpha if game.rng_below(&e.rng, 2) == 0 else .Bravo)
		mind.race = at
		if cost := neural.way_cost(m.chart, neural.way_to(m.chart, at), pos); cost > 400 && cost < neural.FAR do return
	}
}

@(private = "file")
look :: proc(y: ^Gym, n: int) {
	e := &y.envs[n]
	for i in 0 ..< 2 * y.team {
		row := n * 2 * y.team + i
		// 0 dead, 1 alive, 2 not in this round
		y.alive[row] = u8(!e.g.world.soldiers[i].vitals.dead) if i % y.team < e.size else 2
		if e.players[i / y.team] == .Scripted do continue
		if i % y.team >= e.size {
			for &v in y.senses[row * neural.SENSES:][:neural.SENSES] do v = 0
			continue
		}
		neural.sense(&e.minds[i], y.maps[e.map_id].chart, e.g, game.Soldier_Id(i), y.senses[row * neural.SENSES:][:neural.SENSES])
	}
}

@(private = "file")
step :: proc(y: ^Gym, n: int) {
	e := &y.envs[n]
	g := e.g
	soldiers := 2 * y.team
	earned := y.earned[n * soldiers:][:soldiers]
	for &r in earned do r = 0
	for i in 0 ..< soldiers do if e.players[i / y.team] == .Learner && i % y.team < e.size {
		choice: neural.Choice
		for &v, head in choice do v = y.choices[(n * soldiers + i) * len(neural.Head) + int(head)]
		if look := e.looks[i / y.team]; look != nil do choice = neural.look_ahead(look, y.maps[e.map_id].chart, g, &e.minds[i], game.Soldier_Id(i), choice, &e.rng)
		neural.choose(&e.minds[i], g, game.Soldier_Id(i), choice)
	}
	for _ in 0 ..< neural.THINK_TICKS {
		bots.bots_commands(e.scripts, g, nil, &e.commands)
		for i in 0 ..< soldiers do if e.players[i / y.team] == .Learner && i % y.team < e.size do e.commands[i] = neural.command(&e.minds[i], g, game.Soldier_Id(i))
		// game_tick, but for the history of where everyone was, which only a shot from
		// another machine is judged by, and which is most of the memory a game goes through
		g.world.rules = game.game_rules(g)
		game.world_step(&g.world, &g.resources, &e.commands, &g.output, g.authority)
		game.round_update(&g.round, &g.settings, &g.world, &g.resources, &g.output)
		bots.bots_hear(e.scripts, g)
		judge(y, e, earned)
	}
	e.left -= neural.THINK_TICKS
	for i in 0 ..< soldiers {
		side := i / y.team
		if i % y.team >= e.size do continue
		e.tally[side].ticks += neural.THINK_TICKS
		s := &g.world.soldiers[i]
		if s.arsenal.shot_count > e.shots[i] do e.tally[side].shots += f32(s.arsenal.shot_count - e.shots[i])
		e.shots[i] = s.arsenal.shot_count
		if e.players[side] == .Learner && !s.vitals.dead {
			earned[i] += y.rewards[.Idle]
			way_earn(y, e, i, earned)
		} else do e.goal[i] = -1
	}
	ended := e.left <= 0 || game.round_standing(&g.round)
	for i in 0 ..< soldiers do y.ended[n * soldiers + i] = u8(ended)
	if ended do round_begin(y, e)
	look(y, n)
}

// Nearer to what there is to do: their flag; with it, home; and our own when it is out.
@(private = "file")
way_earn :: proc(y: ^Gym, e: ^Env, i: int, earned: []f32) {
	chart := y.maps[e.map_id].chart
	mind := &e.minds[i]
	if target, racing := mind.race.?; racing {
		pos := e.g.world.soldiers[i].body.pos
		cost := neural.way_cost(chart, neural.way_to(chart, target), pos)
		if e.goal[i] == RACING && cost < neural.FAR && e.cost[i] < neural.FAR {
			nearer := clamp(e.cost[i] - cost, -200, 200)
			earned[i] += y.rewards[.Race] * nearer / 1000
			e.tally[i / y.team].way += nearer
		}
		e.goal[i], e.cost[i] = RACING, cost
		if utils.length(target - pos) < 40 || cost < 30 || cost >= neural.FAR do race_on(y, e, i)
		return
	}
	if y.rewards[.Way] == 0 do return
	me := game.Soldier_Id(i)
	at, flags := neural.goals_of(mind, e.g, me)
	if !flags do return
	s := &e.g.world.soldiers[i]
	theirs := neural.flag_of(&e.g.world, neural.foe_of(s.team))
	goal := neural.Goal.Their_Flag
	if theirs.holder == me do goal = .Our_Base
	else if theirs.holder != nil {
		goal = .Our_Flag
		at[goal] = neural.flag_of(&e.g.world, s.team).points[0] // where it is, whatever the bot knows
	}
	cost := neural.way_cost(chart, neural.way_to(chart, at[goal]), s.body.pos)
	if goal == .Our_Flag && !neural.flag_of(&e.g.world, s.team).in_base || goal != .Our_Flag {
		if e.goal[i] == int(goal) && cost < neural.FAR && e.cost[i] < neural.FAR {
			earned[i] += y.rewards[.Way] * clamp(e.cost[i] - cost, -200, 200) / 1000
		}
		e.goal[i], e.cost[i] = int(goal), cost
	} else do e.goal[i] = -1
}

@(private = "file")
judge :: proc(y: ^Gym, e: ^Env, earned: []f32) {
	r := &y.rewards
	for ruling in sa.slice(&e.g.output.rulings) {
		#partial switch v in ruling {
		case game.Damage:
			if v.attacker == v.target do continue
			share := clamp(min(v.amount, v.health_before), 0, game.DEFAULT_HEALTH) / game.DEFAULT_HEALTH
			earned[v.attacker] += r[.Damage] * share
			earned[v.target] += r[.Hurt] * share
			if v.weapon == .Frag_Grenade do earned[v.attacker] += r[.Grenade] * share
			e.tally[int(v.attacker) / y.team].hits += 1
			e.tally[int(v.attacker) / y.team].damage += share
		case game.Kill:
			side := int(v.target) / y.team
			earned[v.target] += r[.Death]
			e.tally[side].deaths += 1
			if v.killer == v.target {
				earned[v.target] += r[.Suicide]
				e.tally[side].suicides += 1
			} else {
				earned[v.killer] += r[.Kill]
				e.tally[1 - side].kills += 1
				if v.weapon == .Frag_Grenade do e.tally[1 - side].grenade_kills += 1
				e.tally[side].against_kills += 1
			}
			life_prepare(y, e, int(v.target))
		case game.Flag_Grab:
			earned[v.soldier] += r[.Grab]
			e.tally[int(v.soldier) / y.team].grabs += 1
		case game.Flag_Return:
			if who, any := v.returner.?; any {
				earned[who] += r[.Return]
				e.tally[int(who) / y.team].returns += 1
			}
		case game.Flag_Capture:
			side := int(v.soldier) / y.team
			earned[v.soldier] += r[.Capture]
			for &x, i in earned do x += r[.Team_Capture] if i / y.team == side else -r[.Team_Capture]
			e.tally[side].captures += 1
			e.tally[1 - side].against_captures += 1
		}
	}
}

// The game's own reading of a network (core/neural/net.odin), to hold against the trainer's.
@(export)
gym_net_load :: proc "c" (path: cstring) -> ^neural.Net {
	context = runtime.default_context()
	data, read_err := os.read_entire_file(string(path), context.allocator)
	if read_err != nil do return nil
	defer delete(data)
	net := new(neural.Net)
	err: neural.Net_Error
	net^, err = neural.net_load(data)
	return net if err == .None else nil
}

@(export)
gym_net_think :: proc "c" (net: ^neural.Net, senses: [^]f32, rows: c.int, out: [^]f32) {
	context = runtime.default_context()
	for i in 0 ..< int(rows) {
		neural.net_think(net, senses[i * neural.SENSES:][:neural.SENSES], (^[neural.CHOICES]f32)(&out[i * neural.CHOICES]))
		free_all(context.temp_allocator)
	}
}
