package main

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"

// The packets by tick: for each of the two shown, what it sent and what it received, the
// tick shown lit. What a packet was the first to tell, or the first to come with, is said
// under it, in a line each: "kill: You -> Blain (M79)". One clicked is said in full below
// (messages.odin's fields), and one clicked twice is gone to: the tick of its row.

LIST_ROW :: 18
TWICE :: 0.4 // seconds between two clicks that are a double one
TICKS_WIDE :: 58 // the ticks' numbers, down the left

// Something a packet told of.
Event :: struct {
	text:  string,
	death: bool,
}

// The most telling of the keys a client's state is the first to have down: one held on
// from the packet before is no news.
Press :: enum {
	None,
	Move,   // left, right, jump, crouch, and the jets
	Action, // a grenade, a reload, a change of gun and the rest
	Fire,
}

MOVE_BUTTONS :: game.Buttons{.Left, .Right, .Jump, .Crouch, .Jet}

@(rodata)
PRESS_COLORS := [Press]rl.Color{.None = DIM, .Move = {70, 215, 225, 255}, .Action = {190, 140, 255, 255}, .Fire = {255, 95, 190, 255}}

Packets :: struct {
	press:      []Press,        // by packet
	column:     int,            // the one the packet picked was picked in, for the arrows to go on from
	high:       f32,            // the rows' space, as last drawn
	sent, came: [][dynamic]int, // the packets sent and polled in each tick, by tick index
	first_sent: [][]Event,      // by packet: what it was the first to be sent with
	first_came: [][]Event,      // and to come with, where the first sent was lost or late
	scroll:     f32,            // from where the tick shown is in its place
	scroll_of:  int,            // the tick shown it was scrolled from
	reveal:     int,            // the column a packet was just clicked in, kept in sight as the fields open below; -1 for none
	clicked:    int,            // the tick, by index, whose row was last clicked, for a second click there; -1 for none
	clicked_at: f64,            // when, and where
	clicked_on: [2]f32,
	over:       int,            // the packet under the mouse, lit in both its places; -1 for none
}

// All of it worked out of the trace, once its packets are read (App.said).
packets_open :: proc(app: ^App, kept: mem.Allocator) {
	t, list := &app.trace, &app.list
	list^ = {over = -1, reveal = -1, clicked = -1}
	count := len(t.packets)
	list.sent = make([][dynamic]int, len(t.ticks), kept)
	list.came = make([][dynamic]int, len(t.ticks), kept)
	for &at in list.sent do at = make([dynamic]int, kept)
	for &at in list.came do at = make([dynamic]int, kept)
	list.first_sent = make([][]Event, count, kept)
	list.first_came = make([][]Event, count, kept)
	list.press = make([]Press, count, kept)
	down: [nettrace.SIDES]game.Buttons // on each line, in the packet before
	for &p, i in t.packets {
		if p.what != .Message || p.kind != .Client_State || p.copy_of != 0 || p.conn < 0 || p.conn >= len(down) do continue
		pressed := app.said[i].buttons - down[p.conn]
		down[p.conn] = app.said[i].buttons
		if .Fire in pressed do list.press[i] = .Fire
		else if pressed - MOVE_BUTTONS != {} do list.press[i] = .Action
		else if pressed != {} do list.press[i] = .Move
	}
	by_came := make([dynamic]int, context.temp_allocator)
	told: [nettrace.SIDES][nettrace.Fake_Way]u32 // the newest word so far
	for &p, i in t.packets {
		if p.sent > 0 && int(p.sent) <= len(t.ticks) do append(&list.sent[p.sent - 1], i)
		if p.came > 0 && int(p.came) <= len(t.ticks) do append(&list.came[p.came - 1], i)
		if p.came > 0 do append(&by_came, i)
		if p.conn < len(told) && p.copy_of == 0 do list.first_sent[i] = events_new(app, i, &told[p.conn][p.way], kept)
	}
	context.user_ptr = t
	slice.stable_sort_by(by_came[:], proc(a, b: int) -> bool {
		t := (^nettrace.Trace)(context.user_ptr)
		return t.packets[a].came < t.packets[b].came
	})
	heard: [nettrace.SIDES][nettrace.Fake_Way]u32
	for i in by_came {
		p := &t.packets[i]
		if p.conn < len(heard) && p.fate == .Delivered do list.first_came[i] = events_new(app, i, &heard[p.conn][p.way], kept)
	}
}

