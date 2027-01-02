package netlab_test

import "core:fmt"
import "core:log"
import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/online"
import "../../apps/server"
import "../../core/game"
import net "../../core/network"
import "../../core/nettrace"
import "../../core/utils"

// A whole gather: a real gather server and six signed-in clients, from the queue to the stats
// screen and back. They accept, vote for three maps, and bots play those out for real. The vote
// goes to all six for the third map, which takes a win each: so the strong bots are Alpha's on
// the first and the third map, and Bravo's on the second.
//
// Each player does what its own screen asks of it. Nothing is skipped or put in place on the
// server, but its limits: a map lasts for 30 seconds, and one or two captures win it.
//
//   odin test tests/netlab -define:ODIN_TEST_NAMES=netlab_test.gather_on_a_clean_line
//
// The on-screen menus aren't in it, and neither is the lobby that sends six to a gather server:
// apps/server/lobby_test.odin has that.

@(private = "file")
GATHER_SEED :: #config(GATHER_SEED, 7)
@(private = "file")
MAPS := [3]struct {name: string, strong: net.Gather_Side, captures: i32} {
	{"ctf_newLava", .Alpha, 1}, // over at the capture
	{"ctf_Spark", .Bravo, 1},
	{"ctf_Mint", .Alpha, 2}, // and this one as likely by the clock
}
@(private = "file")
MAP_SECONDS :: 30
@(private = "file")
STRONG, WEAK :: 101, 300 // the bots' difficulty, lower is better. At 100 they think ahead, which takes ten times as long
@(private = "file")
THINKS :: 90             // ticks a player takes to answer what its screen asks
@(private = "file")
RESOLVED :: 15 * game.TICK_RATE // a vote not over by then has lost someone's: it has a minute
@(private = "file")
MOST :: 5 * 60 * game.TICK_RATE // the whole of it is about two minutes

@(private = "file")
SEEN := [?]net.Gather_Phase{.Idle, .Accept, .Vote, .Playing, .Vote, .Playing, .Vote, .Playing, .Honour, .Results, .Idle}

@(private = "file")
Player :: struct {
	account: i64,
	mmr:     i32,
	slot:    game.Soldier_Id,
	side:    net.Gather_Side,
	phases:  sa.Small_Array(32, net.Gather_Phase), // as its screen had them
	since:   int, // the tick of the last
	done:    bool, // what that asked of it
	out:     int, // the tick its line is back, 0 if it isn't cut
}

@(private = "file")
Count :: struct {
	kills, deaths, grabs, captures: i64,
}

@(test)
gather_on_a_clean_line :: proc(t: ^testing.T) {
	gather(t, {delay = 1}, false)
}

// A ping of 150 with jitter and loss; and a voter is cut off as they vote, another as the map
// changes, and a third disconnects in the middle of a map and comes back.
@(test)
gather_on_a_bad_line :: proc(t: ^testing.T) {
	gather(t, {delay = 4, jitter = 2, loss = 3}, true)
}

