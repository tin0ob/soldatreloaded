package main

import "core:fmt"
import "core:mem"
import "core:slice"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"
import "../client/draw"

// The worlds at the tick shown: the clients', and the server's if asked for, drawn by the game's own
// renderer from the simulation's own poses, each with its camera on its own player, or
// all with one (F), so what is in another place is seen to be. Over a client's, the server's soldiers as a ghost.

ERROR_SHOWN :: 3 // units a soldier is out by before it is called an error

MIDDLE :: game.MAX_PLAYERS  // the cameras on the middle of the clients shown
OWN :: game.MAX_PLAYERS + 1 // each on its client's own player

Ghost :: enum {
	Same_Tick, // as the server had them in the tick the client shows: what the client has wrong
	Now,       // as the server has them now: how far behind it is as well
	None,
}

Worlds :: struct {
	base:      ^game.Game, // the resources, and the map
	games:     [nettrace.SIDES]^game.Game, // each side's as shown
	ghost:     [nettrace.SIDES]^game.Game, // by the client it is drawn over
	loaded:    [nettrace.SIDES]int, // the tick index each game holds, -1 for none
	ghost_of:  [nettrace.SIDES]int,
	mod:       res.Mod,
	graphics:  res.Graphics_Settings,
	art:       draw.Art,
	sparks:    ^draw.Sparks, // the strips'
	effects:   [nettrace.SIDES]^draw.Sparks, // each side's: its blasts and their smoke, jets, casings
	effects_at: [nettrace.SIDES]int, // the tick index they are of, -1 for none
	before:    ^draw.Snapshot,
	frame:     ^draw.Frame,
	camera:    draw.Camera, // the pane's being drawn
	looks:     [nettrace.SIDES]utils.Vec2, // where each side's is
	zoom:      f32,
	dragged:   int, // the side whose camera the mouse has, -1 for none
	free:      [nettrace.SIDES]bool, // dragged away, following nobody until F
	follow:    int, // the soldier the cameras keep on, or MIDDLE or OWN
	shots:     [nettrace.SIDES][dynamic]Flight, // by when they were first had
	shots_hidden: bool,
	ghosts:    Ghost,
	// by side and tick index
	world_ticks: [nettrace.SIDES][]u32,
	errors:    [nettrace.SIDES][]f32, // how far out the worst of the others is, from the server's of the tick shown
	at_tick:   map[u32]int, // the server's world's tick, to the index it had it at
}

worlds_init :: proc(w: ^Worlds) {
	w.base = new(game.Game)
	settings := game.DEFAULT_GAME_SETTINGS
	settings.weapons = res.GATHER_WEAPONS
	ok := game.game_init(w.base, settings, authority = false)
	assert(ok, "the game's data is read")
	w.mod = res.mod_make("mods", nil)
	w.graphics = res.DEFAULT_CLIENT_CONFIG.graphics
	draw.art_sprites_load(&w.art, w.mod)
	w.sparks = new(draw.Sparks)
	draw.sparks_init(w.sparks)
	for &effects in w.effects do effects = new(draw.Sparks)
	w.before = new(draw.Snapshot)
	w.frame = new(draw.Frame)
	w.zoom = 2.2
	for &g in w.games do g = new(game.Game)
	for &g in w.ghost do g = new(game.Game)
}

worlds_open :: proc(w: ^Worlds, t: ^nettrace.Trace, kept: mem.Allocator) -> bool {
	game.game_start_round(w.base, utils.short_string_text(&t.map_name), seed = 1) or_return
	draw.art_map_load(&w.art, w.mod, &w.base.polymap)
	for g in w.games do g^ = w.base^ // the map and the resources shared, and base's to free
	for g in w.ghost do g^ = w.base^
	w.loaded = -1
	w.effects_at = -1
	w.ghost_of = -1
	w.follow = OWN
	w.free = false
	w.dragged = -1

	// a walk through them all, for the ticks they show and what they have wrong
	n := len(t.ticks)
	w.at_tick = make(map[u32]int, kept)
	Place :: struct {
		there: bool,
		pos:   utils.Vec2,
	}
	places := make([][game.MAX_PLAYERS]Place, n)
	defer delete(places)
	world := new(game.World)
	defer free(world)
	was := new(game.World)
	defer free(was)
	for side in 0 ..< t.side_count {
		w.world_ticks[side] = make([]u32, n, kept)
		w.errors[side] = make([]f32, n, kept)
		w.shots[side] = make([dynamic]Flight, kept)
		was^ = {}
		flying: [game.MAX_BULLETS]int = -1
		stops := 0
		for i in 0 ..< n {
			nettrace.world_next(t, side, i, world) or_continue
			w.world_ticks[side][i] = world.tick
			shots_walk(t, &w.shots[side], &flying, &stops, side, i, was, world)
			was^ = world^
			if side == 0 {
				w.at_tick[world.tick] = i
				for &s, k in world.soldiers do places[i][k] = {s.active && !s.vitals.dead, s.body.pos}
				continue
			}
			from := w.at_tick[world.tick] or_continue
			for &s, k in world.soldiers {
				if game.Soldier_Id(k) == t.ticks[i].sides[side].slot do continue // its own is ahead of the server's word of it, rightly
				if !s.active || s.vitals.dead || !places[from][k].there do continue
				w.errors[side][i] = max(w.errors[side][i], utils.length(s.body.pos - places[from][k].pos))
			}
		}
	}
	return true
}

