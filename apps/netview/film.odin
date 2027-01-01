package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import "../client/draw"

// A strip's run as a film: every side's screen at once, slowed, never held
// but at its end, for what came of it to be read. What is said of the strip's key frames comes up
// as they go by. The screens are in one row, in the strip's order, and the words to the right of
// them: a film of before a change and one of after it go one above the other.
// The frames go to ffmpeg as they are drawn.
//
//   odin run apps/netview -- -films:build/netlab/strips     each <name>.mp4 beside its strip

@(private = "file")
FPS :: 60
@(private = "file")
FRAMES_A_TICK :: 4 // quarter speed, the ones between drawn between
@(private = "file")
END_A_WORD :: f32(0.2) // seconds the last frame is held, for each word of what came of it
@(private = "file")
END_LEAST :: f32(3)
@(private = "file")
END_MOST :: f32(8)
@(private = "file")
SAID_FOR :: 36 // ticks what is said of a side stays up in it, and the run goes on after its last key frame
@(private = "file")
LINGER :: 20 // ticks a hit, a blast's reach and a flight that is over are still shown

@(private = "file")
SIZE :: [2]f32{2560 * SCALE, 500 * SCALE}
@(private = "file")
PANE :: [2]f32{640 * SCALE, 400 * SCALE}
@(private = "file")
SIDE :: f32(16 * SCALE)
@(private = "file")
TOP :: f32(56 * SCALE) // of the row, under the title
@(private = "file")
TITLE_ROW :: f32(28 * SCALE)

@(private = "file")
Film :: struct {
	big, small: rl.RenderTexture2D, // drawn at SCALE, and brought down to what is written
	pipe:       ^os.File,
	frames:     int,
	failed:     bool,
}

films_make :: proc(app: ^App, dir: string) -> bool {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintln("there is no", dir)
		return false
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	app.font = rl.LoadFontEx("mods/classic/fonts/play-regular.ttf", 64, nil, 0)
	rl.SetTextureFilter(app.font.texture, .BILINEAR)
	f: Film
	f.big = rl.LoadRenderTexture(i32(SIZE.x), i32(SIZE.y))
	f.small = rl.LoadRenderTexture(i32(SIZE.x) / SCALE, i32(SIZE.y) / SCALE)
	rl.SetTextureFilter(f.big.texture, .BILINEAR)
	made, failed := 0, 0
	for entry in entries {
		if !strings.has_suffix(entry.name, STRIP_EXTENSION) do continue
		name := strings.trim_suffix(entry.name, STRIP_EXTENSION)
		strip, ready := strip_open(app, dir, name)
		if !ready {
			failed += 1
			continue
		}
		out := fmt.tprintf("%s/%s.mp4", dir, name)
		if film_make(app, &f, &strip, out) {
			made += 1
			fmt.printfln("%s: %.1f s", name, f32(f.frames) / FPS)
		} else {
			fmt.eprintln(name, "couldn't be made: is there an ffmpeg with libx264?")
			failed += 1
		}
		run_close(app)
		free_all(context.temp_allocator)
	}
	fmt.printfln("%d films made in %s", made, dir)
	return failed == 0 && made > 0
}

