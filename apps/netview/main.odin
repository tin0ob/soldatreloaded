package main

// The netview: a netlab run looked at (core/nettrace), tick by tick: two clients' worlds side
// by side, as the game draws them, and the server's between them; every shot as
// each has it; the messages between them on their way, and what each held.
//
//   odin test tests/netlab -define:NETLAB_SAVE=true     runs to look at, in build/netlab/
//   scripts/netplay.sh                                  or a moment marked in the netplay
//   odin run apps/netview                               pick one, or rename or delete them
//   odin run apps/netview -- <file.nettrace>            or open it
//
// From the repository's root. -tick:<n> opens it there, -packet:<n> with that
// packet's fields,
// -first:<n> and -second:<n> with those clients on the left and the right, -follow:<n> with every camera on that soldier, and
// -shot:<file.png> writes the picture and leaves. -strips:<dir> draws the strips there, each a
// run's key frames in one picture, and leaves (scripts/netcode-strips.sh); with -before:<dir>, each
// under its earlier one too.
//
//   main.odin      this: the window, the file, the keys
//   worlds.odin    the worlds, drawn, and how far a client's is from the server's
//   buttons.odin   the keys each client's player holds
//   shots.odin     every shot's flight on every side, and the hits
//   strip.odin     a run's key frames in one picture
//   film.odin      and the same run as a film, held at each of them
//   packets.odin   the packets by tick, sent and received
//   messages.odin  the timeline, the packets' lanes, and a packet's fields

import "core:flags"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"
import "../../apps/idle"

RUNS_DIR :: "../build/netlab" // from assets/, where the game's files are read

BACK :: rl.Color{18, 20, 24, 255}
PANEL :: rl.Color{28, 31, 37, 255}
LINE :: rl.Color{58, 64, 74, 255}
TEXT :: rl.Color{222, 226, 232, 255}
DIM :: rl.Color{140, 148, 160, 255}
LIT :: rl.Color{255, 208, 92, 255}
BAD :: rl.Color{240, 88, 80, 255}
GOOD :: rl.Color{110, 210, 130, 255}
BLUE :: rl.Color{110, 168, 240, 255}
ORANGE :: rl.Color{240, 160, 70, 255}
PURPLE :: rl.Color{196, 140, 255, 255}

SPEEDS := [?]f32{0.05, 0.1, 0.25, 0.5, 1, 2, 4}

Arguments :: struct {
	file:   string `args:"pos=0" usage:"the .nettrace to open"`,
	tick:   int `usage:"the network tick to open at"`,
	packet: int `usage:"the packet to pick, by its number"`,
	first:  int `usage:"the client to show on the left, from 0"`,
	second: int `usage:"and on the right"`,
	follow: int `usage:"the soldier to keep every camera on, from 0"`,
	shot:   string `usage:"write a picture here and leave"`,
	strips: string `usage:"draw the strips in this directory and leave"`,
	before: string `usage:"a directory of earlier strips to put them under"`,
	films:  string `usage:"make films of the strips in this directory and leave (needs ffmpeg)"`,
}

Asking :: enum {Nothing, Delete, Rename}

NAME_MOST :: 100 // letters in a run's name

// The trace's marks, and one of the viewer's own where its worlds begin.
Shown_Mark :: struct {
	tick:  int,
	text:  string,
	color: rl.Color,
}

App :: struct {
	font:    rl.Font,
	runs:    []os.File_Info, // to pick from
	runs_scroll: f32,
	chosen:  int,           // the run the keys are on, or the mouse was last moved over
	asking:  Asking,        // of the run `asked`, by index
	asked:   int,
	name:    [dynamic]u8,   // the new one being written, and where in it
	cursor:  int,
	error:   string,
	open:    bool,
	trace:   nettrace.Trace,
	arena:   virtual.Arena, // what is worked out of the trace
	said:    []nettrace.Inspected, // by packet
	fresh:   []string,      // by packet: the words it was the first to carry, none for most
	marks:   [dynamic]Shown_Mark, // by tick
	lost:    []int,         // packets lost, by tick index
	index:   int,           // the tick shown: ticks[index], the network's tick index + 1
	playing: bool,
	speed:   int,           // in SPEEDS
	clock:   f32,
	shown:   [2]int,        // the sides shown, left and right, no two the same
	menu:    int,           // the one of them whose list to pick another from is down, -1 for none
	server:  bool,          // the server's world shown between two clients' too
	picked:  int,           // the packet picked, by index; -1 for none
	scroll:  f32,           // of its fields
	streams: bool,          // the two streams' packets shown, those with nothing new too
	list:    Packets,
	keys:    bool,          // the players' keys shown
	lanes:   bool,          // the packets drawn on their way, over the list
	share:   [3]f32,        // the worlds' of the window's height, the packets' of what is left with one picked, and the lanes' of the window's
	pulled:  int,           // which of them the mouse has the edge of, -1 for none
	worlds:  Worlds,
}

