package main

import "core:fmt"
import "core:math/linalg"
import "core:strings"

import rl "vendor:raylib"

import "../../core/nettrace"
import "../../core/utils"

// The run's whole length, the messages about the tick shown on their way between the server
// and the clients shown, and what the one picked held.

ROW :: 36 // a client's row of the timeline, in pixels
ROW_UNITS :: 10 // how far out fills it: what a playable line (to 200 ms) gives is a few
LANE_TICKS :: 24 // shown each side of the tick shown

// ---------------------------------------------------------------------------------
// The timeline: the marks along the top, how far the others are out on each client shown, a
// row each, and the ticks something was lost in along the bottom.

timeline_draw :: proc(app: ^App, area: rl.Rectangle) {
	t := &app.trace
	rl.DrawRectangleRec(area, PANEL)
	n := f32(max(len(t.ticks) - 1, 1))
	x_of :: proc(area: rl.Rectangle, n: f32, i: int) -> f32 {return area.x + 4 + f32(i) / n * (area.width - 8)}
	base := area.y + area.height - 10
	clients := clients_shown(app)
	for _, k in clients { // the row's foot, and where an error begins
		foot := base - f32(len(clients) - 1 - k) * ROW
		rl.DrawLineV({area.x, foot}, {area.x + area.width, foot}, LINE)
		limit := foot - f32(ERROR_SHOWN) / ROW_UNITS * (ROW - 4)
		for x := area.x; x < area.x + area.width; x += 10 do rl.DrawLineV({x, limit}, {x + 4, limit}, {110, 70, 70, 255})
	}
	for i in 0 ..< len(t.ticks) {
		x := x_of(area, n, i)
		for side, k in clients {
			foot := base - f32(len(clients) - 1 - k) * ROW
			if out := app.worlds.errors[side][i]; out > 0.1 do rl.DrawLineEx({x, foot}, {x, foot - min(out, ROW_UNITS) / ROW_UNITS * (ROW - 4)}, max((area.width - 8) / n, 1), BAD if out > ERROR_SHOWN else BLUE)
		}
		if app.lost[i] > 0 do rl.DrawRectangleRec({x, base + 2, 1.5, 6}, ORANGE)
	}
	for side, k in clients { // over the bars, so it can be read
		worst: f32
		for out in app.worlds.errors[side] do worst = max(worst, out)
		label := fmt.tprintf("on %s's screen, others out by: %.1f now, %.1f at worst", utils.short_string_text(&t.sides[side].name), app.worlds.errors[side][app.index], worst)
		at := [2]f32{area.x + 10, base - f32(len(clients) - 1 - k) * ROW - ROW + 5}
		rl.DrawRectangleRec({at.x - 4, at.y - 1, text_width(app, label, 14) + 8, 16}, {28, 31, 37, 200})
		text(app, label, at, 14, side_color(app, side))
	}
	mouse := rl.GetMousePosition()
	near, near_x := -1, f32(6)
	for m, i in app.marks {
		x := x_of(area, n, m.tick - 1)
		rl.DrawTriangle({x - 5, area.y + 2}, {x, area.y + 11}, {x + 5, area.y + 2}, m.color)
		if rl.CheckCollisionPointRec(mouse, area) && abs(mouse.x - x) < near_x do near, near_x = i, abs(mouse.x - x)
	}
	x := x_of(area, n, app.index)
	rl.DrawLineEx({x, area.y}, {x, area.y + area.height}, 2, LIT)

	// the mark pointed at, or the last come to
	said := near
	if said < 0 do for m, i in app.marks do if m.tick - 1 <= app.index do said = i
	if said >= 0 {
		m := app.marks[said]
		text(app, fmt.tprintf("%d: %s", m.tick, m.text), {area.x + 10, area.y + 14}, 17, m.color)
	}
	key := "units out: blue up to 3 (dashes), red over, full at 10    orange: something lost"
	text(app, key, {area.x + area.width - text_width(app, key, 14) - 8, area.y + 16}, 14, DIM)
	if rl.CheckCollisionPointRec(mouse, area) && rl.IsMouseButtonDown(.LEFT) {
		app.playing = false
		go_to(app, int((mouse.x - area.x - 4) / (area.width - 8) * n + 0.5))
	}
}

