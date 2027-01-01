package netplay

// The netplay: the game tried on bad lines, on this machine alone. The game's own server,
// neural bots that join it as players do, and my game, everyone over a line of their own
// with the ping, jitter, loss and drops it is given (relay.odin).
//
//   scripts/netplay.sh                     builds it and the game, and opens it
//
// From the repository's root or assets/, or beside the game in an install. A line can be
// changed while the game is on, and takes at once; the map, the allowed weapons and who
// plays, on the next start. F8 in my game, or MARK here, marks a moment, which is kept with
// some seconds either side of it for the netview (apps/netview). -start starts at once, -nogame leaves my game shut, and
// -shot:<file.png> with -after:<seconds> writes a picture of the window and leaves.
//
//   main.odin      this: the window
//   setup.odin     what is played and on what lines, and its file
//   session.odin   the server, the lines and the bots, running
//   relay.odin     the lines
//   capture.odin   a moment marked, kept for the netview
//   bot.odin       a bot, as a client

import "core:flags"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import rl "vendor:raylib"
import "vendor:raylib/rlgl"

import "../../apps/client/ui"
import "../../apps/idle"
import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

when ODIN_OS == .Windows {
	GAMES := [?]string{"soldatreloaded.exe", "../build/client.exe"}
	VIEWERS := [?]string{"netview.exe", "../build/netview.exe"}
} else {
	GAMES := [?]string{"./soldatreloaded", "../build/client"}
	VIEWERS := [?]string{"./netview", "../build/netview"}
}

Arguments :: struct {
	start:  bool `usage:"start at once"`,
	nogame: bool `usage:"don't open my game"`,
	shot:   string `usage:"write a picture of the window here and leave"`,
	after:  f64 `usage:"the seconds before the picture"`,
}

App :: struct {
	view:       ui.Ui,
	kit:        ui.Kit,
	setup:      Setup,
	seats:      [MAX_SEATS]Seat, // me and the bots
	count:      int,
	picked:     int, // the seat whose line is shown
	maps:       []string,
	map_scroll: int,
	profiles:   []res.Bot_Profile,
	names:      []string, // theirs
	session:    ^Session,
	game:       Maybe(os.Process), // mine, once opened, until it is seen to have closed
	nogame:     bool,
	kept:       string, // the last moment kept, its file, to look at
	said:       string, // what went wrong, or is to be known
	bad:        bool,
}

main :: proc() {
	context.logger = log.create_console_logger(.Info, {.Level, .Time})
	args: Arguments
	flags.parse_or_exit(&args, os.args, .Odin)
	if args.shot != "" {
		if full, err := filepath.abs(args.shot, context.allocator); err == nil do args.shot = full
	}
	if os.exists("assets") do os.change_directory("assets")
	if !os.exists(game.DATA_DIR) {
		fmt.eprintln("run the netplay from the repository's root or the game's folder, where data/ is")
		os.exit(1)
	}
	if !net.net_init() {
		fmt.eprintln("ENet wouldn't start")
		os.exit(1)
	}

	app := new(App)
	app.nogame = args.nogame
	app_load(app)
	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.WINDOW_HIDDEN, .MSAA_4X_HINT} if args.shot != "" else {.WINDOW_RESIZABLE, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.InitWindow(1280, 800, "Soldat Reloaded netplay")
	rl.SetWindowMinSize(960, 600)
	rl.SetExitKey(.KEY_NULL)
	ui.ui_init(&app.view, res.mod_make(res.MODS_DIR, nil))
	ui.kit_init(&app.kit)

	if args.start do start(app)
	idler: idle.Idler
	shown: [MAX_SEATS]Seat_Now // how everyone was, as last drawn
	for !rl.WindowShouldClose() {
		now: [MAX_SEATS]Seat_Now
		if app.session != nil do now = session_now(app.session)
		if !idle.due(&idler, now != shown || args.shot != "", 0.25) do continue // the caret blinks, and a moment is kept meanwhile
		shown = now
		rl.SetTargetFPS(60 if rl.IsWindowFocused() || args.shot != "" else 20) // the game has the machine
		ui.ui_begin(&app.view)
		ui.kit_input(&app.kit)
		rl.BeginDrawing()
		draw(app)
		if args.shot != "" && rl.GetTime() >= args.after {
			rlgl.DrawRenderBatchActive()
			rl.ExportImage(rl.LoadImageFromScreen(), strings.clone_to_cstring(args.shot))
			break
		}
		rl.EndDrawing()
		free_all(context.temp_allocator)
	}
	if app.session != nil do session_stop(app.session)
	if args.shot == "" do save(app)
	rl.CloseWindow()
	net.net_shutdown()
}