main :: proc() {
	args := Arguments{first = -1, second = -1, follow = -1}
	flags.parse_or_exit(&args, os.args, .Odin)
	if args.file != "" {
		if full, err := filepath.abs(args.file, context.allocator); err == nil do args.file = full
	}
	for path in ([?]^string{&args.shot, &args.strips, &args.before, &args.films}) {
		if path^ == "" do continue
		if full, err := filepath.abs(path^, context.allocator); err == nil do path^ = full
	}
	if os.exists("assets") do os.change_directory("assets")
	if !os.exists(game.DATA_DIR) {
		fmt.eprintln("run the netview from the repository's root, where assets/ is")
		os.exit(1)
	}

	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.WINDOW_HIDDEN, .MSAA_4X_HINT} if args.shot != "" || args.strips != "" || args.films != "" else {.WINDOW_RESIZABLE, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.InitWindow(1600, 960, "Soldat Reloaded netview")
	defer rl.CloseWindow()
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(60)

	app := new(App)
	app.font = rl.LoadFontEx("mods/classic/fonts/play-regular.ttf", 32, nil, 0)
	rl.SetTextureFilter(app.font.texture, .BILINEAR)
	app.speed = slice.linear_search(SPEEDS[:], 1) or_else 0
	app.streams = true
	app.server = true
	app.keys = true
	app.picked = -1
	app.lanes = true
	app.share, app.pulled = {0.42, 0.55, 0.14}, -1
	worlds_init(&app.worlds)
	if args.films != "" {
		if !films_make(app, args.films) do os.exit(1)
		return
	}
	if args.strips != "" {
		if !strips_draw(app, args.strips, args.before) do os.exit(1)
		return
	}
	if args.file != "" do run_open(app, args.file)
	else do runs_list(app)
	if app.open {
		if args.tick > 0 do go_to(app, args.tick - 1)
		if args.first >= 0 do side_show(app, 0, args.first + 1)
		if args.second >= 0 do side_show(app, 1, args.second + 1)
		if args.follow >= 0 && args.follow < game.MAX_PLAYERS do app.worlds.follow = args.follow
		if args.packet > 0 && args.packet <= len(app.trace.packets) do app.picked = args.packet - 1
	}

	if args.shot != "" {
		if !app.open {
			fmt.eprintln(app.error)
			os.exit(1)
		}
		for _ in 0 ..< 3 do frame(app)
		image := rl.LoadImageFromScreen()
		if !rl.ExportImage(image, strings.clone_to_cstring(args.shot)) do os.exit(1)
		return
	}
	idler: idle.Idler
	for !rl.WindowShouldClose() {
		if !idle.due(&idler, app.open && app.playing) do continue
		if !app.open && app.asking == .Nothing && rl.IsKeyPressed(.ESCAPE) do break
		if app.open do keys(app)
		frame(app)
	}
}

