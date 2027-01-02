package main

import sa "core:container/small_array"
import "core:fmt"
import "core:math"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"
import "../client/draw"

// A run's strip: its key frames in one picture, a column each, and a row for each side that
// has a screen to show, as the game draws it, its explosions and blood too, and laid over it only
// what the test asks for. The test
// that made the run says which frames, and what to see in them (tests/netlab/strip.odin has
// the file). Drawn at twice its size and brought down, for clean edges.

STRIP_EXTENSION :: ".strip"
SCALE :: 2 // of what is drawn to what is written
CELL :: [2]f32{430 * SCALE, 215 * SCALE}
GAP :: f32(8 * SCALE)
MARGIN :: f32(24 * SCALE)
HEAD_HEIGHT :: f32(74 * SCALE)   // the strip's title
KEY_HEIGHT :: f32(78 * SCALE)    // a column's
ROW_HEIGHT :: f32(30 * SCALE)    // a row's
FOUND_HEIGHT :: f32(26 * SCALE)
VIEW_LEAST :: 175 // units across, at least
VIEW_AROUND :: 45 // units about what matters
VIEW_BELOW :: 28 // and under it: the ground says little

// What may be laid over the game's own picture (tests/netlab/strip.odin).
Overlay :: enum {
	truth,   // where the others really are, on their own screens
	shots,   // the flights
	numbers, // and their numbers
	blasts,  // how far an explosion reaches
	health,  // everyone's, and the hits
	polygons, // the map's, their edges
	speed,   // the flights tick by tick, coloured by how fast
	path,    // the row's own player's way since the beginning, the same
}

// As the test writes them, in the order they happened.
Strip_Event :: struct {
	tick, side: u32,
	what: union {game.Event, game.Respawn}, // a respawn is a ruling, but it has its flash
}

// Told to the side's game as its tick told it, for the sparks.
strip_tell :: proc(g: ^game.Game, happened: ^Strip_Event) {
	switch what in happened.what {
	case game.Event:   game.emit(&g.output, what)
	case game.Respawn: sa.push_back(&g.output.rulings, game.Ruling(what))
	}
}

LEGEND := [Overlay]string {
	.truth   = "white outline: where that player really is at that moment, on their own screen",
	.shots   = "coloured line: a shot's flight, dashed where it was gone by before this side heard of it",
	.numbers = "#: the shot's number",
	.blasts  = "orange ring: how far an explosion since the frame before reaches",
	.health  = "number: health    X: a hit since the frame before",
	.polygons = "thin line: the edges of the map's solid polygons",
	.speed   = "dotted line: a shot's flight, a dot a tick, coloured by its speed",
	.path    = "dotted line: that player's way, a dot a tick, coloured by its speed",
}

Strip_Row :: struct {side: int, title: string}
Strip_Key :: struct {tick: int, caption: string}
Strip_Cell :: struct {tick, side: int, color: rl.Color, text: string}
Strip_Blast :: struct {tick, side: int, pos: utils.Vec2, radius: f32}
Strip_Out :: struct {from, to, side: int} // the ticks no packet of a player's came through in
Strip_Found :: struct {color: rl.Color, text: string}

Strip :: struct {
	title, about: string,
	rows:   [dynamic]Strip_Row,
	keys:   [dynamic]Strip_Key,
	cells:  [dynamic]Strip_Cell,
	blasts: [dynamic]Strip_Blast,
	found:  [dynamic]Strip_Found,
	pings:  [nettrace.SIDES]int, // ms, by side
	outs:   [dynamic]Strip_Out,
	zero:   int,
	shows:  bit_set[Overlay],
	events: []Strip_Event,
	middle: utils.Vec2, // what is shown of the world
	width:  f32,        // 0 for all that matters
}