@(private = "file")
gather :: proc(t: ^testing.T, line: nettrace.Fake_Line, trouble: bool) {
	lab := lab_open(t, line, GATHER_SEED, gather = true)
	defer lab_close(lab)
	sv := lab.sv
	g := &sv.gather
	players: [6]Player
	for &p, i in players {
		name, token := fmt.tprintf("P%d", i), fmt.tprintf("token-%d", i)
		p.mmr = i32(1000 + 20 * i)
		p.account = server.gtest_seed_account(&g.db, name, token, p.mmr, 4_000_000_000) // a session that is never over
		lab_join(lab, name, token)
	}
	sv.game.settings.time_limit = MAP_SECONDS * game.TICK_RATE

	counts: [3][6]Count
	scores: [3][2]i32 // Alpha's and Bravo's
	phase := net.Gather_Phase.Idle
	since, match_id, began := 0, i64(0), 0
	voter, late, leaver := -1, -1, -1 // whose line is trouble, by player
	back := 0 // the tick the leaver comes back
	returned, over := false, false
	tick := 1
	for ; tick <= MOST && !over; tick += 1 {
		if trouble do for &p, i in players do if p.out == tick {
			p.out = 0
			lab.net.conns[lab.clients[i].id].lines = {.Up = line, .Down = line}
		}
		held := g.map_start_hold
		lab_step(lab)
		defer free_all(context.temp_allocator)

		// what the server did
		k := max(g.map_number, 1) - 1
		if phase == .Playing do for ruling in sa.slice(&sv.game.output.rulings) do #partial switch r in ruling {
		case game.Kill:
			if i, ok := player_of(&players, r.target); ok do counts[k][i].deaths += 1
			if i, ok := player_of(&players, r.killer); ok && r.killer != r.target do counts[k][i].kills += 1
		case game.Flag_Grab:
			if i, ok := player_of(&players, r.soldier); ok do counts[k][i].grabs += 1
		case game.Flag_Capture:
			if i, ok := player_of(&players, r.soldier); ok {
				counts[k][i].captures += 1
				scores[k][0 if players[i].side == .Alpha else 1] += 1
			}
		}
		if g.phase != phase {
			if phase == .Vote do testing.expectf(t, tick - since < RESOLVED, "map %d: every vote counts, and the last is there before the time is up (it took %d ticks)", g.map_number, tick - since)
			if phase == .Playing {
				lasted := tick - began
				testing.expectf(t, lasted <= MAP_SECONDS * game.TICK_RATE + 2, "map %d is over in time: %d ticks", k + 1, lasted)
				limit := max(scores[k][0], scores[k][1]) >= MAPS[k].captures
				testing.expectf(t, limit || lasted >= MAP_SECONDS * game.TICK_RATE - 2, "map %d is over at the limit or the time, and not at %v after %d ticks", k + 1, scores[k], lasted)
			}
			phase, since = g.phase, tick
			#partial switch phase {
			case .Vote:
				if g.picking_map == 1 {
					match_id = g.match_id
					for &p, i in players {
						p.slot = lab.clients[i].line.slot
						p.side = .Alpha if sv.players[p.slot].team == .Alpha else .Bravo
						if p.side == .Alpha do voter, late = i, voter
						else do leaver = i
					}
				}
				sv.game.settings.capture_limit = MAPS[g.picking_map - 1].captures
			case .Playing:
				testing.expectf(t, utils.short_string_text(&g.map_names[g.map_number - 1]) == MAPS[g.map_number - 1].name, "map %d is the one voted for, and not %s", g.map_number, utils.short_string_text(&g.map_names[g.map_number - 1]))
				for &p, i in players {
					strong := p.side == MAPS[g.map_number - 1].strong
					lab_play(lab.clients[i], &sv.profiles[i], u64(GATHER_SEED * 100 + g.map_number * 10 + i), STRONG if strong else WEAK, strong)
				}
			}
		}
		if held && !g.map_start_hold && phase == .Playing {
			began = tick
			for c, i in lab.clients do testing.expectf(t, c.made && on_map(lab, c), "map %d: player %d is on it as it starts", g.map_number, i)
		}
		if phase == .Playing && !g.map_start_hold && tick == began + game.TICK_RATE {
			for c, i in lab.clients do testing.expectf(t, playing(lab, c) && net_side(client_me(c).team) == players[i].side, "map %d: player %d plays, on their own side", g.map_number, i)
		}

		// the trouble
		if trouble {
			if phase == .Vote && g.picking_map == 1 && tick == since + THINKS do cut(lab, &players, voter, tick + 2 * game.TICK_RATE) // before their vote
			if phase == .Vote && g.picking_map == 2 && tick == since + THINKS do cut(lab, &players, late, tick + 3 * game.TICK_RATE) // it is Bravo's vote: they miss the change
			if phase == .Playing && g.map_number == 2 && !g.map_start_hold && tick == began + 4 * game.TICK_RATE {
				leave(lab, leaver)
				back = tick + 3 * game.TICK_RATE
			}
			if tick == back {
				testing.expect(t, sv.players[players[leaver].slot].reserved, "the seat of who left is kept")
				lab_connect(lab, lab.clients[leaver], lab.clients[leaver].line.hello)
			}
			if back > 0 && !returned && tick > back && playing(lab, lab.clients[leaver]) {
				returned = true
				testing.expect_value(t, lab.clients[leaver].line.slot, players[leaver].slot)
				testing.expect_value(t, net_side(client_me(lab.clients[leaver]).team), players[leaver].side)
				testing.expect_value(t, g.map_number, 2)
			}
		}

		// what each player's screen shows, and what they do about it
		for &p, i in players do answer(lab, &p, lab.clients[i], scores, tick, t)
		over = match_id > 0 && phase == .Idle && tick == since + 2 * game.TICK_RATE
	}

	if !testing.expectf(t, over, "the gather is over: it is at %v on map %d after %d ticks", phase, g.map_number, tick) do return
	for map_, i in MAPS[:2] {
		won := scores[i][0] > scores[i][1] if map_.strong == .Alpha else scores[i][1] > scores[i][0]
		testing.expectf(t, won, "the strong bots win map %d, and not %v: if the game plays otherwise now, try another GATHER_SEED", i + 1, scores[i])
	}
	kills: i64
	for map_ in counts do for count in map_ do kills += count.kills
	testing.expect(t, kills > 0, "they fought")
	if trouble do testing.expect(t, returned, "who left plays again on the map they left")
	for &p, i in players {
		seen := sa.slice(&p.phases)
		same := len(seen) == len(SEEN)
		if same do for at, j in seen do same &&= at == SEEN[j]
		testing.expectf(t, same, "player %d is shown every part of the gather, in order: %v", i, seen)
	}
	written(t, lab, &players, match_id, counts, scores)
	testing.expectf(t, g.queue_count == 0 && !g.active, "the queue is open again and empty")
	online.line_gather_action(&lab.clients[0].line, .Join_Queue)
	for _ in 0 ..< game.TICK_RATE do lab_step(lab)
	testing.expect(t, lab.clients[0].line.gather.queued && lab.clients[5].line.gather.queue_count == 1, "and a player can queue, for all to see")
	log.infof("a gather of %d seconds: %v, %v, %v", tick / game.TICK_RATE, scores[0], scores[1], scores[2])
}