worlds_close :: proc(w: ^Worlds) {
	draw.art_map_destroy(&w.art)
}

worlds_keys :: proc(app: ^App) {
	w := &app.worlds
	if rl.IsKeyPressed(.G) do w.ghosts = Ghost((int(w.ghosts) + 1) % len(Ghost))
	if rl.IsKeyPressed(.B) do w.shots_hidden = !w.shots_hidden
	if rl.IsKeyPressed(.H) do w.graphics.hitboxes = !w.graphics.hitboxes
	if rl.IsKeyPressed(.F) && w.free != false { // first those dragged away back
		w.free = false
	} else if rl.IsKeyPressed(.F) {
		world := &w.games[0].world
		for step in 1 ..= OWN + 1 { // each on its own, then all on the first soldier, the next, and the middle
			next := (w.follow + step) % (OWN + 1)
			if next >= MIDDLE || world.soldiers[next].active {
				w.follow = next
				break
			}
		}
	}
}

// A side's world at tick `index` into `g`, unless `loaded` says it is there.
world_load :: proc(t: ^nettrace.Trace, g: ^game.Game, side, index: int, loaded: ^int) -> bool {
	if index < 0 || !t.ticks[index].sides[side].there {
		loaded^ = -1
		return false
	}
	if loaded^ != index {
		nettrace.world_at(t, side, index, &g.world)
		g.world.polymap = &g.polymap
		g.round = t.ticks[index].sides[side].round
		loaded^ = index
	}
	return true
}

EFFECTS_LAST :: 255 // ticks: the longest of them, a blast's smoke

// A side's world at tick `index`, as world_load has it, and its effects, carried on from where
// they were or made again from as far back as any still there began. Those of the events no
// trace keeps, blood and chips off the walls, are missing; the blasts are where the
// bullets that go off stopped.
@(private = "file")
effects_load :: proc(t: ^nettrace.Trace, w: ^Worlds, side, index: int) -> bool {
	at := &w.effects_at[side]
	if at^ == index do return world_load(t, w.games[side], side, index, &w.loaded[side])
	g, effects := w.games[side], w.effects[side]
	from := at^ + 1
	if at^ < 0 || at^ > index || index - at^ > EFFECTS_LAST {
		from = max(index - EFFECTS_LAST, 0)
		draw.sparks_init(effects)
	}
	if !world_load(t, g, side, from - 1, &w.loaded[side]) do g.world = {}
	stop, _ := slice.binary_search_by(t.stops[:], u32(from + 1), proc(s: nettrace.Bullet_Stop, tick: u32) -> slice.Ordering {return slice.cmp(s.tick, tick)})
	for stop > 0 && t.stops[stop - 1].tick >= u32(from + 1) do stop -= 1
	for i in from ..= index {
		draw.snapshot_take(w.before, &g.world)
		if i > 0 && !t.ticks[i - 1].sides[side].there do g.world = {}
		w.loaded[side] = i if nettrace.world_next(t, side, i, &g.world) else -1
		if w.loaded[side] < 0 do continue
		g.world.polymap = &g.polymap
		g.round = t.ticks[i].sides[side].round
		game.clear_output(&g.output)
		for ; stop < len(t.stops) && int(t.stops[stop].tick) <= i + 1; stop += 1 {
			s := &t.stops[stop]
			if s.side != side || int(s.tick) != i + 1 do continue
			b := &g.world.bullets[s.slot]
			#partial switch b.style {
			case .M79, .LAW:    game.emit(&g.output, game.Explosion{owner = b.owner, weapon = .M79, pos = s.pos, velocity = b.velocity})
			case .Frag_Grenade: game.emit(&g.output, game.Explosion{owner = b.owner, weapon = .Frag_Grenade, pos = s.pos, velocity = b.velocity})
			}
		}
		draw.sparks_tick(effects, g, &w.art, &t.ticks[i].sides[side].blend, w.before)
	}
	at^ = index
	return w.loaded[side] == index
}