frame :: proc(app: ^App) {
	rl.BeginDrawing()
	rl.ClearBackground(BACK)
	if app.open do run_draw(app)
	else do runs_draw(app)
	rl.EndDrawing()
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------------
// The runs

RUN_ROW :: 34 // a row's height

// The runs there are now, the one chosen still so if it is there, or else what is in its place.
runs_list :: proc(app: ^App) {
	was := app.runs[app.chosen].name if app.chosen < len(app.runs) else ""
	entries, _ := os.read_all_directory_by_path(RUNS_DIR, context.allocator)
	kept := make([dynamic]os.File_Info)
	for entry in entries do if strings.has_suffix(entry.name, nettrace.EXTENSION) do append(&kept, entry)
	slice.sort_by(kept[:], proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	app.runs = kept[:]
	app.asking = .Nothing
	app.chosen = clamp(app.chosen, 0, max(len(app.runs) - 1, 0))
	for run, i in app.runs do if run.name == was do app.chosen = i
}

// The arrows, page up and down, home and end go about the runs.
@(private = "file")
runs_keys :: proc(app: ^App) {
	held :: proc(key: rl.KeyboardKey) -> bool {return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key)}
	high := f32(rl.GetScreenHeight()) - 160
	page := max(int(high / RUN_ROW), 1)
	to := app.chosen
	if held(.UP) do to -= 1
	if held(.DOWN) do to += 1
	if held(.PAGE_UP) do to -= page
	if held(.PAGE_DOWN) do to += page
	if rl.IsKeyPressed(.HOME) do to = 0
	if rl.IsKeyPressed(.END) do to = len(app.runs) - 1
	to = clamp(to, 0, len(app.runs) - 1)
	if to == app.chosen do return
	app.chosen = to
	at := f32(to) * RUN_ROW
	app.runs_scroll = clamp(app.runs_scroll, at + RUN_ROW - high, at) // kept in sight
}

@(private = "file")
run_ask :: proc(app: ^App, asking: Asking) {
	app.asking, app.asked, app.error = asking, app.chosen, ""
	clear(&app.name)
	append(&app.name, strings.trim_suffix(app.runs[app.chosen].name, nettrace.EXTENSION))
	app.cursor = len(app.name)
}

runs_draw :: proc(app: ^App) {
	text(app, "Netlab runs", {40, 30}, 30)
	text(app, "build/netlab, made by: odin test tests/netlab -define:NETLAB_SAVE=true, or a moment marked in the netplay", {40, 68}, 17, DIM)
	if app.error != "" do text(app, app.error, {40, 92}, 17, BAD)
	keys_said :: "up/down   enter open   delete   esc leave"
	text(app, keys_said, {f32(rl.GetScreenWidth()) - 40 - text_width(app, keys_said, 17), 40}, 17, DIM)
	if len(app.runs) == 0 {
		text(app, "There are none yet.", {40, 130}, 20)
		return
	}
	app.runs_scroll = clamp(app.runs_scroll - rl.GetMouseWheelMove() * 60, 0, max(f32(len(app.runs)) * RUN_ROW - f32(rl.GetScreenHeight()) + 160, 0))
	if app.asking != .Nothing && rl.IsKeyPressed(.ESCAPE) do app.asking, app.error = .Nothing, ""
	entered := rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER)
	if app.asking == .Nothing {
		runs_keys(app)
		if rl.IsKeyPressed(.DELETE) do run_ask(app, .Delete)
		else if entered {
			run_open(app, fmt.tprintf("%s/%s", RUNS_DIR, app.runs[app.chosen].name))
			return
		}
	}
	pressed := rl.IsMouseButtonPressed(.LEFT)
	moved := pressed || rl.GetMouseDelta() != {} || rl.GetMouseWheelMove() != 0 // a mouse at rest leaves the choice to the keys
	for run, i in app.runs {
		row := rl.Rectangle{30, 120 + f32(i) * RUN_ROW - app.runs_scroll, f32(rl.GetScreenWidth()) - 60, RUN_ROW - 2}
		if row.y < 112 do continue
		name := strings.trim_suffix(run.name, nettrace.EXTENSION)
		right := row.x + row.width - 110 // where the buttons end, before the size
		text(app, fmt.tprintf("%.1f MB", f64(run.size) / 1e6), {row.x + row.width - 90, row.y + 7}, 17, DIM)
		if app.asking != .Nothing && app.asked == i {
			// Cancel where the button that asked was, so a second click of it does no harm
			rl.DrawRectangleRec({row.x, row.y, right - row.x, row.height}, PANEL)
			cancel := button(app, "Cancel", &right, row.y, TEXT)
			#partial switch app.asking {
			case .Delete:
				sure := button(app, "Delete it", &right, row.y, BAD)
				text(app, fmt.tprintf("Delete %s for good? Enter deletes it, esc doesn't", name), {row.x + 10, row.y + 6}, 19, BAD)
				if sure || entered {
					run_delete(app, run.name)
					return
				}
			case .Rename:
				sure := button(app, "Rename", &right, row.y, GOOD)
				name_edit(app, {row.x + 10, row.y + 6})
				if sure || entered {
					run_rename(app, run.name, string(app.name[:]))
					return
				}
			}
			if cancel do app.asking, app.error = .Nothing, ""
			if pressed do return // no other row's
			continue
		}
		over := app.asking == .Nothing && rl.CheckCollisionPointRec(rl.GetMousePosition(), row)
		if over && moved do app.chosen = i
		chosen := app.asking == .Nothing && i == app.chosen
		if chosen do rl.DrawRectangleRec({row.x, row.y, right - row.x, row.height}, PANEL)
		text(app, name, {row.x + 10, row.y + 6}, 19, LIT if chosen else TEXT)
		if !chosen do continue
		asks := Asking.Nothing
		if button(app, "Delete", &right, row.y, BAD) do asks = .Delete
		if button(app, "Rename", &right, row.y, TEXT) do asks = .Rename
		if asks != .Nothing {
			run_ask(app, asks)
			return
		}
		if over && pressed {
			run_open(app, fmt.tprintf("%s/%s", RUNS_DIR, run.name))
			return
		}
	}
}