@(private = "file")
app_load :: proc(app: ^App) {
	app.setup = setup_load()
	app.seats[ME] = {name = "You", line = app.setup.me}
	app.count = 1 + copy(app.seats[1:], app.setup.bots)
	app.profiles = res.bot_profiles_load(game.DATA_DIR)
	app.names = make([]string, len(app.profiles))
	for &p, i in app.profiles do app.names[i] = utils.short_string_text(&p.name)
	maps := make([dynamic]string)
	for name in utils.list_files(game.DATA_DIR + "/maps", ".pms") do if strings.has_prefix(name, "ctf_") do append(&maps, name) // what the neural bots learned
	app.maps = maps[:]
	at := 0
	for name, i in app.maps do if strings.equal_fold(name, app.setup.map_name) do at = i
	if len(app.maps) > 0 do app.setup.map_name = app.maps[at]
	app.map_scroll = at - 3
}

@(private = "file")
save :: proc(app: ^App) {
	app.setup.me = app.seats[ME].line
	app.setup.bots = app.seats[1:app.count]
	setup_save(&app.setup)
}

// ---------------------------------------------------------------------------------
// Starting and stopping

@(private = "file")
say :: proc(app: ^App, bad: bool, format: string, args: ..any) {
	delete(app.said)
	app.said = fmt.aprintf(format, ..args)
	app.bad = bad
}

@(private = "file")
start :: proc(app: ^App) {
	save(app)
	say(app, false, "")
	why: string
	app.session, why = session_start(&app.setup, app.seats[:app.count])
	if app.session == nil {
		say(app, true, "%s", why)
		return
	}
	if !app.nogame do game_open(app)
}

@(private = "file")
stop :: proc(app: ^App) {
	session_stop(app.session)
	app.session = nil
	say(app, false, "")
}

// My game, joined to my line. One still open is left as it is.
@(private = "file")
game_open :: proc(app: ^App) {
	if game_running(app) {
		say(app, false, "Your game is still open. Join 127.0.0.1:%d from it, or close it and press OPEN MY GAME.", MY_PORT)
		return
	}
	for path in GAMES {
		if !os.exists(path) do continue
		command := [?]string{path, "-joinurl", fmt.tprintf("127.0.0.1:%d", MY_PORT), fmt.tprintf("-nettrace:%d", TAP_PORT)}
		process, err := os.process_start({command = command[:], stdout = os.stdout, stderr = os.stderr})
		if err != nil {
			say(app, true, "Your game (%s) wouldn't start: %v", path, err)
			return
		}
		app.game = process
		say(app, false, "")
		return
	}
	say(app, true, "The game isn't built. Run scripts/netplay.sh, which builds it, or join 127.0.0.1:%d from another.", MY_PORT)
}

@(private = "file")
game_running :: proc(app: ^App) -> bool {
	process := app.game.? or_return
	state, err := os.process_wait(process, 0)
	if err != nil && !state.exited do return true
	app.game = nil
	return false
}

// ---------------------------------------------------------------------------------
// The window: what is played on the left, who plays and on what line on the right

@(private = "file") EDGE :: 16
@(private = "file") TOP :: 44
@(private = "file") LEFT_W :: 220
@(private = "file") FOOT :: ui.VIEW_HEIGHT - 40
@(private = "file") ROW :: 18
@(private = "file") SCROLL_MAPS :: 1