@(private = "file")
film_make :: proc(app: ^App, f: ^Film, s: ^Strip, out: string) -> bool {
	t := &app.trace
	w := &app.worlds
	first := min(s.zero + 1, s.keys[0].tick) // nothing is kept of what went before
	last := s.keys[len(s.keys) - 1].tick
	if s.width == 0 do last = min(last + SAID_FOR, len(t.ticks)) // a view of the test's own is of no more than its frames
	places := places_find(t)
	defer for p in places do delete(p)
	strip_view(s, &places, first, last)
	s.middle.y -= (PANE.y / PANE.x - CELL.y / CELL.x) * s.width / 2 // a pane is taller than a strip's: what is more of it is sky

	read, write, pipe_err := os.pipe()
	if pipe_err != nil do return false
	process, start_err := os.process_start({
		command = {
			"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
			"-f", "rawvideo", "-pixel_format", "rgba", "-video_size", fmt.tprintf("%dx%d", f.small.texture.width, f.small.texture.height), "-framerate", fmt.tprint(FPS), "-i", "-",
			"-vf", "vflip,format=yuv420p", "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-movflags", "+faststart", out,
		},
		stdin = read, stderr = os.stderr,
	})
	os.close(read)
	if start_err != nil {
		os.close(write)
		return false
	}
	f.pipe, f.frames, f.failed = write, 0, false

	for side in 0 ..< t.side_count {
		w.games[side].world = {}
		w.loaded[side] = -1
		draw.sparks_init(w.effects[side])
	}
	before := new([nettrace.SIDES]draw.Snapshot)
	defer free(before)
	shared := w.before
	defer w.before = shared
	next, key := 0, 0
	for index in 0 ..= last - 1 {
		if f.failed do break
		events := next
		for next < len(s.events) && int(s.events[next].tick) - 1 <= index do next += 1
		for side in 0 ..< t.side_count {
			g := w.games[side]
			w.before = &before[side]
			draw.snapshot_take(w.before, &g.world)
			if !nettrace.world_next(t, side, index, &g.world) do continue
			g.world.polymap = &g.polymap
			g.round = t.ticks[index].sides[side].round
			game.clear_output(&g.output)
			for &happened in s.events[events:next] do if int(happened.tick) - 1 == index && int(happened.side) == side do strip_tell(g, &happened)
			draw.sparks_tick(w.effects[side], g, &w.art, &t.ticks[index].sides[side].blend, w.before)
		}
		if index < first - 1 do continue
		for key < len(s.keys) && s.keys[key].tick - 1 <= index do key += 1
		for k in 1 ..= FRAMES_A_TICK {
			film_draw(app, f, s, &places, before, index, first, last, key, f32(k) / FRAMES_A_TICK, ended = false)
			film_write(f, 1)
		}
	}
	film_draw(app, f, s, &places, before, last - 1, first, last, key, 1, ended = true)
	words := 0
	for found in s.found do words += strings.count(found.text, " ") + 1
	film_write(f, int(clamp(f32(words) * END_A_WORD, END_LEAST, END_MOST) * FPS) if words > 0 else 2 * FPS)

	for side in 0 ..< t.side_count do game.clear_output(&w.games[side].output)
	os.close(f.pipe)
	state, wait_err := os.process_wait(process)
	return !f.failed && wait_err == nil && state.exit_code == 0
}

// What was last drawn, for so many frames.
@(private = "file")
film_write :: proc(f: ^Film, frames: int) {
	image := rl.LoadImageFromTexture(f.small.texture)
	defer rl.UnloadImage(image)
	bytes := ([^]u8)(image.data)[:int(image.width) * int(image.height) * 4]
	for _ in 0 ..< frames {
		for rest := bytes; len(rest) > 0 && !f.failed; {
			n, err := os.write(f.pipe, rest)
			if err != nil || n <= 0 do f.failed = true
			else do rest = rest[n:]
		}
		f.frames += 1
	}
}

@(private = "file", rodata)
NAMES := [nettrace.SIDES]string{0 = "Server", 1 = "John", 2 = "Kate"}

// The sides as they stand at tick index `index`, `said` of the key frames come to.
@(private = "file")
film_draw :: proc(app: ^App, f: ^Film, s: ^Strip, places: ^Places, before: ^[nettrace.SIDES]draw.Snapshot, index, first, last, said: int, alpha: f32, ended: bool) {
	w := &app.worlds
	rl.BeginTextureMode(f.big)
	rl.ClearBackground(BACK)
	text(app, s.title, {SIDE, 14 * SCALE}, 32 * SCALE, LIT)

	at := [2]f32{SIDE, TOP}
	for row in s.rows {
		text(app, NAMES[row.side], {at.x, at.y + 3 * SCALE}, 19 * SCALE, row_color(row.side))
		pane := rl.Rectangle{at.x, at.y + TITLE_ROW, PANE.x, PANE.y}
		w.before = &before[row.side]
		strip_cell(app, s, places, row.side, index, max(index - LINGER, first - 2), first - 2, pane, w.effects[row.side], alpha, SAID_FOR)
		if row.side > 0 do line_draw(app, s, row.side, index + 1, {pane.x, pane.y})
		at.x += PANE.x + GAP
	}
	words_draw(app, s, {at.x, SIDE, SIZE.x - SIDE - at.x, SIZE.y - 2 * SIDE}, index, first, last, said, ended)
	rl.EndTextureMode()

	rl.BeginTextureMode(f.small)
	from := rl.Rectangle{0, 0, SIZE.x, -SIZE.y} // a render texture is upside down
	rl.DrawTexturePro(f.big.texture, from, {0, 0, SIZE.x / SCALE, SIZE.y / SCALE}, {}, 0, rl.WHITE)
	rl.EndTextureMode()
}