// Every strip in `dir` drawn beside its run, as <name>.png; with `before`, a directory of
// earlier ones, the earlier over the new as <name>_compare.png too. Whether all were.
strips_draw :: proc(app: ^App, dir, before: string) -> bool {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintln("there is no", dir)
		return false
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	app.font = rl.LoadFontEx("mods/classic/fonts/play-regular.ttf", 64, nil, 0)
	rl.SetTextureFilter(app.font.texture, .BILINEAR)
	drawn, failed := 0, 0
	for entry in entries {
		if !strings.has_suffix(entry.name, STRIP_EXTENSION) do continue
		name := strings.trim_suffix(entry.name, STRIP_EXTENSION)
		strip, ready := strip_open(app, dir, name)
		if !ready {
			failed += 1
			continue
		}
		image := strip_draw(app, &strip)
		out := fmt.ctprintf("%s/%s.png", dir, name)
		ok := rl.ExportImage(image, out)
		if before != "" {
			if old := fmt.ctprintf("%s/%s.png", before, name); os.exists(string(old)) {
				ok &= strip_compare(app, image, old, fmt.ctprintf("%s/%s_compare.png", dir, name))
			}
		}
		rl.UnloadImage(image)
		run_close(app)
		if ok do drawn += 1
		else do failed += 1
		free_all(context.temp_allocator)
	}
	fmt.printfln("%d strips drawn in %s", drawn, dir)
	return failed == 0 && drawn > 0
}

// The strip `name` of `dir`, and its run opened. False, said why, if there is nothing to draw.
strip_open :: proc(app: ^App, dir, name: string) -> (strip: Strip, ok: bool) {
	run_open(app, fmt.tprintf("%s/%s%s", dir, name, nettrace.EXTENSION))
	said, read_err := os.read_entire_file(fmt.tprintf("%s/%s%s", dir, name, STRIP_EXTENSION), context.allocator)
	if !app.open || read_err != nil {
		fmt.eprintln(name, app.error)
		return
	}
	strip = strip_read(string(said))
	happened, events_err := os.read_entire_file(fmt.tprintf("%s/%s.events", dir, name), context.allocator)
	if events_err == nil do strip.events = slice.reinterpret([]Strip_Event, happened[:len(happened) / size_of(Strip_Event) * size_of(Strip_Event)])
	if len(strip.keys) == 0 || len(strip.rows) == 0 {
		fmt.eprintln(name, "has no frames")
		run_close(app)
		return
	}
	return strip, true
}

@(private = "file")
strip_read :: proc(said: string) -> (s: Strip) {
	color_of :: proc(verdict: string) -> rl.Color {
		return GOOD if verdict == "good" else BAD if verdict == "bad" else TEXT
	}
	number :: proc(field: string) -> f32 {
		value, _ := strconv.parse_f32(field)
		return value
	}
	text := said
	for line in strings.split_lines_iterator(&text) {
		f := strings.split(line, "\t")
		switch f[0] {
		case "title":   s.title = f[1]
		case "about":   s.about = f[1]
		case "row":     append(&s.rows, Strip_Row{int(number(f[1])), f[2]})
		case "zero":    s.zero = int(number(f[1]))
		case "key":     append(&s.keys, Strip_Key{int(number(f[1])), f[2]})
		case "cell":    append(&s.cells, Strip_Cell{int(number(f[1])), int(number(f[2])), color_of(f[3]), f[4]})
		case "blast":   append(&s.blasts, Strip_Blast{int(number(f[1])), int(number(f[2])), {number(f[3]), number(f[4])}, number(f[5])})
		case "found":   append(&s.found, Strip_Found{color_of(f[1]), f[2]})
		case "view":    s.middle, s.width = {number(f[1]), number(f[2])}, number(f[3])
		case "show":
			if overlay, known := reflect.enum_from_name(Overlay, f[1]); known do s.shows += {overlay}
		case "ping":    s.pings[int(number(f[1]))] = int(number(f[2]))
		case "out":
			if f[2] == "from" do append(&s.outs, Strip_Out{int(number(f[1])), max(int), int(number(f[3]))})
			else if len(s.outs) > 0 do s.outs[len(s.outs) - 1].to = int(number(f[1]))
		}
	}
	slice.stable_sort_by(s.keys[:], proc(a, b: Strip_Key) -> bool {return a.tick < b.tick})
	for i := len(s.keys) - 1; i > 0; i -= 1 { // two of a tick are one frame
		if s.keys[i].tick != s.keys[i - 1].tick do continue
		if s.keys[i].caption != s.keys[i - 1].caption do s.keys[i - 1].caption = fmt.aprintf("%s. %s", s.keys[i - 1].caption, s.keys[i].caption)
		ordered_remove(&s.keys, i)
	}
	return
}