@(private = "file", rodata)
SKILLS := [?]i32{300, 200, 100, 50, 10}
@(private = "file", rodata)
SKILL_NAMES := [?]string{"Stupid", "Poor", "Normal", "Hard", "Impossible"}
@(private = "file", rodata)
TEAM_NAMES := [?]string{"Alpha", "Bravo"}

@(private = "file")
draw :: proc(app: ^App) {
	k, u := &app.kit, &app.view
	rl.ClearBackground({14, 17, 25, 255})
	rlgl.DisableBackfaceCulling() // the shapes are wound either way
	ui.kit_begin(k, u, rl.GetTime())
	ui.popup_input(k)
	ui.text_at(k, ui.TITLE, "Netplay", EDGE, 10, ui.TEXT)
	tx := EDGE + ui.width_of(u, ui.TITLE, "Netplay") + 12
	ui.text_fit(k, ui.BODY, "A game against neural bots, everyone on a simulated line of their own.", tx, 23, u.width - tx - EDGE, ui.MUTED)

	playing := app.session != nil
	game_side(app, playing)
	x := f32(EDGE + LEFT_W + 20)
	ui.kit_column(k, x, u.width - x - EDGE, TOP, FOOT)
	k.scrolling = false
	k.y = TOP
	seats_side(app, playing)
	moment_side(app, x, u.width - x - EDGE)
	foot(app, playing)

	ui.kit_page_keys(k)
	ui.popup_draw(k)
	ui.kit_end(k)
	if app.session != nil {
		session_set(app.session, app.seats[:app.count])
		capture_set(app.session, app.setup.before, app.setup.after)
	}
}

@(private = "file")
game_side :: proc(app: ^App, playing: bool) {
	k, u := &app.kit, &app.view
	ui.kit_column(k, EDGE, LEFT_W, TOP, FOOT)
	k.scrolling = false
	k.y = TOP
	ui.section(k, "MAP")
	h := f32(9 * ROW + 4)
	maps_draw(app, EDGE, k.y + 2, LEFT_W, h, playing)
	k.y += h + 4

	ui.section(k, "ALLOWED WEAPONS")
	x, y := f32(EDGE), k.y + 2
	primaries, secondaries := PRIMARIES, SECONDARIES
	for guns, group in ([2][]res.Weapon{primaries[:], secondaries[:]}) {
		if group == 1 do x, y = EDGE, y + ui.CTRL_H + 8
		for gun in guns {
			name := GUN_NAMES[gun]
			w := ui.width_of(u, ui.TINY, name) + 12
			if x + w > EDGE + LEFT_W do x, y = EDGE, y + 20
			on := gun_allowed(&app.setup, gun)
			if tick(k, x, y, w, name, on^, playing) do on^ = !on^
			x += w + 4
		}
	}
	k.y = y + 24
	ui.value_select(k, "Bot skill", &app.setup.difficulty, SKILLS[:], SKILL_NAMES[:])
	if playing do ui.text_wrap(k, ui.TINY, "STOP to change these.", EDGE + 2, k.y + 4, LEFT_W, ui.FAINT)
}

// Where the setup has whether `gun` is allowed.
@(private = "file")
gun_allowed :: proc(s: ^Setup, gun: res.Weapon) -> ^bool {
	g := &s.guns
	#partial switch gun {
	case .Desert_Eagles: return &g.desert_eagles
	case .MP5:           return &g.mp5
	case .AK74:          return &g.ak74
	case .Steyr_AUG:     return &g.steyr_aug
	case .Spas12:        return &g.spas12
	case .Ruger77:       return &g.ruger77
	case .M79:           return &g.m79
	case .Barrett:       return &g.barrett
	case .Minimi:        return &g.minimi
	case .Minigun:       return &g.minigun
	case .USSOCOM:       return &g.ussocom
	case .Knife:         return &g.knife
	case .Chainsaw:      return &g.chainsaw
	case .LAW:           return &g.law
	}
	return &s.shuriken
}