// A button ending at `right`, which is moved to before it; whether it was just pressed.
@(private = "file")
button :: proc(app: ^App, label: string, right: ^f32, y: f32, color: rl.Color) -> bool {
	box := rl.Rectangle{0, y + 3, text_width(app, label, 17) + 20, 26}
	box.x = right^ - box.width
	right^ = box.x - 8
	over := rl.CheckCollisionPointRec(rl.GetMousePosition(), box)
	rl.DrawRectangleRec(box, LINE if over else BACK)
	rl.DrawRectangleLinesEx(box, 1, LINE)
	text(app, label, {box.x + 10, box.y + 4}, 17, color)
	return over && rl.IsMouseButtonPressed(.LEFT)
}

// The name being written, with what is typed taken into it.
@(private = "file")
name_edit :: proc(app: ^App, at: [2]f32) {
	again :: proc(key: rl.KeyboardKey) -> bool {return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key)}
	control := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
	for c := rl.GetCharPressed(); c != 0; c = rl.GetCharPressed() {
		if c < ' ' || c > '~' || c == '/' || c == '\\' || len(app.name) >= NAME_MOST do continue // the font has no others, and no directories
		inject_at(&app.name, app.cursor, u8(c))
		app.cursor += 1
	}
	if again(.LEFT) do app.cursor = max(app.cursor - 1, 0)
	if again(.RIGHT) do app.cursor = min(app.cursor + 1, len(app.name))
	if rl.IsKeyPressed(.HOME) do app.cursor = 0
	if rl.IsKeyPressed(.END) do app.cursor = len(app.name)
	if again(.BACKSPACE) && app.cursor > 0 {
		from := 0 if control else app.cursor - 1
		remove_range(&app.name, from, app.cursor)
		app.cursor = from
	}
	if again(.DELETE) && app.cursor < len(app.name) do ordered_remove(&app.name, app.cursor)
	text(app, string(app.name[:]), at, 19, LIT)
	x := at.x + text_width(app, string(app.name[:app.cursor]), 19)
	rl.DrawRectangleRec({x, at.y - 1, 2, 22}, LIT)
}

@(private = "file")
run_delete :: proc(app: ^App, file: string) {
	app.error = ""
	if error := os.remove(fmt.tprintf("%s/%s", RUNS_DIR, file)); error != nil do app.error = fmt.aprintf("%s isn't deleted: %v", file, error)
	runs_list(app)
}

// The run in `file` called `name` from now; never over another.
@(private = "file")
run_rename :: proc(app: ^App, file, name: string) {
	app.error = ""
	to := fmt.tprintf("%s%s", strings.trim_space(name), nettrace.EXTENSION)
	if to == file {
		app.asking = .Nothing
		return
	}
	// what can't be is said, and the name stays to be put right
	if to == nettrace.EXTENSION || to[0] == '.' {
		app.error = "a run needs a name, not beginning with a dot"
		return
	}
	path := fmt.tprintf("%s/%s", RUNS_DIR, to)
	if os.exists(path) {
		app.error = fmt.aprintf("there is a %s already", to)
		return
	}
	if error := os.rename(fmt.tprintf("%s/%s", RUNS_DIR, file), path); error != nil {
		app.error = fmt.aprintf("%s isn't renamed: %v", file, error)
		return
	}
	runs_list(app)
	for run, i in app.runs do if run.name == to do app.chosen = i
}