// A player's own part: what their screen has come to is noted, and answered a moment later, once.
@(private = "file")
answer :: proc(lab: ^Lab, p: ^Player, c: ^Lab_Client, scores: [3][2]i32, tick: int, t: ^testing.T) {
	n := &c.line
	if !n.gather_known || !c.made do return
	s := &n.gather
	if seen := sa.slice(&p.phases); len(seen) == 0 || seen[len(seen) - 1] != s.phase {
		sa.push_back(&p.phases, s.phase)
		p.since, p.done = tick, false
	}
	if p.done || tick < p.since + THINKS do return
	p.done = true
	#partial switch s.phase {
	case .Idle:
		if s.match_id == 0 && len(sa.slice(&p.phases)) == 1 do online.line_gather_action(n, .Join_Queue)
	case .Accept:
		online.line_gather_action(n, .Accept_Gather)
	case .Vote:
		k := int(s.maps_played)
		if k > 0 { // the scores of the map before still stand on it
			captures := c.world.round.captures
			shown := [2]i32{captures[.Alpha], captures[.Bravo]}
			testing.expectf(t, shown == scores[k - 1] && s.map_results[k - 1] == result(scores[k - 1]), "P%d's screen has map %d at %v, %v; the server has %v", p.slot, k, shown, s.map_results[k - 1], scores[k - 1])
		}
		if s.vote_team != s.my_team do return
		for &name, j in n.gather_pool.maps do if utils.short_string_text(&name) == MAPS[k].name {
			testing.expectf(t, s.candidates & (1 << uint(j)) != 0, "%s can be voted for", MAPS[k].name)
			online.line_gather_action(n, .Vote, map_index = u8(j))
		}
	case .Honour: // for the one after them on the roster, and against the one before
		for i in 0 ..< int(s.roster_count) do if s.roster[i].slot == u8(n.slot) {
			online.line_gather_action(n, .Honour, target = s.roster[(i + 1) % 6].slot)
			online.line_gather_action(n, .Dishonour, target = s.roster[(i + 5) % 6].slot)
		}
	}
}