// A small button that is on or off; true when pressed.
@(private = "file")
tick :: proc(k: ^ui.Kit, x, y, w: f32, name: string, on, locked: bool) -> bool {
	id := ui.nav_next(k)
	focused := ui.nav_focused(k, id, y, 17)
	hot := !locked && ui.over(k, x, y, w, 17)
	ui.focus_ring(k, focused, x, y, w, 17, ui.RADIUS)
	ui.box(k.ui, x, y, w, 17, ui.ACCENT_SOFT if on else ui.CONTROL_HOT if hot else ui.CONTROL, ui.with_alpha(ui.ACCENT, 120) if on else ui.BORDER)
	ui.text_mid(k, ui.TINY, name, x + 6, y + 8.5, ui.FAINT if !on else ui.MUTED if locked else ui.TEXT)
	pressed := ui.take(k, id, x, y, w, 17) || ui.take_enter(k, focused)
	return pressed && !locked
}

@(private = "file")
maps_draw :: proc(app: ^App, x, y, w, h: f32, playing: bool) {
	k, u := &app.kit, &app.view
	rows := int((h - 4) / ROW)
	most := max(len(app.maps) - rows, 0)
	if ui.over(k, x, y, w, h) && k.wheel != 0 {
		app.map_scroll -= k.wheel * 3
		k.wheel = 0
	}
	app.map_scroll = clamp(app.map_scroll, 0, most)
	track := h - 8
	knob := max(track * f32(rows) / f32(max(len(app.maps), 1)), 10)
	if most > 0 {
		pos := ui.scroll_take(k, SCROLL_MAPS, x + w - 6, y + 4, track, knob, f32(app.map_scroll) / f32(most))
		app.map_scroll = clamp(int(math.round(pos * f32(most))), 0, most)
	}
	ui.box(u, x, y, w, h, ui.WELL, ui.LINE)
	for at in 0 ..< min(rows, len(app.maps)) {
		name := app.maps[app.map_scroll + at]
		ry := y + 2 + f32(at) * ROW
		on := name == app.setup.map_name
		if on do ui.rrect(u, x + 2, ry, w - 4, ROW, ui.RADIUS, ui.ACCENT_SOFT)
		else if !playing && ui.over(k, x, ry, w, ROW) do ui.rrect(u, x + 2, ry, w - 4, ROW, ui.RADIUS, ui.HOVER)
		ui.text_fit(k, ui.BODY, name, x + 10, ry + ROW / 2, w - 26, ui.TEXT if on else ui.FAINT if playing else ui.MUTED)
		if ui.take(k, -1, x, ry, w, ROW) && !playing do app.setup.map_name = name
	}
	if most > 0 do ui.scroll_draw(k, SCROLL_MAPS, x + w - 6, y + 4, track, knob, f32(app.map_scroll) / f32(most))
}

@(private = "file")
seats_side :: proc(app: ^App, playing: bool) {
	k := &app.kit
	x, w := k.x, k.w
	ui.section(k, "PLAYERS")
	now: [MAX_SEATS]Seat_Now
	if playing do now = session_now(app.session)
	// two columns once there are more than eight
	columns := 1 if app.count <= 8 else 2
	column_w := (w - f32(columns - 1) * 8) / f32(columns)
	y := k.y + 2
	for &seat, i in app.seats[:app.count] {
		seat_row(app, i, &seat, now[i], playing, x + f32(i / 8) * (column_w + 8), y + f32(i % 8) * ROW, column_w)
	}
	k.y = y + f32(min(app.count, 8)) * ROW + 6

	full := app.count == MAX_SEATS
	if ui.button_at(k, x, k.y, 84, ui.CTRL_H, "ADD A BOT", false, playing || full) {
		alpha := 1
		for seat in app.seats[1:app.count] do if seat.team == .Alpha do alpha += 1
		profile := (app.count * 5 + 2) % max(len(app.names), 1)
		app.seats[app.count] = {app.names[profile] if len(app.names) > 0 else "Bot", .Alpha if alpha * 2 <= app.count else .Bravo, ANY, ANY, {ping = 100, drop_every = 5}}
		app.picked = app.count
		app.count += 1
	}
	if ui.button_at(k, x + 92, k.y, 84, ui.CTRL_H, "REMOVE", false, playing || app.picked == ME) {
		copy(app.seats[app.picked:], app.seats[app.picked + 1:app.count])
		app.count -= 1
		app.picked = min(app.picked, app.count - 1)
	}
	if ui.button_at(k, x + 184, k.y, 150, ui.CTRL_H, "THIS LINE FOR ALL BOTS", false, app.count < 2) {
		for &seat in app.seats[1:app.count] do seat.line = app.seats[app.picked].line
	}
	k.y += ui.CTRL_H + 4

	seat := &app.seats[app.picked]
	if app.picked == ME {
		ui.section(k, "YOUR LINE")
	} else {
		ui.section(k, strings.to_upper(seat.name, context.temp_allocator))
		bot_edit(app, seat, playing, x, k.y, w)
		k.y += ui.CTRL_H + 6
	}
	l := &seat.line
	ui.slider(k, "Ping", &l.ping, 0, PING_MOST, 5, "%d ms")
	ui.slider(k, "Jitter, on top of it", &l.jitter, 0, JITTER_MOST, 5, "%d ms")
	ui.slider(k, "Packets lost", &l.loss, 0, LOSS_MOST, 1, "%d%%")
	ui.slider(k, "Drop: nothing gets through for", &l.drop_for, 0, DROP_FOR_MOST, 50, "%d ms")
	if l.drop_for > 0 do ui.slider(k, "Drop every", &l.drop_every, 1, DROP_EVERY_MOST, 1, "%d s")
}

