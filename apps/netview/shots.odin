package main

import "core:fmt"

import rl "vendor:raylib"

import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"

// Every shot's flight as each side had it, and the hits. A shot heard from another machine
// is run forward to its shooter's present in the tick it is heard (bullet_hear), and on a
// slow line has mostly ended by the end of that tick: no world ever holds it flying. Its
// slot still says where it was fired from, though, and the trace where it stopped, so it is
// drawn all the same, dashed.

AGAIN_WITHIN :: 60 // ticks: a shot of an earlier life may have the number rightly
SHOWN_AFTER :: 14 // ticks a flight stays on, fading, after its end, and a hit

Flight :: struct {
	owner:    game.Soldier_Id,
	number:   u32,
	points:   [dynamic]utils.Vec2, // where it was fired from, then each tick's end
	first:    int,  // the tick index it is first there after
	last:     int,  // it ended in
	ended:    bool,
	at_once:  bool, // begun and ended in one tick
	again:    bool, // its number is its owner's last shot's too, which no two should share
}

@(rodata)
OWNER_COLORS := [?]rl.Color{{255, 120, 90, 255}, {90, 190, 255, 255}, {150, 235, 110, 255}, {225, 140, 255, 255}}

// A side's flights carried on by the tick `index`, from its world before and after it.
// `flying`: the flight each slot is in, -1 for none. `stops`: the trace's stops gone by.
shots_walk :: proc(t: ^nettrace.Trace, flights: ^[dynamic]Flight, flying: ^[game.MAX_BULLETS]int, stops: ^int, side, index: int, was, now: ^game.World) {
	now_tick := u32(index + 1)
	for stops^ < len(t.stops) && t.stops[stops^].tick < now_tick do stops^ += 1
	for &b, slot in now.bullets {
		old := &was.bullets[slot]
		// another shot in the slot: the number alone may repeat, the rest hardly
		if b.fired_from != old.fired_from || b.shot != old.shot || b.command != old.command || b.owner != old.owner || (b.active && !old.active) {
			if last := flying[slot]; last >= 0 do flight_end(&flights[last], index, flights[last].points[len(flights[last].points) - 1])
			points := make([dynamic]utils.Vec2, flights.allocator)
			append(&points, b.fired_from)
			again := false
			#reverse for &f in flights {
				if f.owner != b.owner do continue
				again = f.number == b.shot && index - f.first < AGAIN_WITHIN
				break
			}
			append(flights, Flight{owner = b.owner, number = b.shot, points = points, first = index, last = index, again = again})
			flying[slot] = len(flights) - 1
		}
		if flying[slot] < 0 do continue
		flight := &flights[flying[slot]]
		if b.active {
			append(&flight.points, b.pos)
			flight.last = index
			continue
		}
		stop := b.pos
		for i := stops^; i < len(t.stops) && t.stops[i].tick == now_tick; i += 1 {
			if t.stops[i].side == side && int(t.stops[i].slot) == slot do stop = t.stops[i].pos
		}
		flight_end(flight, index, stop)
		flying[slot] = -1
	}
}

@(private = "file")
flight_end :: proc(flight: ^Flight, index: int, at: utils.Vec2) {
	append(&flight.points, at)
	flight.last = index
	flight.ended = true
	flight.at_once = flight.first == index
}

// Whether a shot began, or someone was hit, in the tick, on a side shown.
shots_at :: proc(app: ^App, index: int) -> bool {
	for b in app.trace.blows do if int(b.tick) - 1 == index do return true
	for side in clients_shown(app) do for f in app.worlds.shots[side] do if f.first == index do return true
	return false
}

// Whether a shot began in the tick with the number of the one before, on its shooter's own
// screen, if that is shown.
again_at :: proc(app: ^App, index: int) -> bool {
	for side in clients_shown(app) do for f in app.worlds.shots[side] {
		if f.again && f.first == index && f.owner == app.trace.ticks[index].sides[side].slot do return true
	}
	return false
}

shots_draw :: proc(app: ^App, side: int, pane: rl.Rectangle) {
	w := &app.worlds
	for &f in w.shots[side] {
		if f.first > app.index do break
		if f.last + SHOWN_AFTER < app.index do continue
		color := team_color(w.games[side].world.soldiers[f.owner].team)
		over := f.ended && f.last <= app.index
		if over do color.a = u8(230 - 200 * (app.index - f.last) / SHOWN_AFTER)
		upto := min(app.index - f.first + 2, len(f.points)) // the muzzle, and a point a tick
		if f.at_once do upto = len(f.points)
		for i in 1 ..< upto {
			a, b := to_pane(w, pane, f.points[i - 1]), to_pane(w, pane, f.points[i])
			if f.at_once do dashed(a, b, color)
			else do rl.DrawLineEx(a, b, 2, color)
		}
		head := to_pane(w, pane, f.points[upto - 1])
		if !over do rl.DrawCircleV(head, 4, color)
		else do rl.DrawCircleLinesV(head, 4, color)
		label := fmt.tprintf("#%d again" if f.again else "#%d", f.number)
		text(app, label, head + {-8, 7}, 17 if f.again else 15, BAD if f.again else color)
	}
	for &b in app.trace.blows {
		age := app.index - (int(b.tick) - 1)
		if b.side != side || age < 0 || age > SHOWN_AFTER do continue
		color := rl.Color{255, 255, 255, u8(255 - 220 * age / SHOWN_AFTER)}
		at := to_pane(w, pane, b.pos)
		rl.DrawLineEx(at - 7, at + 7, 3, color)
		rl.DrawLineEx(at + {-7, 7}, at + {7, -7}, 3, color)
		label := fmt.tprintf("%s %.0f", "wound" if side == 0 else "hit", b.amount)
		text(app, label, at + {-text_width(app, label, 17) / 2, 12 + f32(age)}, 17, color)
	}
}

dashed :: proc(a, b: [2]f32, color: rl.Color, thick := f32(2)) {
	dash := 4.5 * thick
	along := b - a
	length := utils.length(utils.Vec2(along))
	if length < 1 do return
	step := along / length
	for at := f32(0); at < length; at += 2 * dash do rl.DrawLineEx(a + step * at, a + step * min(at + dash, length), thick, color)
}