// Packet `i`'s words past `newest`, which is moved on to its last.
@(private = "file")
events_new :: proc(app: ^App, i: int, newest: ^u32, kept: mem.Allocator) -> []Event {
	events := make([dynamic]Event, kept)
	for &word in app.said[i].words {
		if word.seq <= newest^ do continue
		newest^ = word.seq
		append(&events, event_said(app, int(app.trace.packets[i].sent) - 1, word.word, kept))
	}
	return events[:]
}

@(private = "file")
event_said :: proc(app: ^App, index: int, word: game.Word, kept: mem.Allocator) -> Event {
	context.allocator = kept
	who :: proc(app: ^App, index: int, id: game.Soldier_Id) -> string {return soldier_name(app, index, id)}
	switch w in word {
	case game.Shot:       return {text = fmt.aprintf("shot: %s, %s #%d", who(app, index, w.owner), plain(w.weapon), w.number)}
	case game.Shot_End:
		if target, hit := w.target.?; hit do return {text = fmt.aprintf("shot ends: %s #%d in %s", who(app, index, w.owner), w.shot, who(app, index, target))}
		return {text = fmt.aprintf("shot ends: %s #%d%s", who(app, index, w.owner), w.shot, ", explodes" if w.blast != nil else "")}
	case game.Gun_Drop:   return {text = fmt.aprintf("gun thrown: %s, %s", who(app, index, w.owner), plain(w.weapon))}
	case game.Flag_Throw: return {text = fmt.aprintf("flag thrown: %s", who(app, index, w.soldier))}
	case game.Ruling:
		switch r in w {
		case game.Damage:       return {text = fmt.aprintf("hit: %s -> %s, %.0f (%s)", who(app, index, r.attacker), who(app, index, r.target), r.amount, plain(r.weapon))}
		case game.Kill:
			if r.killer == r.target do return {fmt.aprintf("death: %s (%s)", who(app, index, r.target), plain(r.weapon)), true}
			return {fmt.aprintf("kill: %s -> %s (%s)", who(app, index, r.killer), who(app, index, r.target), plain(r.weapon)), true}
		case game.Respawn:      return {text = fmt.aprintf("respawn: %s", who(app, index, r.target))}
		case game.Gun_Drop:     return {text = fmt.aprintf("gun %s: %s, %s", "thrown" if r.thrown else "dropped", who(app, index, r.owner), plain(r.weapon))}
		case game.Knife_Land:   return {text = fmt.aprintf("knife lands: %s", who(app, index, r.owner))}
		case game.Flag_Throw:   return {text = fmt.aprintf("flag thrown: %s", who(app, index, r.soldier))}
		case game.Flag_Grab:    return {text = fmt.aprintf("flag taken: %s", who(app, index, r.soldier))}
		case game.Flag_Return:
			if by, someone := r.returner.?; someone do return {text = fmt.aprintf("flag returned: %s", who(app, index, by))}
			return {text = "flag returned"}
		case game.Flag_Capture: return {text = fmt.aprintf("flag captured: %s", who(app, index, r.soldier))}
		case game.Pickup:       return {text = fmt.aprintf("pickup: %s, %s", who(app, index, r.soldier), plain(r.weapon) if r.kind == .Weapon else plain(r.kind))}
		case game.Thing_Respawn: return {text = fmt.aprintf("thing %d back at a spawn", r.thing)}
		case game.Shuriken_Pickup: return {text = fmt.aprintf("pickup: %s, shuriken", who(app, index, r.soldier))}
		}
	}
	return {text = "?"}
}

// An enum's name as words: "medical kit", but a weapon's as it is written.
plain :: proc(value: any) -> string {
	name, _ := strings.replace_all(fmt.tprintf("%v", value), "_", " ", context.temp_allocator)
	_, kind := value.(game.Thing_Kind)
	return strings.to_lower(name, context.temp_allocator) if kind else name
}

// Whose soldier it was at a tick: a client's of the trace by its name.
@(private = "file")
soldier_name :: proc(app: ^App, index: int, id: game.Soldier_Id) -> string {
	t := &app.trace
	for side in 1 ..< t.side_count {
		at := &t.ticks[clamp(index, 0, len(t.ticks) - 1)].sides[side]
		if at.there && at.slot == id do return utils.short_string_text(&t.sides[side].name)
	}
	return fmt.tprintf("soldier %d", id)
}