// The trace at `path` shown from the first input once everyone is in, or from there if none
// is given, all that is to be known of it worked out.
run_open :: proc(app: ^App, path: string) {
	run_close(app)
	app.error = ""
	if error := nettrace.load(&app.trace, path); error != "" {
		app.error = fmt.aprintf("%s: %s", filepath.base(path), error)
		runs_list(app)
		return
	}
	t := &app.trace
	_ = virtual.arena_init_growing(&app.arena)
	kept := virtual.arena_allocator(&app.arena)
	if len(t.ticks) == 0 || t.side_count < 2 || !worlds_open(&app.worlds, t, kept) {
		app.error = "there is nothing to show in it"
		nettrace.destroy(t)
		runs_list(app)
		return
	}
	app.said = make([]nettrace.Inspected, len(t.packets), kept)
	app.fresh = make([]string, len(t.packets), kept)
	app.lost = make([]int, len(t.ticks) + 1, kept)
	carried: [nettrace.SIDES][nettrace.Fake_Way]u32 // the newest word sent so far
	inspectors: [nettrace.SIDES]nettrace.Inspector
	for &i, conn in inspectors do nettrace.inspector_of(t, &i, conn)
	defer for &i in inspectors do nettrace.inspector_destroy(&i)
	for &p, i in t.packets {
		if p.what == .Message && p.conn < len(inspectors) do app.said[i] = nettrace.inspect(&inspectors[p.conn], nettrace.packet_bytes(t, &p), kept)
		if p.conn < len(carried) && p.copy_of == 0 {
			names := make([dynamic]string, context.temp_allocator)
			for word in app.said[i].words do if word.seq > carried[p.conn][p.way] {
				carried[p.conn][p.way] = word.seq
				if !slice.contains(names[:], word.name) do append(&names, word.name)
			}
			app.fresh[i] = strings.join(names[:], ", ", kept)
		}
		if (p.fate == .Lost || p.tries > 1) && p.sent > 0 && int(p.sent) <= len(t.ticks) do app.lost[p.sent - 1] += 1
	}
	packets_open(app, kept)
	app.open = true
	app.shown = {1, 2 if t.side_count > 2 else 0} // one client alone has the server on its right
	app.menu = -1
	app.picked = -1
	app.playing = false
	app.index = 0
	for app.index < len(t.ticks) - 1 && !t.ticks[app.index].sides[1].there do app.index += 1
	starts := "the recording begins"
	if input := first_input(app, app.index); input >= 0 do app.index, starts = input, "the first input"
	app.marks = make([dynamic]Shown_Mark, kept)
	for &mark in t.marks do append(&app.marks, Shown_Mark{int(mark.tick), utils.short_string_text(&mark.text), mark_color(mark.kind)})
	if app.index > 0 {
		place := 0
		for place < len(app.marks) && app.marks[place].tick <= app.index do place += 1
		inject_at(&app.marks, place, Shown_Mark{app.index + 1, starts, PURPLE})
	}
	for m in t.marks do if m.kind == .Failure || m.kind == .Moment { // straight to what went wrong, or was marked
		go_to(app, int(m.tick) - 1)
		break
	}
	rl.SetWindowTitle(strings.clone_to_cstring(utils.short_string_text(&t.title), context.temp_allocator))
}

run_close :: proc(app: ^App) {
	if !app.open do return
	app.open = false
	worlds_close(&app.worlds)
	nettrace.destroy(&app.trace)
	virtual.arena_destroy(&app.arena)
}

go_to :: proc(app: ^App, index: int) {
	app.index = clamp(index, 0, len(app.trace.ticks) - 1)
}

// ---------------------------------------------------------------------------------
// The keys

HELP :: "arrows step (shift 10), speed; with a packet picked, go about the list   space play   N/P mark   O oddity   X shot   R repeated number   L loss   E error   V server   0-6 left (shift: right)   tab next   F camera   B shots   G ghost   H hitboxes   K keys   S events   M timeline   esc runs"