mark_color :: proc(kind: nettrace.Mark_Kind) -> rl.Color {
	switch kind {
	case .Note:    return BLUE
	case .Event:   return GOOD
	case .Odd:     return ORANGE
	case .Failure: return BAD
	case .Moment:  return LIT
	}
	return TEXT
}

// ---------------------------------------------------------------------------------
// The lanes: the server's line, with a client's above and another's below it; with one client
// alone, the two in the order of their worlds, the left one's above. Each packet goes from when
// it was sent to when it was taken. Time runs right, the tick shown in the middle. The packet
// pointed at here is lit in the list too, and the list's here.

lanes_draw :: proc(app: ^App, area: rl.Rectangle) {
	t := &app.trace
	rl.DrawRectangleRec(area, PANEL)
	rl.BeginScissorMode(i32(area.x), i32(area.y), i32(area.width), i32(area.height))
	defer rl.EndScissorMode()
	top, bottom := area.y + 26, area.y + area.height - 26
	clients := clients_shown(app)
	server := (top + bottom) / 2
	line_of := make([]f32, len(clients), context.temp_allocator)
	for side, k in app.shown {
		line := top if k == 0 else bottom
		if side == 0 do server = line
		else do line_of[k if len(clients) == 2 else 0] = line
	}
	wide := area.width / (2 * LANE_TICKS + 1)
	middle := area.x + area.width / 2
	now := f32(app.index + 1)
	x_of :: proc(middle, wide, now, tick: f32) -> f32 {return middle + (tick - now) * wide}

	rl.DrawRectangleRec({middle - wide / 2, area.y, wide, area.height}, {255, 208, 92, 26})
	for d in -LANE_TICKS ..= LANE_TICKS {
		tick := app.index + 1 + d
		if tick < 1 || tick > len(t.ticks) do continue
		x := x_of(middle, wide, now, f32(tick))
		rl.DrawLineV({x, top}, {x, bottom}, {42, 46, 54, 255})
		if tick % 5 == 0 && x > area.x + 80 { // clear of the lane's name
			label := fmt.tprintf("%d", tick)
			text(app, label, {x - text_width(app, label, 14) / 2, bottom + 8}, 14, DIM)
		}
	}
	rl.DrawLineEx({area.x, server}, {area.x + area.width, server}, 2, LIT)
	for line, k in line_of do rl.DrawLineEx({area.x, line}, {area.x + area.width, line}, 2, side_color(app, clients[k]))

	mouse := rl.GetMousePosition()
	over, over_d := -1, f32(7)
	for &p, i in t.packets {
		mine := client_of(app, clients, p.conn)
		if mine < 0 || (!app.streams && stream(p)) do continue
		ends := f32(p.came) if p.came != 0 else f32(p.sent) + 3
		if ends < now - LANE_TICKS - 1 || f32(p.sent) > now + LANE_TICKS + 1 do continue
		// a client's go a little after the server's in a tick, as the lab has it
		a := [2]f32{x_of(middle, wide, now, f32(p.sent)), server if p.way == .Down else line_of[mine]}
		b := [2]f32{x_of(middle, wide, now, ends), line_of[mine] if p.way == .Down else server}
		if p.way == .Up do a.x += wide * 0.3
		else do b.x += wide * 0.3
		if p.came == 0 do b = a + (b - a) * 0.45 // never came, or not yet
		d := segment_distance(mouse, a, b)
		if d < 7 && (app.fresh[i] != "" || !stream(p) || p.came == 0) do d -= 7 // before the plain ones about it
		if rl.CheckCollisionPointRec(mouse, area) && d < over_d do over, over_d = i, d
		lane_packet_draw(app, i, a, b)
	}
	if over >= 0 {
		app.list.over = over // which the list, drawn next, lights
		if rl.IsMouseButtonPressed(.LEFT) {
			app.picked = over
			app.scroll = 0
			packet_reveal(app, over)
		}
		label := packet_title(app, over)
		width := text_width(app, label, 16)
		at := [2]f32{min(mouse.x + 14, area.x + area.width - width - 12), mouse.y - 26}
		rl.DrawRectangleRec({at.x - 5, at.y - 3, width + 10, 23}, {10, 11, 14, 240})
		text(app, label, at, 16, LIT)
	}
	name_draw :: proc(app: ^App, name: string, at: [2]f32, color: rl.Color) {
		rl.DrawRectangleRec({at.x - 4, at.y - 2, text_width(app, name, 17) + 8, 21}, PANEL)
		text(app, name, at, 17, color)
	}
	name_draw(app, "Server", {area.x + 8, server - 22 if server == top else server + 7 if server == bottom else server - 9}, LIT)
	for side, k in clients do name_draw(app, utils.short_string_text(&t.sides[side].name), {area.x + 8, line_of[k] + 7 if line_of[k] == bottom else line_of[k] - 22}, side_color(app, side))
	Word :: struct {
		text:  string,
		color: rl.Color,
	}
	key := [?]Word{{"pressed: move", PRESS_COLORS[.Move]}, {"action", PRESS_COLORS[.Action]}, {"fire", PRESS_COLORS[.Fire]}, {"event", {150, 205, 255, 255}}, {"reliable", GOOD}, {"lost", BAD}, {"too late", ORANGE}}
	x := area.x + area.width - 8
	#reverse for word in key {
		x -= text_width(app, word.text, 14)
		text(app, word.text, {x, area.y + 4}, 14, word.color)
		x -= 14
	}
}