worlds_draw :: proc(app: ^App, area: rl.Rectangle) {
	w := &app.worlds
	t := &app.trace
	clients := clients_shown(app)
	sides := make([dynamic]int, context.temp_allocator)
	append(&sides, app.shown[0])
	if app.server && len(clients) == 2 do append(&sides, 0)
	append(&sides, app.shown[1])
	wide := math_floor((area.width - 8 * f32(len(sides) - 1)) / f32(len(sides)))
	panes := make([]rl.Rectangle, len(sides), context.temp_allocator)
	for &pane, k in panes do pane = {area.x + f32(k) * (wide + 8), area.y, wide, area.height}
	there: [nettrace.SIDES]bool
	there[0] = effects_load(t, w, 0, app.index) if slice.contains(sides[:], 0) else world_load(t, w.games[0], 0, app.index, &w.loaded[0])
	for side in clients do there[side] = effects_load(t, w, side, app.index)

	// the cameras: on whom they follow, but for one dragged away
	view := [2]f32{panes[0].width / panes[0].height * draw.VIEW_HEIGHT, draw.VIEW_HEIGHT}
	w.camera.view, w.camera.zoom = view, w.zoom
	mouse := rl.GetMousePosition()
	if !rl.IsMouseButtonDown(.LEFT) do w.dragged = -1
	else if rl.IsMouseButtonPressed(.LEFT) && !picker_click(app, panes, sides[:]) do for pane, k in panes do if rl.CheckCollisionPointRec(mouse, pane) do w.dragged = sides[k]
	for pane in panes do if rl.CheckCollisionPointRec(mouse, pane) {
		w.zoom = clamp(w.zoom * (1 + rl.GetMouseWheelMove() * 0.12), 0.2, 12)
	}
	if w.dragged >= 0 && rl.GetMouseDelta() != {} {
		w.free[w.dragged] = true
		w.looks[w.dragged] -= rl.GetMouseDelta() / (panes[0].height / draw.VIEW_HEIGHT * w.zoom)
	}
	if w.follow == MIDDLE || w.follow == OWN { // the middle too where a client's own isn't playing
		sum, count := utils.Vec2{}, f32(0)
		for side in clients do if there[0] && there[side] {
			if s := &w.games[0].world.soldiers[t.ticks[app.index].sides[side].slot]; s.active && s.team != .Spectator do sum, count = sum + s.body.pos, count + 1
		}
		if count > 0 do for side in sides do if !w.free[side] do w.looks[side] = sum / count
	}
	if w.follow == OWN {
		for side in sides {
			client := side if side != 0 else clients[0] // the server's on the client beside it, or on the left
			if w.free[side] || !there[side] || !there[client] do continue
			if s := &w.games[side].world.soldiers[t.ticks[app.index].sides[client].slot]; s.active && s.team != .Spectator do w.looks[side] = s.body.pos
		}
	} else if w.follow < game.MAX_PLAYERS {
		if s := &w.games[0].world.soldiers[w.follow]; there[0] && s.active do for side in sides do if !w.free[side] do w.looks[side] = s.body.pos
	}

	for pane, k in panes {
		side := sides[k]
		draw.camera_place(&w.camera, w.looks[side])
		rl.DrawRectangleRec(pane, PANEL)
		if there[side] {
			g := w.games[side]
			rl.BeginScissorMode(i32(pane.x), i32(pane.y), i32(pane.width), i32(pane.height))
			draw.snapshot_take(w.before, &g.world)
			draw.frame_build(w.frame, w.before, g, 1)
			draw.draw_world(&w.art, g, w.frame, w.effects[side], w.camera, pane, &w.graphics, t.ticks[app.index].sides[side].slot)
			if !w.shots_hidden do shots_draw(app, side, pane)
			if side != 0 do ghost_draw(app, side, pane)
			names_draw(app, g, side, pane)
			if app.keys && side != 0 do buttons_draw(app, side, pane)
			rl.EndScissorMode()
		} else {
			text(app, "no world yet", {pane.x + 14, pane.y + 60}, 20, DIM)
		}
		title_draw(app, side, pane, there[side])
	}
	menu_draw(app, panes, sides[:])
}