// Where a soldier is drawn on a side: where the simulation has it, and what is still
// easing in of a correction.
Drawn :: struct {
	there: bool,
	pos:   utils.Vec2,
}

Places :: [nettrace.SIDES][][game.MAX_PLAYERS]Drawn // by side and tick index

places_find :: proc(t: ^nettrace.Trace) -> (places: Places) {
	world := new(game.World)
	defer free(world)
	for side in 0 ..< t.side_count {
		places[side] = make([][game.MAX_PLAYERS]Drawn, len(t.ticks))
		world^ = {}
		for i in 0 ..< len(t.ticks) {
			nettrace.world_next(t, side, i, world) or_continue
			for &soldier, k in world.soldiers {
				if soldier.active && soldier.team != .Spectator && !soldier.vitals.dead do places[side][i][k] = {true, soldier.body.pos + t.ticks[i].sides[side].blend[k]}
			}
		}
	}
	return
}

// From where soldier `k` is drawn on a side at tick index `index` back to where it is `alpha` of
// the way there from the tick before. None for one just there, or put somewhere else.
short_of :: proc(places: ^Places, side, index, k: int, alpha: f32) -> utils.Vec2 {
	FAR :: 60 // units: no one moves so far in a tick
	if index == 0 do return {}
	was, is := places[side][index - 1][k], places[side][index][k]
	if !was.there || !is.there || abs(was.pos.x - is.pos.x) + abs(was.pos.y - is.pos.y) > FAR do return {}
	return (was.pos - is.pos) * (1 - alpha)
}

// The strips' players are always John, on alpha, and Kate, on bravo.
row_color :: proc(side: int) -> rl.Color {
	return team_color(.Alpha) if side == 1 else team_color(.Bravo) if side == 2 else TEXT
}

// The view on all that matters in the frames, or in every tick `from` to `upto` if they
// are given: everyone, on every side, and every blast.
strip_view :: proc(s: ^Strip, places: ^Places, from := 0, upto := 0) {
	low, high := utils.Vec2(max(f32)), utils.Vec2(min(f32))
	take :: proc(low, high: ^utils.Vec2, p: utils.Vec2) {
		low^ = {min(low.x, p.x), min(low.y, p.y)}
		high^ = {max(high.x, p.x), max(high.y, p.y)}
	}
	last := s.keys[len(s.keys) - 1].tick
	for row in s.rows {
		for key in s.keys do for d in places[row.side][key.tick - 1] do if d.there do take(&low, &high, d.pos)
		if from > 0 do for tick in from ..= upto do for d in places[row.side][tick - 1] do if d.there do take(&low, &high, d.pos)
		for b in s.blasts do if b.side == row.side && b.tick <= last && b.tick >= s.zero do take(&low, &high, b.pos)
	}
	if s.width > 0 do return
	shape := CELL.x / CELL.y
	s.width = max(high.x - low.x + 2 * VIEW_AROUND, (high.y - low.y + VIEW_AROUND + VIEW_BELOW) * shape, VIEW_LEAST)
	s.middle = {(low.x + high.x) / 2, high.y + VIEW_BELOW - s.width / shape / 2}
}