// Which of the clients shown a connection is; -1 for none.
@(private = "file")
client_of :: proc(app: ^App, clients: []int, conn: int) -> int {
	for side, k in clients do if app.trace.sides[side].conn == conn do return k
	return -1
}

stream :: proc(p: nettrace.Packet) -> bool {
	return p.what == .Message && (p.kind == .Snapshot || p.kind == .Client_State)
}

@(private = "file")
lane_packet_draw :: proc(app: ^App, i: int, a, b: [2]f32) {
	p := &app.trace.packets[i]
	color, thick := rl.Color{72, 98, 138, 255}, f32(1.2)
	if !stream(p^) do color, thick = GOOD, 2.4
	else if app.fresh[i] != "" do color, thick = {150, 205, 255, 255}, 2.2
	if press := app.list.press[i]; press != .None do color, thick = PRESS_COLORS[press], 2.2
	#partial switch p.fate {
	case .Lost: color = BAD
	case .Stale, .Duplicate: color = ORANGE
	case .Flying, .Unheard: color.a = 130
	}
	if i == app.list.over do color, thick = LIT, 3
	if i == app.picked do color, thick = rl.WHITE, 3.5
	rl.DrawLineEx(a, b, thick, color)
	if p.fate == .Lost || (p.tries > 1 && p.came == 0) {
		rl.DrawLineEx(b - 5, b + 5, 2, BAD)
		rl.DrawLineEx(b + {-5, 5}, b + {5, -5}, 2, BAD)
	} else if p.came != 0 {
		rl.DrawCircleV(b, 3, color)
	}
	if app.fresh[i] != "" { // where it is first said, on the sender's line
		text(app, app.fresh[i], {a.x + 5, a.y - 20 if b.y < a.y else a.y + 3}, 14, color)
	}
	if !stream(p^) {
		label := fmt.tprintf("%v", p.kind) if p.what == .Message else fmt.tprintf("%v", p.what)
		if p.tries > 1 do label = fmt.tprintf("%s, sent %d times", label, p.tries)
		at := a + (b - a) * 0.5
		text(app, label, {at.x + 6, at.y - 9}, 15, color)
	}
}

@(private = "file")
segment_distance :: proc(p, a, b: [2]f32) -> f32 {
	along := b - a
	size := linalg.dot(along, along)
	k := clamp(linalg.dot(p - a, along) / size, 0, 1) if size > 0 else 0
	return linalg.length(p - (a + along * k))
}