keys :: proc(app: ^App) {
	held :: proc(key: rl.KeyboardKey) -> bool {return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key)}
	shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
	step := 10 if shift else 1
	listing := app.picked >= 0 && !shift // the arrows are the list's while a packet is picked
	if listing {
		if held(.UP) do picked_move(app, 0, -1)
		if held(.DOWN) do picked_move(app, 0, 1)
		if held(.LEFT) do picked_move(app, -1, 0)
		if held(.RIGHT) do picked_move(app, 1, 0)
	}
	if !listing && held(.RIGHT) {
		app.playing = false
		go_to(app, app.index + step)
	}
	if !listing && held(.LEFT) {
		app.playing = false
		go_to(app, app.index - step)
	}
	if rl.IsKeyPressed(.HOME) do go_to(app, 0)
	if rl.IsKeyPressed(.END) do go_to(app, len(app.trace.ticks))
	if rl.IsKeyPressed(.SPACE) do app.playing = !app.playing
	if !listing && held(.UP) do app.speed = min(app.speed + 1, len(SPEEDS) - 1)
	if !listing && held(.DOWN) do app.speed = max(app.speed - 1, 0)
	if held(.N) do seek(app, 1, proc(app: ^App, i: int) -> bool {return marked(app, i)})
	if held(.P) do seek(app, -1, proc(app: ^App, i: int) -> bool {return marked(app, i)})
	if held(.O) do seek(app, -1 if shift else 1, proc(app: ^App, i: int) -> bool {
		for m in app.trace.marks do if m.kind == .Odd && int(m.tick) - 1 == i do return true
		return false
	})
	if held(.L) do seek(app, -1 if shift else 1, proc(app: ^App, i: int) -> bool {return app.lost[i] > 0})
	if held(.E) do seek(app, -1 if shift else 1, proc(app: ^App, i: int) -> bool {
			for side in clients_shown(app) do if app.worlds.errors[side][i] > ERROR_SHOWN do return true
			return false
		})
	if held(.X) do seek(app, -1 if shift else 1, proc(app: ^App, i: int) -> bool {return shots_at(app, i)})
	if held(.R) do seek(app, -1 if shift else 1, proc(app: ^App, i: int) -> bool {return again_at(app, i)})
	if rl.IsKeyPressed(.TAB) do for &side in app.shown do if side != 0 do side = side % (app.trace.side_count - 1) + 1
	for key, i in ([?]rl.KeyboardKey{.ZERO, .ONE, .TWO, .THREE, .FOUR, .FIVE, .SIX}) do if rl.IsKeyPressed(key) do side_show(app, 1 if shift else 0, i)
	if rl.IsKeyPressed(.V) do app.server = !app.server
	if rl.IsKeyPressed(.M) do app.lanes = !app.lanes
	if rl.IsKeyPressed(.K) do app.keys = !app.keys
	if rl.IsKeyPressed(.S) do app.streams = !app.streams
	worlds_keys(app)
	if rl.IsKeyPressed(.ESCAPE) {
		if app.menu >= 0 do app.menu = -1
		else if app.picked >= 0 do app.picked = -1
		else {
			run_close(app)
			runs_list(app)
			return
		}
	}
	if app.playing {
		app.clock += min(rl.GetFrameTime(), 0.05) * game.TICK_RATE * SPEEDS[app.speed]
		ticks := int(app.clock)
		app.clock -= f32(ticks)
		if app.index + ticks >= len(app.trace.ticks) - 1 do app.playing = false
		go_to(app, app.index + ticks)
	} else {
		app.clock = 0
	}
}

seek :: proc(app: ^App, by: int, is: proc(app: ^App, i: int) -> bool) {
	app.playing = false
	for i := app.index + by; i >= 0 && i < len(app.trace.ticks); i += by {
		if is(app, i) {
			go_to(app, i)
			return
		}
	}
}

// The clients shown: two, or the one there is beside the server.
clients_shown :: proc(app: ^App) -> []int {
	clients := make([dynamic]int, context.temp_allocator)
	for side in app.shown do if side != 0 do append(&clients, side)
	return clients[:]
}