// ---------------------------------------------------------------------------------
// Whose world a pane shows, picked from a list under its title

@(private = "file")
PICK_ROW :: 26

@(private = "file")
picker_title :: proc(app: ^App, side: int) -> string {
	if side == 0 do return "Server"
	return fmt.tprintf("Client %d, %s", side - 1, utils.short_string_text(&app.trace.sides[side].name))
}

// The title that opens it.
@(private = "file")
picker_box :: proc(app: ^App, pane: rl.Rectangle, side: int) -> rl.Rectangle {
	return {pane.x + 4, pane.y + 2, text_width(app, picker_title(app, side), 20) + 32, 24}
}

@(private = "file")
menu_row :: proc(app: ^App, pane: rl.Rectangle, i: int) -> rl.Rectangle {
	wide := f32(180)
	for side in 0 ..< app.trace.side_count do wide = max(wide, text_width(app, picker_title(app, side), 18) + 28)
	return {pane.x + 4, pane.y + 28 + f32(i) * PICK_ROW, wide, PICK_ROW}
}

// The mouse pressed: whether on a title or a list, which take it.
@(private = "file")
picker_click :: proc(app: ^App, panes: []rl.Rectangle, sides: []int) -> bool {
	mouse := rl.GetMousePosition()
	open := app.menu
	app.menu = -1
	for shown, place in app.shown do for pane, k in panes {
		if sides[k] != shown do continue
		if open == place do for i in 0 ..< app.trace.side_count {
			if !rl.CheckCollisionPointRec(mouse, menu_row(app, pane, i)) do continue
			side_show(app, place, i)
			return true
		}
	}
	for shown, place in app.shown do for pane, k in panes {
		if sides[k] != shown || !rl.CheckCollisionPointRec(mouse, picker_box(app, pane, shown)) do continue
		if open != place do app.menu = place
		return true
	}
	return open >= 0
}

@(private = "file")
menu_draw :: proc(app: ^App, panes: []rl.Rectangle, sides: []int) {
	if app.menu < 0 do return
	for pane, k in panes {
		if sides[k] != app.shown[app.menu] do continue
		for i in 0 ..< app.trace.side_count {
			row := menu_row(app, pane, i)
			over := rl.CheckCollisionPointRec(rl.GetMousePosition(), row)
			rl.DrawRectangleRec(row, LINE if over || i == sides[k] else PANEL)
			text(app, picker_title(app, i), {row.x + 12, row.y + 4}, 18, side_color(app, i))
		}
		first := menu_row(app, pane, 0)
		rl.DrawRectangleLinesEx({first.x, first.y, first.width, f32(app.trace.side_count) * PICK_ROW}, 1, DIM)
	}
}

// A point of the world in a pane.
to_pane :: proc(w: ^Worlds, pane: rl.Rectangle, at: utils.Vec2) -> [2]f32 {
	return {pane.x + pane.width / 2, pane.y + pane.height / 2} + (at - w.camera.pos) * (pane.height / draw.VIEW_HEIGHT * w.zoom)
}

// The server's soldiers over the client's: their points and bones.
@(private = "file")
ghost_draw :: proc(app: ^App, side: int, pane: rl.Rectangle) {
	w := &app.worlds
	from: int
	switch w.ghosts {
	case .None: return
	case .Now:  from = app.index
	case .Same_Tick:
		found: bool
		if from, found = w.at_tick[w.world_ticks[side][app.index]]; !found do return
	}
	if !world_load(&app.trace, w.ghost[side], 0, from, &w.ghost_of[side]) do return
	color := rl.Color{255, 255, 255, 210} if w.ghosts == .Same_Tick else {255, 208, 92, 210}
	for &s, k in w.ghost[side].world.soldiers {
		if !s.active || s.vitals.dead || s.team == .Spectator do continue
		joints := game.soldier_pose(w.ghost[side].resources.animations, &s, s.body.pos)
		scale := pane.height / draw.VIEW_HEIGHT * w.zoom
		for joint in game.HIT_PARTS do rl.DrawCircleLinesV(to_pane(w, pane, joints[joint]), max(2 * scale, 2), color)
		mine := &w.games[side].world.soldiers[k]
		if mine.active do rl.DrawLineEx(to_pane(w, pane, mine.body.pos), to_pane(w, pane, s.body.pos), 2, BAD)
	}
}