@(private = "file")
packet_title :: proc(app: ^App, i: int) -> string {
	p := &app.trace.packets[i]
	kind := fmt.tprintf("%v", p.kind) if p.what == .Message else fmt.tprintf("%v", p.what)
	fate := fmt.tprintf("%v", p.fate)
	#partial switch p.fate {
	case .Delivered: fate = fmt.tprintf("taken at %d", p.came)
	case .Stale:     fate = fmt.tprintf("too late at %d", p.came)
	case .Duplicate: fate = fmt.tprintf("a second time at %d", p.came)
	case .Flying:    fate = "still on its way"
	}
	who := "?"
	for &side in app.trace.sides[1:app.trace.side_count] do if side.conn == p.conn do who = utils.short_string_text(&side.name)
	return fmt.tprintf("%s to %s: %s, %d bytes, sent %d, %s", who if p.way == .Up else "server", "server" if p.way == .Up else who, kind, p.len, p.sent, fate)
}

// ---------------------------------------------------------------------------------
// The fields of the packet picked.

fields_draw :: proc(app: ^App, area: rl.Rectangle) {
	t := &app.trace
	rl.DrawRectangleRec(area, PANEL)
	rl.BeginScissorMode(i32(area.x), i32(area.y), i32(area.width), i32(area.height))
	defer rl.EndScissorMode()
	mouse := rl.GetMousePosition()
	inside := rl.CheckCollisionPointRec(mouse, area)
	if inside do app.scroll = max(app.scroll - rl.GetMouseWheelMove() * 50, 0)
	x, y := area.x + 10, area.y + 8

	p := &t.packets[app.picked]
	said := &app.said[app.picked]
	y -= app.scroll
	begins := y
	close := rl.Rectangle{area.x + area.width - 66, area.y + 6, 58, 22}
	defer { // over the fields
		rl.DrawRectangleRec(close, LINE if rl.CheckCollisionPointRec(mouse, close) else BACK)
		text(app, "Close", {close.x + 11, close.y + 3}, 16)
		if rl.CheckCollisionPointRec(mouse, close) && rl.IsMouseButtonPressed(.LEFT) do app.picked = -1
	}
	y = wrapped(app, packet_title(app, app.picked), x, y, area.width - 90, 18, LIT)
	y = wrapped(app, fmt.tprintf("packet %d%s, %s, sent %d time%s", p.id, fmt.tprintf(", a copy of %d", p.copy_of) if p.copy_of != 0 else "", "reliable" if p.reliable else "unreliable", p.tries, "" if p.tries == 1 else "s"), x, y, area.width - 20, 15, DIM)
	if said.head != "" do y = wrapped(app, said.head, x, y, area.width - 20, 16, BLUE)
	if said.error != "" do y = wrapped(app, fmt.tprintf("couldn't be read: %s", said.error), x, y, area.width - 20, 16, BAD)
	y += 6
	if len(said.details) == 0 do text(app, "nothing changed", {x, y}, 16, DIM)
	for words in ([2]bool{true, false}) do for line in said.details { // what it tells of, before the state it carries
		if strings.has_prefix(line, "word ") != words do continue
		short, _ := strings.replace_all(line, "bit_set[Button; u16]", "", context.temp_allocator)
		y = wrapped(app, short, x, y, area.width - 20, 16, GOOD if words else TEXT) + 4
	}
	app.scroll = min(app.scroll, max(y - begins - area.height + 30, 0))
}

// A text broken at its spaces to `width`; where the next line goes.
@(private = "file")
wrapped :: proc(app: ^App, str: string, x, y, width, size: f32, color: rl.Color) -> f32 {
	y := y
	rest := str
	for rest != "" {
		at, last := 0, 0
		for {
			next := strings.index_byte(rest[at:], ' ')
			to := at + next if next >= 0 else len(rest)
			if last > 0 && text_width(app, rest[:to], size) > width do break
			last = to
			if next < 0 do break
			at = to + 1
		}
		text(app, rest[:last], {x, y}, size, color)
		y += size + 3
		rest = strings.trim_left_space(rest[last:])
	}
	return y
}