@(private = "file")
strip_draw :: proc(app: ^App, s: ^Strip) -> rl.Image {
	t := &app.trace
	places := places_find(t)
	defer for p in places do delete(p)
	strip_view(s, &places)

	size := [2]f32 {
		2 * MARGIN + f32(len(s.keys)) * (CELL.x + GAP) - GAP,
		2 * MARGIN + HEAD_HEIGHT + KEY_HEIGHT + f32(len(s.rows)) * (ROW_HEIGHT + CELL.y + GAP) + f32(len(s.found) + 1) * FOUND_HEIGHT + GAP,
	}
	target := rl.LoadRenderTexture(i32(size.x), i32(size.y))
	defer rl.UnloadRenderTexture(target)
	rl.SetTextureFilter(target.texture, .BILINEAR)
	rl.BeginTextureMode(target)
	rl.ClearBackground(BACK)

	text(app, s.title, {MARGIN, MARGIN}, 30 * SCALE, LIT)
	text(app, s.about, {MARGIN, MARGIN + 38 * SCALE}, 18 * SCALE, TEXT)

	for key, column in s.keys {
		x := MARGIN + f32(column) * (CELL.x + GAP)
		y := MARGIN + HEAD_HEIGHT
		out := false
		for o in s.outs do out |= key.tick >= o.from && key.tick < o.to
		rl.DrawRectangleRec({x, y, CELL.x, KEY_HEIGHT - GAP}, {74, 34, 34, 255} if out else PANEL)
		said := fmt.tprintf("%d ms", (key.tick - s.zero) * 1000 / game.TICK_RATE)
		text(app, said, {x + 8 * SCALE, y + 4 * SCALE}, 22 * SCALE, LIT)
		if out {
			no := "NO PACKETS"
			text(app, no, {x + CELL.x - text_width(app, no, 16 * SCALE) - 8 * SCALE, y + 8 * SCALE}, 16 * SCALE, BAD)
		}
		wrapped(app, key.caption, {x + 8 * SCALE, y + 30 * SCALE}, CELL.x - 16 * SCALE, 16 * SCALE, TEXT)

		for row, r in s.rows {
			top := y + KEY_HEIGHT + f32(r) * (ROW_HEIGHT + CELL.y + GAP)
			if column == 0 do text(app, row.title, {x, top + 4 * SCALE}, 20 * SCALE, row_color(row.side))
		}
	}

	for row, r in s.rows do strip_row(app, s, &places, row.side, {MARGIN, MARGIN + HEAD_HEIGHT + KEY_HEIGHT + f32(r) * (ROW_HEIGHT + CELL.y + GAP) + ROW_HEIGHT})

	y := size.y - MARGIN - f32(len(s.found) + 1) * FOUND_HEIGHT
	for found in s.found {
		rl.DrawCircleV({MARGIN + 7 * SCALE, y + 11 * SCALE}, 5 * SCALE, found.color)
		text(app, found.text, {MARGIN + 22 * SCALE, y}, 19 * SCALE, found.color)
		y += FOUND_HEIGHT
	}
	legend := make([dynamic]string, context.temp_allocator)
	for overlay in s.shows do append(&legend, LEGEND[overlay])
	text(app, strings.join(legend[:], "    ", context.temp_allocator), {MARGIN, y + 6 * SCALE}, 14 * SCALE, DIM)
	if s.shows & {.speed, .path} != {} { // their scale, after the legend
		BAR :: 120 * SCALE
		x := MARGIN + text_width(app, strings.join(legend[:], "    ", context.temp_allocator), 14 * SCALE) + 10 * SCALE
		text(app, "0", {x, y + 6 * SCALE}, 14 * SCALE, DIM)
		x += 14 * SCALE
		for i in 0 ..< BAR do rl.DrawRectangleRec({x + f32(i), y + 9 * SCALE, 1, 9 * SCALE}, speed_color(f32(i) / BAR * SPEED_MOST))
		text(app, fmt.tprintf("%.0f units a tick or more", SPEED_MOST), {x + BAR + 6 * SCALE, y + 6 * SCALE}, 14 * SCALE, DIM)
	}
	rl.EndTextureMode()

	image := rl.LoadImageFromTexture(target.texture)
	rl.ImageFlipVertical(&image)
	rl.ImageFormat(&image, .UNCOMPRESSED_R8G8B8)
	rl.ImageResize(&image, image.width / SCALE, image.height / SCALE)
	return image
}