// What a packet is, in a word or a few.
packet_brief :: proc(app: ^App, i: int) -> string {
	p, said := &app.trace.packets[i], &app.said[i]
	if p.what != .Message do return strings.to_lower(fmt.tprintf("%v", p.what), context.temp_allocator)
	#partial switch p.kind {
	case .Snapshot: return "snapshot"
	case .Client_State:
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "state:")
		for button in said.buttons do fmt.sbprintf(&b, " %v", button)
		if said.buttons == {} do strings.write_string(&b, " no keys")
		lower, _ := strings.replace_all(strings.to_lower(strings.to_string(b), context.temp_allocator), "_", " ", context.temp_allocator)
		return lower
	}
	kind, _ := strings.replace_all(strings.to_lower(fmt.tprintf("%v", p.kind), context.temp_allocator), "_", " ", context.temp_allocator)
	return fmt.tprintf("%s: %s", kind, strings.join(said.details[:], ", ", context.temp_allocator)) if len(said.details) > 0 else kind
}

// ---------------------------------------------------------------------------------
// The list

// One of its four: a side's, sent or received.
@(private = "file")
Column :: struct {
	conn: int,          // whose line
	way:  nettrace.Fake_Way,
	came: bool,         // what was received on it
	head: string,
}

@(private = "file")
columns_of :: proc(app: ^App) -> (columns: [4]Column) {
	t := &app.trace
	for side, k in app.shown {
		of := side if side != 0 else app.shown[1 - k] // the server's are its line with the other
		name := utils.short_string_text(&t.sides[of].name)
		conn := t.sides[of].conn
		if side == 0 {
			columns[2 * k] = {conn, .Down, false, fmt.tprintf("Server sent, to %s", name)}
			columns[2 * k + 1] = {conn, .Up, true, fmt.tprintf("Server received, from %s", name)}
		} else {
			columns[2 * k] = {conn, .Up, false, fmt.tprintf("%s sent", name)}
			columns[2 * k + 1] = {conn, .Down, true, fmt.tprintf("%s received", name)}
		}
	}
	return
}

@(private = "file")
events_of :: proc(app: ^App, column: Column, i: int) -> []Event {
	return app.list.first_came[i] if column.came else app.list.first_sent[i]
}

// Whether packet `i` goes in the column: the streams' that tell nothing new are left out
// without `streams`.
@(private = "file")
listed :: proc(app: ^App, column: Column, i: int) -> bool {
	p := &app.trace.packets[i]
	if p.conn != column.conn || p.way != column.way do return false
	return app.streams || !stream(p^) || len(events_of(app, column, i)) > 0
}

@(private = "file")
tick_high :: proc(app: ^App, columns: ^[4]Column, index: int) -> f32 {
	most := 1 if index == app.index else 0 // the tick shown is always there
	for column in columns {
		lines := 0
		for i in (app.list.came if column.came else app.list.sent)[index] do if listed(app, column, i) do lines += 1 + len(events_of(app, column, i))
		most = max(most, lines)
	}
	return f32(most) * LIST_ROW + 4 if most > 0 else 0
}

// The list moved to packet `i`: where a client sent it, or took it.
packet_reveal :: proc(app: ^App, i: int) {
	columns := columns_of(app)
	p := &app.trace.packets[i]
	to := clamp(int(p.came if p.way == .Down && p.came != 0 else p.sent) - 1, 0, len(app.trace.ticks) - 1)
	off: f32
	for index in min(to, app.index) ..< max(to, app.index) do off += tick_high(app, &columns, index)
	app.list.scroll, app.list.scroll_of = off if to > app.index else -off, app.index
	for column, k in columns do if column.conn == p.conn && column.way == p.way && column.came == (p.way == .Down) do app.list.column = k
}

// The packets of a column in a tick.
@(private = "file")
column_at :: proc(app: ^App, column: Column, index: int) -> []int {
	kept := make([dynamic]int, context.temp_allocator)
	for i in (app.list.came if column.came else app.list.sent)[index] do if listed(app, column, i) do append(&kept, i)
	return kept[:]
}