// How much is kept of a moment marked, on one row.
@(private = "file")
moment_side :: proc(app: ^App, x, w: f32) {
	k := &app.kit
	if k.y < FOOT - 60 do ui.section(k, "A MARKED MOMENT") // many players leave no room for it
	y, half := k.y, (w - 12) / 2
	ui.kit_column(k, x, half, TOP, FOOT)
	k.scrolling = false
	k.y = y
	ui.slider(k, "Before", &app.setup.before, 1, MOMENT_MOST, 1, "%d s")
	ui.kit_column(k, x + half + 12, half, TOP, FOOT)
	k.scrolling = false
	k.y = y
	ui.slider(k, "After", &app.setup.after, 0, MOMENT_MOST, 1, "%d s")
}

// The moment last kept, in the netview, which is a program of its own.
@(private = "file")
look :: proc(app: ^App, path: string) {
	for viewer in VIEWERS {
		if !os.exists(viewer) do continue
		command := [?]string{viewer, path}
		if _, err := os.process_start({command = command[:], stdout = os.stdout, stderr = os.stderr}); err != nil do say(app, true, "The netview (%s) wouldn't start: %v", viewer, err)
		return
	}
	say(app, true, "The netview isn't built. Run scripts/netplay.sh, which builds it.")
}

@(private = "file")
seat_row :: proc(app: ^App, i: int, seat: ^Seat, now: Seat_Now, playing: bool, x, y, w: f32) {
	k, u := &app.kit, &app.view
	cy := y + ROW / 2
	if i == app.picked do ui.rrect(u, x, y, w, ROW, ui.RADIUS, ui.ACCENT_SOFT)
	else if ui.over(k, x, y, w, ROW) do ui.rrect(u, x, y, w, ROW, ui.RADIUS, ui.HOVER)
	team := rl.Color{210, 60, 50, 255} if seat.team == .Alpha else rl.Color{70, 120, 220, 255}
	ui.circle(u, x + 9, cy, 3.5, ui.TEXT if i == ME else team)
	ui.text_fit(k, ui.BOLD, seat.name, x + 18, cy, 64, ui.TEXT)
	at := x + 86
	right := x + w - 6
	if playing {
		text, color := "joining", ui.FAINT
		switch {
		case now.out:     text, color = "OUT", ui.BAD
		case now.playing: text, color = fmt.tprintf("%d ms now", now.ping), ui.GOOD
		case i == ME:     text = "not in"
		}
		right -= ui.width_of(u, ui.TINY, text)
		ui.text_mid(k, ui.TINY, text, right, cy, color)
		right -= 8
	}
	if i != ME && w > 300 {
		guns := fmt.tprintf("%s, %s", GUN_NAMES[seat.primary], GUN_NAMES[gun_shown(seat.secondary)])
		ui.text_fit(k, ui.TINY, guns, at, cy, 98, ui.MUTED)
		at += 102
	}
	ui.text_fit(k, ui.TINY, line_said(seat.line), at, cy, right - at, ui.MUTED)
	if ui.take(k, -1, x, y, w, ROW) do app.picked = i
}