// A side's row, from `at` right: its run played through, for its sparks, and drawn at the key
// frames.
@(private = "file")
strip_row :: proc(app: ^App, s: ^Strip, places: ^Places, side: int, at: [2]f32) {
	t := &app.trace
	w := &app.worlds
	g := w.games[side]
	g.world = {}
	w.loaded[side] = -1
	draw.sparks_init(w.sparks)
	column, next := 0, 0
	for index in 0 ..= s.keys[len(s.keys) - 1].tick - 1 {
		draw.snapshot_take(w.before, &g.world)
		if !nettrace.world_next(t, side, index, &g.world) do continue
		g.world.polymap = &g.polymap
		g.round = t.ticks[index].sides[side].round
		game.clear_output(&g.output)
		for ; next < len(s.events) && int(s.events[next].tick) - 1 <= index; next += 1 {
			if happened := &s.events[next]; int(happened.tick) - 1 == index && int(happened.side) == side do strip_tell(g, happened)
		}
		blend := &t.ticks[index].sides[side].blend
		draw.sparks_tick(w.sparks, g, &w.art, blend, w.before)
		if s.keys[column].tick - 1 != index do continue
		since := s.keys[column - 1].tick if column > 0 else s.zero
		strip_cell(app, s, places, side, index, since - 1, since - 1, {at.x + f32(column) * (CELL.x + GAP), at.y, CELL.x, CELL.y}, w.sparks)
		column += 1
	}
	game.clear_output(&g.output)
}