// From the packet picked to the next in its column, `down` 1 or -1, or to the nearest in time
// in the column `right` of it, 1 or -1. The worlds shown go to its tick with it.
picked_move :: proc(app: ^App, right, down: int) {
	list := &app.list
	columns := columns_of(app)
	ticks := len(app.trace.ticks)
	row_of :: proc(app: ^App, column: Column) -> int { // the tick it is picked in, -1 if it isn't in the column
		p := &app.trace.packets[app.picked]
		row := int(p.came if column.came else p.sent) - 1
		return row if row >= 0 && row < len(app.trace.ticks) && slice.contains(column_at(app, column, row), app.picked) else -1
	}
	row := row_of(app, columns[list.column])
	if row < 0 do for column, k in columns do if at := row_of(app, column); at >= 0 { // others are shown now
		row, list.column = at, k
		break
	}
	if row < 0 do return
	to, to_row := -1, row
	if down != 0 {
		here := column_at(app, columns[list.column], row)
		at, _ := slice.linear_search(here, app.picked)
		if next := at + down; next >= 0 && next < len(here) do to = here[next]
		for i := row + down; to < 0 && i >= 0 && i < ticks; i += down {
			if there := column_at(app, columns[list.column], i); len(there) > 0 do to, to_row = there[0] if down > 0 else there[len(there) - 1], i
		}
	} else {
		k := list.column + right
		if k < 0 || k >= len(columns) do return
		for off := 0; to < 0 && (row - off >= 0 || row + off < ticks); off += 1 {
			for i in ([2]int{row + off, row - off}) {
				if to >= 0 || i < 0 || i >= ticks do continue
				if there := column_at(app, columns[k], i); len(there) > 0 do to, to_row = there[0], i
			}
		}
		if to >= 0 do list.column = k
	}
	if to < 0 do return
	app.picked, app.scroll = to, 0
	app.playing = false
	go_to(app, to_row)

	// kept in sight
	if list.scroll_of != app.index do list.scroll, list.scroll_of = 0, app.index
	top := list_lead(list.high)
	foot := picked_foot(app, columns[list.column], to_row, top)
	head := foot - f32(1 + len(events_of(app, columns[list.column], to))) * LIST_ROW - 4
	if head < list.scroll do list.scroll = head
	else if foot + 4 > list.scroll + list.high do list.scroll = foot + 4 - list.high
}

// How far down the tick shown is, in `high` of rows not scrolled.
@(private = "file")
list_lead :: proc(high: f32) -> f32 {
	return min(110, math_floor(high * 0.35 / LIST_ROW) * LIST_ROW)
}

packets_draw :: proc(app: ^App, area: rl.Rectangle) {
	t, list := &app.trace, &app.list
	rl.DrawRectangleRec(area, PANEL)
	columns := columns_of(app)
	wide := math_floor((area.width - TICKS_WIDE) / 4)
	text(app, "tick", {area.x + 10, area.y + 5}, 16, DIM)
	for column, k in columns {
		x := area.x + TICKS_WIDE + f32(k) * wide
		text(app, fitted(app, column.head, wide - 16, 17), {x + 8, area.y + 4}, 17, side_color(app, app.shown[k / 2]))
	}
	top, bottom := area.y + 26, area.y + area.height
	mouse := rl.GetMousePosition()
	body := rl.Rectangle{area.x, top, area.width, bottom - top}
	inside := rl.CheckCollisionPointRec(mouse, body)
	pressed := rl.IsMouseButtonPressed(.LEFT)
	if pressed {
		// the second click goes by the first's row: the list may have moved from under it
		// as the fields opened
		if list.clicked >= 0 && rl.GetTime() - list.clicked_at < TWICE && linalg.length(mouse - list.clicked_on) < 6 {
			app.playing = false
			go_to(app, list.clicked)
			pressed = false
		}
		list.clicked = -1
	}
	rl.BeginScissorMode(i32(body.x), i32(body.y), i32(body.width), i32(body.height))
	defer rl.EndScissorMode()

	if list.scroll_of != app.index do list.scroll, list.scroll_of = 0, app.index
	if inside do list.scroll -= rl.GetMouseWheelMove() * 60
	// from the tick shown to the first in sight; and no further than the first there is
	index := app.index
	list.high = bottom - top
	y := top + list_lead(list.high) - list.scroll
	for y > top && index > 0 {
		index -= 1
		y -= tick_high(app, &columns, index)
	}
	if index == 0 && y > top && list.scroll < 0 {
		over := min(y - top, -list.scroll)
		list.scroll += over
		y -= over
	}
	was_over := list.over
	list.over = -1
	last := len(t.ticks) - 1
	reveal := list.reveal
	list.reveal = -1
	foot := bottom + 600 if reveal >= 0 else bottom
	ends: f32 // the clicked one's foot
	for ; index <= last && y < foot; index += 1 {
		high := tick_high(app, &columns, index)
		if high == 0 do continue
		if reveal >= 0 do ends = max(ends, picked_foot(app, columns[reveal], index, y))
		if y + high > top do tick_draw(app, &columns, index, {area.x, y, area.width, high}, wide, inside, inside && pressed, was_over)
		y += high
	}
	if ends > bottom do list.scroll += ends - bottom + 4
	if index > last && y < bottom && list.scroll > 0 do list.scroll = max(list.scroll - (bottom - y), 0)
	for k in 0 ..< 4 {
		x := area.x + TICKS_WIDE + f32(k) * wide
		rl.DrawLineEx({x, top}, {x, bottom}, 2 if k == 2 else 1, LINE)
	}
}