// The database has the gather as it was played, and every player's stats screen says the same.
@(private = "file")
written :: proc(t: ^testing.T, lab: ^Lab, players: ^[6]Player, match_id: i64, counts: [3][6]Count, scores: [3][2]i32) {
	db := &lab.sv.gather.db
	number :: proc(t: ^testing.T, db: ^server.Gather_DB, sql: string, args: []i64, loc := #caller_location) -> i64 {
		value, _, ok := server.gtest_scalar(db, sql, args)
		testing.expectf(t, ok, "the database has an answer: %s", sql, loc = loc)
		return value
	}
	wins: [net.Gather_Side]int
	for score, k in scores {
		won := result(score)
		wins[won] += 1
		which := []i64{match_id, i64(k + 1)}
		testing.expect_value(t, number(t, db, "SELECT alpha_caps FROM match_maps WHERE match_id = ? AND map_number = ?", which), i64(score[0]))
		testing.expect_value(t, number(t, db, "SELECT bravo_caps FROM match_maps WHERE match_id = ? AND map_number = ?", which), i64(score[1]))
		_, winner, _ := server.gtest_scalar(db, "SELECT winner_team FROM match_maps WHERE match_id = ? AND map_number = ?", which)
		testing.expect_value(t, winner, SIDES_WRITTEN[won])
		for p, i in players {
			who := []i64{match_id, i64(k + 1), p.account}
			has := Count {
				number(t, db, "SELECT kills FROM player_map_stats WHERE match_id = ? AND map_number = ? AND account_id = ?", who),
				number(t, db, "SELECT deaths FROM player_map_stats WHERE match_id = ? AND map_number = ? AND account_id = ?", who),
				number(t, db, "SELECT flag_grabs FROM player_map_stats WHERE match_id = ? AND map_number = ? AND account_id = ?", who),
				number(t, db, "SELECT captures FROM player_map_stats WHERE match_id = ? AND map_number = ? AND account_id = ?", who),
			}
			testing.expectf(t, has == counts[k][i], "player %d on map %d: the database has %v, and it was %v", i, k + 1, has, counts[k][i])
		}
	}
	winner := net.Gather_Side.Draw
	if wins[.Alpha] != wins[.Bravo] do winner = .Alpha if wins[.Alpha] > wins[.Bravo] else .Bravo
	_, status, _ := server.gtest_scalar(db, "SELECT status FROM matches WHERE id = ?", {match_id})
	testing.expect_value(t, status, "completed")
	_, won, _ := server.gtest_scalar(db, "SELECT winner_team FROM matches WHERE id = ?", {match_id})
	testing.expect_value(t, won, SIDES_WRITTEN[winner])
	testing.expect_value(t, number(t, db, "SELECT COUNT(*) FROM matches", nil), 1)
	testing.expect_value(t, number(t, db, "SELECT COUNT(*) FROM gather_honours WHERE match_id = ?", {match_id}), 12)

	for p, i in players {
		mmr := number(t, db, "SELECT mmr FROM accounts WHERE id = ?", {p.account})
		if winner != .Draw do testing.expectf(t, (mmr > i64(p.mmr)) == (p.side == winner), "player %d, %v, has an MMR of %d after %d: %v won", i, p.side, mmr, p.mmr, winner)
		all: Count
		for k in 0 ..< 3 {
			all.kills += counts[k][i].kills
			all.deaths += counts[k][i].deaths
			all.grabs += counts[k][i].grabs
			all.captures += counts[k][i].captures
		}
		for c, j in lab.clients {
			n := &c.line
			found := false
			for e in n.gather_summary.players[:n.gather_summary.count] do if e.slot == u8(p.slot) {
				found = true
				shown := Count{i64(e.kills), i64(e.deaths), i64(e.flag_grabs), i64(e.captures)}
				testing.expectf(t, shown == all && e.honour == 1 && e.dishonour == 1, "player %d's stats screen has player %d at %v, and it was %v", j, i, shown, all)
			}
			testing.expectf(t, found, "player %d's stats screen has player %d", j, i)
		}
	}
}

@(private = "file")
SIDES_WRITTEN := [net.Gather_Side]string{.None = "", .Alpha = "alpha", .Bravo = "bravo", .Draw = "draw"}

@(private = "file")
result :: proc(score: [2]i32) -> net.Gather_Side {
	return .Draw if score[0] == score[1] else .Alpha if score[0] > score[1] else .Bravo
}

@(private = "file")
net_side :: proc(team: $T) -> net.Gather_Side {
	return .Alpha if team == .Alpha else .Bravo if team == .Bravo else .None
}

@(private = "file")
player_of :: proc(players: ^[6]Player, slot: game.Soldier_Id) -> (i: int, ok: bool) {
	for p, at in players do if p.slot == slot do return at, true
	return
}

@(private = "file")
on_map :: proc(lab: ^Lab, c: ^Lab_Client) -> bool {
	return utils.short_string_text(&c.line.map_name) == utils.short_string_text(&lab.sv.map_name)
}

// Nothing gets through to this player or from them until tick `until`.
@(private = "file")
cut :: proc(lab: ^Lab, players: ^[6]Player, who, until: int) {
	players[who].out = until
	lab.net.conns[lab.clients[who].id].lines = {.Up = {loss = 100}, .Down = {loss = 100}}
}

@(private = "file")
leave :: proc(lab: ^Lab, who: int) {
	c := lab.clients[who]
	net.stand_in = &lab.net
	online.line_disconnect(&c.line)
	c.made = false
}