@(private = "file")
gun_shown :: proc(gun: res.Weapon) -> res.Weapon {
	return gun if GUN_NAMES[gun] != "" else ANY
}

// Who the bot is, its team and its weapons, on one line.
@(private = "file")
bot_edit :: proc(app: ^App, seat: ^Seat, playing: bool, x, y, w: f32) {
	k := &app.kit
	each := (w - 3 * 6) / 4
	if len(app.names) > 0 {
		// who it is stands while it plays
		if at := ui.dropdown_at(k, x, y, each, app.names, profile_named(app.profiles, seat.name)); at >= 0 && !playing do seat.name = app.names[at]
	}
	if at := ui.dropdown_at(k, x + each + 6, y, each, TEAM_NAMES[:], 0 if seat.team == .Alpha else 1); at >= 0 do seat.team = .Alpha if at == 0 else .Bravo
	primaries, secondaries := PRIMARIES, SECONDARIES
	gun_dropdown(app, &seat.primary, primaries[:], x + 2 * (each + 6), y, each)
	gun_dropdown(app, &seat.secondary, secondaries[:], x + 3 * (each + 6), y, each)
}

// A bot's weapon: a random one every life, or one of `guns`. One that isn't allowed can be
// asked for, and is a random one as long as it isn't.
@(private = "file")
gun_dropdown :: proc(app: ^App, gun: ^res.Weapon, guns: []res.Weapon, x, y, w: f32) {
	off := setup_off(app.setup.guns, app.setup.shuriken)
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "Random weapon")
	current := 0
	for g, i in guns {
		append(&names, fmt.tprintf("%s (not allowed)", GUN_NAMES[g]) if g in off else GUN_NAMES[g])
		if g == gun^ do current = i + 1
	}
	if at := ui.dropdown_at(&app.kit, x, y, w, names[:], current); at >= 0 do gun^ = ANY if at == 0 else guns[at - 1]
}

@(private = "file")
foot :: proc(app: ^App, playing: bool) {
	k, u := &app.kit, &app.view
	ui.rule(u, EDGE, u.width - EDGE, FOOT, ui.LINE)
	y := f32(FOOT + 7)
	right := u.width - EDGE
	if playing {
		if ui.button_at(k, right - 100, y, 100, 26, "STOP", false, false) {
			stop(app)
			return
		}
		right -= 108
		if !session_now(app.session)[ME].playing && !game_running(app) {
			if ui.button_at(k, right - 130, y, 130, 26, "OPEN MY GAME", true, false) do game_open(app)
			right -= 138
		}
		if ui.button_at(k, right - 100, y, 100, 26, "MARK (F8)", false, false) do capture_mark(app.session, time.tick_now()._nsec)
		right -= 108
	} else {
		if ui.button_at(k, right - 100, y, 100, 26, "START", true, len(app.maps) == 0) do start(app)
		right -= 108
	}
	marked, unkept := "", false
	if playing {
		path: string
		marked, unkept, path = capture_said(app.session)
		if path != app.kept && path != "" {
			delete(app.kept)
			app.kept = strings.clone(path)
		}
	}
	if app.kept != "" {
		if ui.button_at(k, right - 100, y, 100, 26, "LOOK AT IT", false, false) do look(app, app.kept)
		right -= 108
	}
	text, color := app.said, ui.BAD if app.bad else ui.WARN
	if text == "" && marked != "" do text, color = marked, ui.BAD if unkept else ui.GOOD
	if text == "" {
		color = ui.MUTED
		text = "Lines and bots' weapons can be changed as you play. F8 in your game marks a moment to look at." if playing else "START opens your game and joins it. Pick your team and weapons there."
	}
	ui.text_fit(k, ui.BODY, text, EDGE, y + 13, right - EDGE - 8, color)
}