// Where the packet picked ends in the column, of the tick drawn from `y`; 0 if it isn't there.
@(private = "file")
picked_foot :: proc(app: ^App, column: Column, index: int, y: f32) -> f32 {
	y := y
	y += 2
	for i in (app.list.came if column.came else app.list.sent)[index] do if listed(app, column, i) {
		y += f32(1 + len(events_of(app, column, i))) * LIST_ROW
		if i == app.picked do return y
	}
	return 0
}

// A tick's packets, in the four columns.
@(private = "file")
tick_draw :: proc(app: ^App, columns: ^[4]Column, index: int, area: rl.Rectangle, wide: f32, inside, clicked: bool, was_over: int) {
	t, list := &app.trace, &app.list
	mouse := rl.GetMousePosition()
	if clicked && rl.CheckCollisionPointRec(mouse, area) do list.clicked, list.clicked_at, list.clicked_on = index, rl.GetTime(), mouse
	if index == app.index do rl.DrawRectangleRec(area, {255, 208, 92, 30})
	else if index % 2 == 0 do rl.DrawRectangleRec(area, {255, 255, 255, 6})
	number := rl.Rectangle{area.x, area.y, TICKS_WIDE, area.height}
	pointed := inside && rl.CheckCollisionPointRec(mouse, number)
	text(app, fmt.tprintf("%d", index + 1), {area.x + 10, area.y + 2}, 16, LIT if index == app.index || pointed else DIM)
	if pointed && clicked {
		app.playing = false
		go_to(app, index)
	}
	for column, k in columns {
		x, y := area.x + TICKS_WIDE + f32(k) * wide, area.y + 2
		for i in (list.came if column.came else list.sent)[index] {
			if !listed(app, column, i) do continue
			p := &t.packets[i]
			events := events_of(app, column, i)
			box := rl.Rectangle{x + 2, y - 1, wide - 3, f32(1 + len(events)) * LIST_ROW}
			if inside && rl.CheckCollisionPointRec(mouse, box) {
				list.over = i
				if clicked {
					app.picked = i
					app.scroll = 0
					list.reveal, list.column = k, k
				}
			}
			if i == app.picked do rl.DrawRectangleRec(box, {110, 168, 240, 70})
			else if i == was_over do rl.DrawRectangleRec(box, LINE)

			color := PRESS_COLORS[list.press[i]] if stream(p^) else GOOD
			other: string // its other end
			#partial switch p.fate {
			case .Delivered: other = fmt.tprintf("sent %d", p.sent) if column.came else fmt.tprintf("taken %d", p.came)
			case .Lost:      color, other = BAD, "lost"
			case .Stale:     color, other = ORANGE, "too late"
			case .Duplicate: color, other = ORANGE, "a second time"
			case .Flying:    other = "on its way"
			case .Unheard:   other = "unheard"
			}
			side := text_width(app, other, 14)
			text(app, fitted(app, packet_brief(app, i), wide - side - 28, 16), {x + 8, y}, 16, color)
			text(app, other, {x + wide - side - 8, y + 1}, 14, color if p.fate != .Delivered else DIM)
			y += LIST_ROW
			for event in events {
				text(app, fitted(app, event.text, wide - 32, 16), {x + 22, y}, 16, LIT if event.death else TEXT)
				y += LIST_ROW
			}
		}
	}
}

// `str`, or as much of it as goes in `width`.
@(private = "file")
fitted :: proc(app: ^App, str: string, width, size: f32) -> string {
	if text_width(app, str, size) <= width do return str
	low, high := 0, len(str) // letters that fit, and that don't
	for high - low > 1 {
		middle := (low + high) / 2
		if text_width(app, fmt.tprintf("%s...", str[:middle]), size) <= width do low = middle
		else do high = middle
	}
	return fmt.tprintf("%s...", str[:low])
}