@(private = "file")
names_draw :: proc(app: ^App, g: ^game.Game, side: int, pane: rl.Rectangle) {
	for &s, k in g.world.soldiers {
		if !s.active || s.team == .Spectator do continue
		at := to_pane(&app.worlds, pane, s.body.pos + {0, -34})
		who := fmt.tprintf("%d", k)
		mine := false
		for other in 1 ..< app.trace.side_count do if at := &app.trace.ticks[app.index].sides[other]; at.there && int(at.slot) == k {
			who = utils.short_string_text(&app.trace.sides[other].name)
			mine = other == side
		}
		label := fmt.tprintf("%s  %s", who, "dead" if s.vitals.dead else fmt.tprintf("%.0f", s.vitals.health))
		text(app, label, {at.x - text_width(app, label, 17) / 2 + 1, at.y + 1}, 17, rl.BLACK)
		text(app, label, {at.x - text_width(app, label, 17) / 2, at.y}, 17, DIM if s.vitals.dead else team_color(s.team))
		if mine do rl.DrawLineEx({at.x - text_width(app, label, 17) / 2, at.y + 20}, {at.x + text_width(app, label, 17) / 2, at.y + 20}, 1.5, DIM if s.vitals.dead else team_color(s.team)) // whose screen it is
	}
}

@(private = "file")
title_draw :: proc(app: ^App, side: int, pane: rl.Rectangle, there: bool) {
	w := &app.worlds
	t := &app.trace
	narrow := pane.width < 700
	rl.DrawRectangleRec({pane.x, pane.y, pane.width, 66 if narrow && side != 0 else 48}, {12, 14, 18, 215})
	if side == app.shown[0] || side == app.shown[1] { // the server's between them is no one's to pick
		box := picker_box(app, pane, side)
		rl.DrawRectangleRec(box, LINE if rl.CheckCollisionPointRec(rl.GetMousePosition(), box) else PANEL)
		x, y := box.x + box.width - 18, box.y + 9
		rl.DrawTriangle({x, y}, {x + 5, y + 7}, {x + 10, y}, side_color(app, side))
	}
	if side == 0 {
		text(app, picker_title(app, side), {pane.x + 10, pane.y + 4}, 20, LIT)
		if there do text(app, fmt.tprintf("tick %d", w.world_ticks[0][app.index]), {pane.x + 10, pane.y + 27}, 16)
		return
	}
	at := &t.ticks[app.index].sides[side]
	text(app, picker_title(app, side), {pane.x + 10, pane.y + 4}, 20, side_color(app, side))
	if !there do return
	shows := w.world_ticks[side][app.index]
	s := &at.stats
	view := fmt.tprintf("shows tick %d, %d behind the server    ping %d ms    interp %d", shows, int(w.world_ticks[0][app.index]) - int(shows), at.ping, at.interp)
	line := fmt.tprintf("late %d  missed %d  held %d  skipped %d  resyncs %d", s.late, s.misses, s.held, s.skipped, s.resyncs)
	if narrow {
		text(app, view, {pane.x + 10, pane.y + 27}, 16)
		text(app, line, {pane.x + 10, pane.y + 46}, 16)
	} else {
		text(app, fmt.tprintf("%s    %s", view, line), {pane.x + 10, pane.y + 27}, 16)
	}
	error := w.errors[side][app.index]
	said := fmt.tprintf("others out by %.1f", error)
	text(app, said, {pane.x + pane.width - text_width(app, said, 18) - 10, pane.y + 5}, 18, BAD if error > ERROR_SHOWN else GOOD)
	ghosts := [Ghost]string{.Same_Tick = "ghost: the server's, same tick", .Now = "ghost: the server's, now", .None = "no ghost"}
	said = ghosts[w.ghosts]
	text(app, said, {pane.x + pane.width - text_width(app, said, 16) - 10, pane.y + pane.height - 22}, 16)
	looking: string
	switch w.follow {
	case OWN:    looking = "own player"
	case MIDDLE: looking = "the middle of the players shown"
	case 0 ..< game.MAX_PLAYERS:
		looking = fmt.tprintf("soldier %d", w.follow)
		for &other, i in t.sides[1:t.side_count] do if its := &t.ticks[app.index].sides[i + 1]; its.there && int(its.slot) == w.follow do looking = utils.short_string_text(&other.name)
	}
	if w.free[side] do looking = "where dragged (F: back)"
	text(app, fmt.tprintf("camera: %s", looking), {pane.x + 10, pane.y + pane.height - 22}, 16)
}