// The side as it stands in its game, at tick index `index`, with what is asked for of what
// happened since index `before`, its hits counted from `counted`. `alpha` of the way there from
// the tick before. What is said of it stays up for `said_for` ticks.
strip_cell :: proc(app: ^App, s: ^Strip, places: ^Places, side, index, before, counted: int, pane: rl.Rectangle, sparks: ^draw.Sparks, alpha := f32(1), said_for := 1) {
	said := 0 // the last tick something was said of this side
	for cell in s.cells do if cell.side == side && cell.tick - 1 <= index && index - cell.tick + 1 < said_for do said = max(said, cell.tick)

	t := &app.trace
	w := &app.worlds
	rl.DrawRectangleRec(pane, PANEL)
	g := w.games[side]
	at := &t.ticks[index].sides[side]
	w.camera.view = {pane.width / pane.height * draw.VIEW_HEIGHT, draw.VIEW_HEIGHT}
	w.zoom = w.camera.view.x / s.width
	w.camera.zoom = w.zoom
	draw.camera_place(&w.camera, s.middle)
	unit := pane.width / s.width // pixels

	rl.BeginScissorMode(i32(pane.x), i32(pane.y), i32(pane.width), i32(pane.height))
	// The game's client takes `before` with the tick's corrections in it; here they come between the
	// two, so what is still to show of them goes from the last tick's to this one's as well.
	blend := at.blend
	if index > 0 do for &b, k in blend do if w.before.soldiers[k].active && w.before.soldiers[k].vitals.life == g.world.soldiers[k].vitals.life {
		b += (t.ticks[index - 1].sides[side].blend[k] - b) * (1 - alpha)
	}
	draw.frame_build(w.frame, w.before, g, alpha, &blend, &w.art)
	// the flags' glow by the run's own time, so that the same run is the same picture
	draw.draw_world(&w.art, g, w.frame, sparks, w.camera, pane, &w.graphics, at.slot, (f64(index) + f64(alpha)) / game.TICK_RATE)

	if .polygons in s.shows do for &polygon in g.polymap.polygons {
		if polygon.type == .Doesnt do continue
		v := polygon.vertices
		for k in 0 ..< 3 do rl.DrawLineEx(to_pane(w, pane, v[k]), to_pane(w, pane, v[(k + 1) % 3]), SCALE, {255, 255, 255, 120})
	}

	if .blasts in s.shows do for b in s.blasts {
		if b.side != side || b.tick - 1 > index || b.tick - 1 <= before do continue
		rl.DrawRing(to_pane(w, pane, b.pos), b.radius * unit - 1.5 * SCALE, b.radius * unit, 0, 360, 64, ORANGE)
	}

	// where the others are on their own screens
	if .truth in s.shows do for other in 1 ..< t.side_count {
		slot := int(t.ticks[index].sides[other].slot)
		if other == side || !world_load(t, w.ghost[other], other, index, &w.ghost_of[other]) do continue
		soldier := &w.ghost[other].world.soldiers[slot]
		if !soldier.active || soldier.vitals.dead do continue
		joints := game.soldier_pose(w.ghost[other].resources.animations, soldier, soldier.body.pos + short_of(places, other, index, slot, alpha))
		for joint in game.HIT_PARTS do rl.DrawRing(to_pane(w, pane, joints[joint]), max(3 * unit - 1.2 * SCALE, 1), 3 * unit, 0, 360, 24, {255, 255, 255, 190})
	}

	if .shots in s.shows do for &f in w.shots[side] {
		if f.first > index do break
		if f.ended && f.last <= before do continue
		color := OWNER_COLORS[int(f.owner) % len(OWNER_COLORS)]
		over := f.ended && f.last <= index
		upto := len(f.points) if f.at_once else min(index - f.first + 2, len(f.points))
		tip := f.points[upto - 1]
		if upto > 1 && !f.at_once && index - f.first + 2 <= len(f.points) do tip = f.points[upto - 2] + (tip - f.points[upto - 2]) * alpha
		for i in 1 ..< upto {
			a, b := to_pane(w, pane, f.points[i - 1]), to_pane(w, pane, tip if i == upto - 1 else f.points[i])
			if f.at_once || (i == 1 && (side == 0 || f.owner != at.slot)) do dashed(a, b, color, 2 * SCALE) // run forward as it was heard of
			else do rl.DrawLineEx(a, b, 2 * SCALE, color)
		}
		head := to_pane(w, pane, tip)
		if over do rl.DrawRing(head, 3 * SCALE, 4.5 * SCALE, 0, 360, 24, color)
		else do rl.DrawCircleV(head, 5 * SCALE, color)
		if .numbers in s.shows do shaded(app, fmt.tprintf("#%d again" if f.again else "#%d", f.number), head + {-8 * SCALE, 6 * SCALE + f32(f.number % 3) * 14 * SCALE}, 15 * SCALE, BAD if f.again else color)
	}

	// the same flights, tick by tick, and the player's own way
	if .speed in s.shows do for &f in w.shots[side] {
		if f.first > index do break
		if f.ended && f.last <= before do continue
		upto := len(f.points) if f.at_once else min(index - f.first + 2, len(f.points))
		speed_line(w, pane, f.points[:upto])
	}
	if .path in s.shows {
		way := make([dynamic]utils.Vec2, context.temp_allocator)
		for i in max(s.zero - 1, 0) ..= index do if d := places[side][i][at.slot]; d.there do append(&way, d.pos)
		speed_line(w, pane, way[:])
	}

	hits, damage := 0, f32(0)
	if .health in s.shows do for b in t.blows {
		i := int(b.tick) - 1
		if b.side != side || i <= counted || i > index do continue
		hits += 1
		damage += b.amount
		if i <= before do continue
		p := to_pane(w, pane, b.pos)
		rl.DrawLineEx(p - 6 * SCALE, p + 6 * SCALE, 2.5 * SCALE, rl.WHITE)
		rl.DrawLineEx(p + {-6, 6} * SCALE, p + {6, -6} * SCALE, 2.5 * SCALE, rl.WHITE)
	}

	if .health in s.shows do for &soldier, k in g.world.soldiers {
		if !soldier.active || soldier.team == .Spectator || soldier.vitals.dead do continue
		p := to_pane(w, pane, soldier.body.pos + at.blend[k] + short_of(places, side, index, k, alpha) + {0, -34})
		label := fmt.tprintf("%.0f", math.ceil(soldier.vitals.health))
		shaded(app, label, {p.x - text_width(app, label, 16 * SCALE) / 2, p.y - 8 * SCALE}, 16 * SCALE, OWNER_COLORS[k % len(OWNER_COLORS)])
	}

	// what to see, below
	y := pane.y + pane.height - 6 * SCALE
	#reverse for cell in s.cells {
		if cell.tick != said || cell.side != side do continue
		lines := lines_of(app, cell.text, pane.width - 20 * SCALE, 17 * SCALE)
		high := f32(len(lines)) * 20 * SCALE
		y -= high
		rl.DrawRectangleRec({pane.x, y - 2 * SCALE, pane.width, high + 2 * SCALE}, {12, 14, 18, 215})
		for line, i in lines do text(app, line, {pane.x + 10 * SCALE, y + f32(i) * 20 * SCALE}, 17 * SCALE, cell.color)
		y -= 4 * SCALE
	}
	if hits > 0 {
		label := fmt.tprintf("%d hit%s%s, %.0f damage", hits, "" if hits == 1 else "s", " counted" if side == 0 else " on this screen", damage)
		shaded(app, label, {pane.x + pane.width - text_width(app, label, 16 * SCALE) - 8 * SCALE, pane.y + 5 * SCALE}, 16 * SCALE, rl.WHITE)
	}
	rl.EndScissorMode()
}

