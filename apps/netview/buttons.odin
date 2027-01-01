package main

import rl "vendor:raylib"

import "../../core/game"

// The keys a client's player holds, at the foot of its world: lit while held, and those that
// count once outlined for a moment after, or a tick's press would pass unseen. The keys are
// the ones the game comes with; where the player aims is not shown.

KEY_LINGERS :: 12 // ticks

@(private = "file")
Key :: struct {
	button: game.Button,
	label:  string,
	at:     [2]f32,
	wide:   f32,
}

@(private = "file")
KEY :: 24 // a key's height, and a letter's width

@(private = "file")
KEYS := [?]Key{
	{.Jump, "W", {27, 0}, KEY},
	{.Left, "A", {0, 27}, KEY}, {.Crouch, "S", {27, 27}, KEY}, {.Right, "D", {54, 27}, KEY},
	{.Fire, "fire", {92, 0}, 50}, {.Jet, "jet", {92, 27}, 50},
	{.Throw, "grenade", {145, 0}, 66}, {.Prone, "prone", {145, 27}, 66},
	{.Reload, "reload", {214, 0}, 60}, {.Change, "change", {214, 27}, 60},
	{.Drop, "drop gun", {277, 0}, 72}, {.Flag_Throw, "throw flag", {277, 27}, 72},
}

// The keys client `side` sent as held in tick `index`; false if it sent none then.
@(private = "file")
buttons_sent :: proc(app: ^App, side, index: int) -> (buttons: game.Buttons, sent: bool) {
	if index < 0 do return
	for i in app.list.sent[index] {
		p := &app.trace.packets[i]
		if p.conn == app.trace.sides[side].conn && p.way == .Up && p.what == .Message && p.kind == .Client_State do buttons, sent = app.said[i].buttons, true
	}
	return
}

// The first tick from `index` on in which a client's player holds a key, -1 if none does.
first_input :: proc(app: ^App, index: int) -> int {
	for i in index ..< len(app.trace.ticks) do for side in 1 ..< app.trace.side_count {
		if held, _ := buttons_sent(app, side, i); held != {} do return i
	}
	return -1
}

buttons_draw :: proc(app: ^App, side: int, pane: rl.Rectangle) {
	held, sent := buttons_sent(app, side, app.index)
	if !sent do return
	lately: game.Buttons
	for back in 1 ..= KEY_LINGERS {
		before, _ := buttons_sent(app, side, app.index - back)
		lately += before & game.ONE_SHOT_BUTTONS
	}
	corner := [2]f32{pane.x + 10, pane.y + pane.height - 82}
	for key in KEYS {
		at := corner + key.at
		if at.x + key.wide > pane.x + pane.width do continue
		box := rl.Rectangle{at.x, at.y, key.wide, KEY}
		down := key.button in held
		rl.DrawRectangleRec(box, LIT if down else {12, 14, 18, 190})
		rl.DrawRectangleLinesEx(box, 1, LIT if down || key.button in lately else LINE)
		text(app, key.label, {at.x + (key.wide - text_width(app, key.label, 16)) / 2, at.y + 4}, 16, BACK if down else LIT if key.button in lately else DIM)
	}
}