// Side `side` in the place `k` of those shown; what was there goes to the other place if
// the side was in that.
side_show :: proc(app: ^App, k, side: int) {
	if side < 0 || side >= app.trace.side_count do return
	if !slice.contains(app.shown[:], side) do app.worlds.free[side] = false // new here, it is on its player
	for &other, i in app.shown do if i != k && other == side do other = app.shown[k]
	app.shown[k] = side
}

// A team's names and lines; a soldier's of none are as any text.
team_color :: proc(team: res.Team) -> rl.Color {
	#partial switch team {
	case .Alpha: return {255, 120, 90, 255}
	case .Bravo: return {90, 190, 255, 255}
	}
	return TEXT
}

// A side's: the server's own, or its client's team's at the tick shown.
side_color :: proc(app: ^App, side: int) -> rl.Color {
	if side == 0 do return LIT
	at := &app.trace.ticks[app.index].sides[side]
	return team_color(app.worlds.games[0].world.soldiers[at.slot].team) if at.there else TEXT
}

marked :: proc(app: ^App, index: int) -> bool {
	for m in app.marks do if m.tick - 1 == index do return true
	return false
}

// ---------------------------------------------------------------------------------
// The whole of it

run_draw :: proc(app: ^App) {
	w, h := f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
	t := &app.trace
	text(app, utils.short_string_text(&t.title), {12, 8}, 20)
	state := fmt.tprintf("tick %d of %d    %s at %vx", app.index + 1, len(t.ticks), "playing" if app.playing else "stopped", SPEEDS[app.speed])
	text(app, state, {w - text_width(app, state, 18) - 12, 9}, 18, LIT)

	worlds_h := math_floor((h - 38 - 24) * app.share[0])
	worlds_draw(app, {8, 38, w - 16, worlds_h})
	y := 38 + worlds_h + 8
	timeline_draw(app, {8, y, w - 16, 118})
	y += 124
	if app.lanes {
		lanes_h := math_floor((h - 38 - 24) * app.share[2])
		lanes_draw(app, {8, y, w - 16, lanes_h})
		edge_pull(app, 2, y + lanes_h, y, h - 38 - 24, 0.1, 0.35)
		y += lanes_h + 8
	}
	below := h - y - 26
	list_h := math_floor((below - 8) * app.share[1]) if app.picked >= 0 else below
	packets_draw(app, {8, y, w - 16, list_h})
	if app.picked >= 0 && list_h < below do fields_draw(app, {8, y + list_h + 8, w - 16, below - list_h - 8})
	edge_pull(app, 0, 38 + worlds_h, 38, h - 38 - 24)
	if app.picked >= 0 do edge_pull(app, 1, y + list_h, y, below - 8)
	text(app, HELP, {12, h - 21}, 15, DIM)
}

// The gap under a panel, at `y`, pulled up and down with the mouse: its share of the `high`
// from `top`.
@(private = "file")
edge_pull :: proc(app: ^App, k: int, y, top, high: f32, least: f32 = 0.2, most: f32 = 0.7) {
	mouse := rl.GetMousePosition()
	gap := rl.Rectangle{8, y, f32(rl.GetScreenWidth()) - 16, 8}
	if !rl.IsMouseButtonDown(.LEFT) do app.pulled = -1
	else if rl.IsMouseButtonPressed(.LEFT) && rl.CheckCollisionPointRec(mouse, gap) do app.pulled = k
	if app.pulled == k do app.share[k] = clamp((mouse.y - 4 - top) / high, least, most)
	if app.pulled == k || (app.pulled < 0 && rl.CheckCollisionPointRec(mouse, gap)) do rl.DrawRectangleRec({gap.x, gap.y + 3, gap.width, 2}, LIT)
}

math_floor :: proc(x: f32) -> f32 {return f32(int(x))}

text :: proc(app: ^App, str: string, at: [2]f32, size: f32, color := TEXT) {
	rl.DrawTextEx(app.font, strings.clone_to_cstring(str, context.temp_allocator), {math_floor(at.x), math_floor(at.y)}, size, 0, color)
}

text_width :: proc(app: ^App, str: string, size: f32) -> f32 {
	return rl.MeasureTextEx(app.font, strings.clone_to_cstring(str, context.temp_allocator), size, 0).x
}