// How a flight's speed is shown, in units a tick: blue at rest, by green and yellow to red.
@(private = "file")
SPEED_MOST :: f32(6)

// A way, a point a tick, coloured by its speed, and a ring where it has come to. A dark line goes
// under it all first, to stand out on any map.
@(private = "file")
speed_line :: proc(w: ^Worlds, pane: rl.Rectangle, points: []utils.Vec2) {
	if len(points) == 0 do return
	for under in ([2]bool{true, false}) do for i in 1 ..< len(points) {
		a, b := to_pane(w, pane, points[i - 1]), to_pane(w, pane, points[i])
		color := rl.Color{0, 0, 0, 150} if under else speed_color(utils.length(points[i] - points[i - 1]))
		rl.DrawLineEx(a, b, (2.4 if under else 1) * SCALE, color)
		rl.DrawCircleV(b, (2.6 if under else 1.8) * SCALE, color)
	}
	rl.DrawRing(to_pane(w, pane, points[len(points) - 1]), 4 * SCALE, 5.5 * SCALE, 0, 360, 24, rl.WHITE)
}

@(private = "file")
speed_color :: proc(speed: f32) -> rl.Color {
	return rl.ColorFromHSV(220 * (1 - clamp(speed / SPEED_MOST, 0, 1)), 0.85, 1)
}

// The picture at `old` over the new, one strip's before and after.
@(private = "file")
strip_compare :: proc(app: ^App, new_image: rl.Image, old, out: cstring) -> bool {
	BAND :: 34
	was := rl.LoadImage(old)
	if was.data == nil do return false
	defer rl.UnloadImage(was)
	both := rl.GenImageColor(max(was.width, new_image.width), was.height + new_image.height + 2 * BAND, BACK)
	defer rl.UnloadImage(both)
	put :: proc(app: ^App, both: ^rl.Image, image: rl.Image, y: i32, label: cstring, color: rl.Color) {
		w, h := f32(image.width), f32(image.height)
		rl.ImageDrawRectangle(both, 0, y, both.width, BAND, color)
		rl.ImageDrawTextEx(both, app.font, label, {24, f32(y) + 4}, 26, 1, rl.BLACK)
		rl.ImageDraw(both, image, {0, 0, w, h}, {0, f32(y + BAND), w, h}, rl.WHITE)
	}
	put(app, &both, was, 0, "BEFORE", ORANGE)
	put(app, &both, new_image, was.height + BAND, "AFTER", GOOD)
	return rl.ExportImage(both, out)
}

@(private = "file")
shaded :: proc(app: ^App, str: string, at: [2]f32, size: f32, color: rl.Color) {
	text(app, str, at + SCALE, size, rl.BLACK)
	text(app, str, at, size, color)
}

wrapped :: proc(app: ^App, str: string, at: [2]f32, width, size: f32, color: rl.Color) {
	for line, i in lines_of(app, str, width, size) do text(app, line, at + {0, f32(i) * size * 1.15}, size, color)
}

lines_of :: proc(app: ^App, str: string, width, size: f32) -> []string {
	lines := make([dynamic]string, context.temp_allocator)
	line := ""
	for word in strings.split(str, " ", context.temp_allocator) {
		longer := word if line == "" else fmt.tprintf("%s %s", line, word)
		if line != "" && text_width(app, longer, size) > width {
			append(&lines, line)
			line = word
		} else {
			line = longer
		}
	}
	append(&lines, line)
	return lines[:]
}