// How a player's line is at `tick`, in the corner of their screen: the ping, by how bad it is, and
// PACKET LOSS for as long as no packet gets through.
@(private = "file")
line_draw :: proc(app: ^App, s: ^Strip, side, tick: int, corner: [2]f32) {
	SIZE :: 24 * SCALE
	ping := s.pings[side]
	number := fmt.tprintf("ping: %dms", ping)
	lost := false
	for o in s.outs do lost |= o.side == side && tick >= o.from && tick < o.to
	wide := text_width(app, number, SIZE)
	loss_at := corner.x + 10 * SCALE + wide + 12 * SCALE
	right := loss_at + text_width(app, "PACKET LOSS", SIZE) if lost else corner.x + 10 * SCALE + wide
	rl.DrawRectangleRec({corner.x, corner.y, right + 10 * SCALE - corner.x, SIZE + 8 * SCALE}, {12, 14, 18, 215})
	text(app, number, {corner.x + 10 * SCALE, corner.y + 4 * SCALE}, SIZE, GOOD if ping <= 50 else ORANGE if ping <= 120 else BAD)
	if lost do text(app, "PACKET LOSS", {loss_at, corner.y + 4 * SCALE}, SIZE, BAD)
}

// The time, what has happened so far or, at the end, what came of it, and how far along it is.
@(private = "file")
words_draw :: proc(app: ^App, s: ^Strip, box: rl.Rectangle, index, first, last, said: int, ended: bool) {
	rl.DrawRectangleRec(box, PANEL)
	x, y := box.x + 16 * SCALE, box.y + 10 * SCALE
	wide := box.width - 32 * SCALE
	text(app, fmt.tprintf("%d ms", (index + 1 - s.zero) * 1000 / game.TICK_RATE), {x, y}, 32 * SCALE, LIT)
	note := fmt.tprintf("1/%d speed", FRAMES_A_TICK)
	text(app, note, {x + wide - text_width(app, note, 18 * SCALE), y + 8 * SCALE}, 18 * SCALE, DIM)
	y += 44 * SCALE
	y += 6 * SCALE
	rl.DrawRectangleRec({x, y, wide, 1 * SCALE}, LINE)
	y += 12 * SCALE
	// as large as all there is to say in the film leaves room for, so it keeps its size
	room := box.y + box.height - 30 * SCALE - y
	found := ended && len(s.found) > 0
	size := f32(24 * SCALE)
	for size > 12 * SCALE && words_body(app, s, {x, y}, wide, size, index, len(s.keys) if !found else said, found, show = false) > room do size -= 1 * SCALE
	words_body(app, s, {x, y}, wide, size, index, said, found, show = true)

	bar := rl.Rectangle{x, box.y + box.height - 20 * SCALE, wide, 4 * SCALE}
	along :: proc(bar: rl.Rectangle, tick, first, last: int) -> f32 {return bar.x + bar.width * f32(tick - first) / f32(max(last - first, 1))}
	rl.DrawRectangleRec(bar, LINE)
	rl.DrawRectangleRec({bar.x, bar.y, along(bar, index + 1, first, last) - bar.x, bar.height}, LIT)
	for key, k in s.keys do rl.DrawCircleV({along(bar, key.tick, first, last), bar.y + bar.height / 2}, 5 * SCALE, LIT if k < said else LINE)
}

// What has happened so far, the latest the larger, or with `found` what came of it, from `at` down.
// How high it is; drawn only with `show`.
@(private = "file")
words_body :: proc(app: ^App, s: ^Strip, at: [2]f32, wide, size: f32, index, said: int, found, show: bool) -> f32 {
	at := at
	top := at.y
	say :: proc(app: ^App, str: string, at: ^[2]f32, wide, size: f32, color: rl.Color, show: bool) {
		for line in lines_of(app, str, wide, size) {
			if show do text(app, line, at^, size, color)
			at.y += size * 1.2
		}
	}
	if found {
		say(app, s.keys[len(s.keys) - 1].caption, &at, wide, size * 0.85, DIM, show)
		at.y += size * 0.3
		at.x += size * 0.9
		for f in s.found {
			if show do rl.DrawCircleV({at.x - size * 0.65, at.y + size * 0.6}, size * 0.25, f.color)
			say(app, f.text, &at, wide - size * 0.9, size, f.color, show)
			at.y += size * 0.25
		}
		return at.y - top
	}
	for key, k in s.keys[:said] {
		say(app, key.caption, &at, wide, size if k == said - 1 else size * 0.8, TEXT if index + 1 - key.tick < SAID_FOR else DIM, show)
		at.y += size * 0.15
	}
	return at.y - top
}
