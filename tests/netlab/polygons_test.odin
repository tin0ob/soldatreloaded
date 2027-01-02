package netlab_test

import "core:math"
import "core:testing"

import "../../core/game"
import res "../../core/resources"
import "../../core/utils"

// What a map's polygons, and the joints between them, do to what touches them: strips as those of
// strips_test.odin are, but of the maps and not of the line, so John is alone and without lag.
// A map's ground is triangles laid side by side, and what is in one is pushed out by the nearest
// of its edges, be that the ground's surface or a joint with the next triangle, inside the ground.
//
//   scripts/netcode-strips.sh polygons_01_grenade_in_the_floor
//
// They play on the maps as they ship, and hold only to the scene playing out: what is wrong is in
// the measures. Each goes the same from a start a unit or so to either side.

// John alone at `at` on `map_name`, and the strip of it, its view `width` units about `middle`.
@(private = "file")
alone :: proc(t: ^testing.T, map_name: string, at: utils.Vec2, title, about: string, middle: utils.Vec2, width: f32, loc := #caller_location) -> (lab: ^Lab, john: ^Lab_Client, s: Strip, ok: bool) {
	lab = lab_open(t, map_name = map_name, loc = loc)
	john, ok = lab_solo(lab, at)
	s = strip_open(lab, title, about, loc)
	strip_row(&s, 1, "The screen of John")
	strip_show(&s, .polygons)
	strip_view(&s, middle, width)
	if lab_expect(lab, ok, "John is in") do strip_begin(&s)
	return
}

@(private = "file")
done :: proc(lab: ^Lab, s: ^Strip) {
	strip_close(s)
	lab_close(lab)
}

// The polygon that stops a grenade at `p`, if any does.
@(private = "file")
polygon_at :: proc(polymap: ^res.Poly_Map, p: utils.Vec2) -> (index: int, inside: bool) {
	for i in res.polygons_near(polymap, p) {
		polygon := &polymap.polygons[i]
		#partial switch polygon.type {
		case .Only_Player, .Doesnt, .Only_Flaggers, .Not_Flaggers, .Background, .Background_Transition: continue
		}
		if res.bullet_collides(polygon.type, .Alpha) && res.point_in_polygon_edges(p, polygon) do return int(i), true
	}
	return
}

// How far inside the ground `p` is: to the nearest place that no polygon covers.
@(private = "file")
depth_at :: proc(polymap: ^res.Poly_Map, p: utils.Vec2) -> f32 {
	MOST :: 60
	if _, inside := polygon_at(polymap, p); !inside do return 0
	for away in 1 ..= MOST do for step in 0 ..< 32 {
		angle := f32(step) * math.TAU / 32
		if _, inside := polygon_at(polymap, p + {math.cos(angle), math.sin(angle)} * f32(away)); !inside do return f32(away)
	}
	return MOST
}

// ---------------------------------------------------------------------------------
// Grenades that go in between two polygons and stay

// John throws a grenade toward `toward` from where John stands, and it is followed until it goes off.
// The throw gets a frame of its own unless it is out of the view, as it is close up.
@(private = "file")
grenade :: proc(t: ^testing.T, map_name: string, at, toward: utils.Vec2, title, about: string, middle: utils.Vec2, width: f32, throw_seen := true, loc := #caller_location) {
	IN :: 2            // units: deeper than a grenade goes as it bounces or lies
	FRAMES :: [?]int{30, 90} // ticks after it is first in the ground
	lab, john, s, ok := alone(t, map_name, at, title, about, middle, width, loc)
	defer done(lab, &s)
	if !ok do return
	strip_show(&s, .speed)
	polymap := &lab.sv.game.polymap

	thrown, entered, flew, inside, crossed, last := 0, 0, 0, 0, 0, -1
	deepest: f32
	for tick in 1 ..= 260 {
		john.aim = at + toward
		john.buttons = {.Throw} if tick <= 24 else {}
		strip_tick(&s)
		frag: ^game.Bullet
		for &b in client_game(john).world.bullets do if b.active && b.style == .Frag_Grenade do frag = &b
		if frag == nil {
			if thrown > 0 do break
			continue
		}
		if thrown == 0 {
			thrown = tick
			if throw_seen do strip_key(&s, "John throws a grenade")
		}
		flew += 1
		depth := depth_at(polymap, frag.pos)
		deepest = max(deepest, depth)
		if depth > IN do inside += 1
		if polygon, covered := polygon_at(polymap, frag.pos); covered {
			if last >= 0 && polygon != last do crossed += 1
			last = polygon
		}
		say := false
		if entered == 0 && depth > IN {
			entered = tick
			strip_key(&s, "The grenade is in the ground")
			say = true
		}
		for after in FRAMES do if entered > 0 && tick == entered + after {
			strip_key(&s, "%d ms later", strip_ms(after))
			say = true
		}
		if say do strip_cell(&s, 1, .bad if depth > IN else .good, "It is %.0f units inside the ground", depth)
	}
	_, went := strip_blast(&s, 1)
	if went do strip_key(&s, "It goes off")
	lab_expect(lab, went, "the grenade is thrown and goes off")
	strip_found(&s, .bad if inside > flew / 10 else .good, "The grenade is inside the ground for %d ms of the %d ms it flies, at most %.0f units deep", strip_ms(inside), strip_ms(flew), deepest)
	strip_found(&s, .bad if crossed > 4 else .good, "It goes from one polygon into another %d times", crossed)
}

@(private = "file")
client_game :: proc(c: ^Lab_Client) -> ^game.Game {return c.world}

@(test)
polygons_01_grenade_in_the_floor :: proc(t: ^testing.T) {
	grenade(t, "Arena", {259, -159}, {-150, 0}, "A grenade that lands on the floor", "John throws a grenade to the left on Arena, and it comes down on ground made of polygons side by side.", {142, -142}, 80, throw_seen = false)
}

@(test)
polygons_02_grenade_up_a_joint :: proc(t: ^testing.T) {
	grenade(t, "ctf_Guardian", {346, 422}, {-130, -75}, "A grenade thrown at the corner of two polygons", "John throws a grenade up and to the left on ctf_Guardian, at a rock whose lowest corner is where two polygons meet.", {315, 368}, 250)
}

// ---------------------------------------------------------------------------------
// A player held in place

// John stands at `at`, and tries one key after another, each as long.
@(private = "file")
held :: proc(t: ^testing.T, map_name: string, at: utils.Vec2, title, about: string, middle: utils.Vec2, width: f32, loc := #caller_location) {
	TRY :: 20 // ticks
	LEAST :: f32(6) // units: no further in that time is held. A run from standing gets 12 to 16
	lab, john, s, ok := alone(t, map_name, at, title, about, middle, width, loc)
	defer done(lab, &s)
	if !ok do return
	strip_show(&s, .path)
	strip_tick(&s)
	strip_key(&s, "John stands")
	Try :: struct {name: string, button: game.Button}
	for try in ([?]Try{{"left", .Left}, {"right", .Right}, {"jets", .Jet}, {"jump", .Jump}}) {
		from := client_me(john).body.pos
		far: f32
		for _ in 0 ..< TRY {
			john.buttons = {try.button}
			john.aim = client_me(john).body.pos + {-100 if try.button == .Left else 100, 0}
			strip_tick(&s)
			far = max(far, utils.length(client_me(john).body.pos - from))
		}
		strip_key(&s, "John has pressed %s for %d ms", try.name, strip_ms(TRY))
		strip_cell(&s, 1, .bad if far < LEAST else .good, "John got %.0f units away", far)
		strip_found(&s, .bad if far < LEAST else .good, "%d ms of %s take John %.0f units", strip_ms(TRY), try.name, far)
	}
}

@(test)
polygons_03_player_held_on_a_joint :: proc(t: ^testing.T) {
	held(t, "ctf_Spark", {-384.6, 192.5}, "Standing where two polygons meet", "John stands on ctf_Spark right where two polygons of the ground meet, and tries one key after another, as long each.", {-375, 168}, 150)
}

@(test)
polygons_04_player_held_on_level_ground :: proc(t: ^testing.T) {
	held(t, "Rok", {-143.5, -378.7}, "Standing on a joint in nearly level ground", "John stands on top of a hill on Rok where two polygons of the ground meet, and tries one key after another, as long each.", {-135, -408}, 200)
}

// John jets `way` from `at` into a wall, until John hangs there, and then tries one thing after
// another, a second each.
@(private = "file")
hang :: proc(t: ^testing.T, map_name: string, at: utils.Vec2, way: game.Button, title, about: string, middle: utils.Vec2, width: f32, loc := #caller_location) {
	SECOND :: game.TICK_RATE
	LEAST :: f32(15) // units: less in a second, in the air, is held. A free fall is about a hundred
	lab, john, s, ok := alone(t, map_name, at, title, about, middle, width, loc)
	defer done(lab, &s)
	if !ok do return
	strip_show(&s, .path)
	side: f32 = 1 if way == .Right else -1

	// into it, until John has hardly moved for 25 ticks with the keys down
	anchor := client_me(john).body.pos
	still, stopped := 0, 0
	for tick in 1 ..= 240 {
		john.buttons = {way, .Jet}
		john.aim = client_me(john).body.pos + {100 * side, 0}
		strip_tick(&s)
		pos := client_me(john).body.pos
		if tick == 1 do strip_key(&s, "John sets off")
		if utils.length(pos - anchor) > 2 do anchor, still = pos, 0
		else do still += 1
		if still < 25 do continue
		stopped = tick
		break
	}
	if !lab_expect(lab, stopped > 0, "John is stopped") do return
	strip_key(&s, "John, %v and jets still pressed, has not moved for %d ms", way, strip_ms(still))

	away: game.Button = .Left if way == .Right else .Right
	Try :: struct {name: string, buttons: game.Buttons}
	for try in ([?]Try{{"no keys", {}}, {"jump", {.Jump}}, {"right" if away == .Right else "left", {away}}}) {
		from := client_me(john).body.pos
		john.buttons = try.buttons
		footed := 0
		for _ in 0 ..< SECOND {
			strip_tick(&s)
			if client_me(john).body.on_ground do footed += 1
		}
		far := utils.length(client_me(john).body.pos - from)
		held := far < LEAST && footed == 0
		strip_key(&s, "After a second of %s", try.name)
		strip_cell(&s, 1, .bad if held else .good, "John has moved %.0f units", far)
		strip_found(&s, .bad if held else .good, "In a second of %s John moves %.0f units%s", try.name, far, ", in the air all of it" if footed == 0 else "")
	}
}

@(test)
polygons_05_player_hangs_on_a_wall :: proc(t: ^testing.T) {
	hang(t, "ctf_Razer", {-925, 157}, .Left, "Jetting into a wall", "John jets left into a leaning wall on ctf_Razer, until John stays in one place, then lets go and tries one thing after another, a second each.", {-955, 110}, 220)
}

// ---------------------------------------------------------------------------------
// A player thrown by a corner

// John does no more than run `way` from `at`: no jump, no jets, no blast near.
@(private = "file")
run_into :: proc(t: ^testing.T, map_name: string, at: utils.Vec2, way: game.Button, title, about: string, middle: utils.Vec2, width: f32, loc := #caller_location) {
	JOLT :: f32(2.5) // units a tick gained in one: a run gains a fraction of one
	AFTER :: 30
	lab, john, s, ok := alone(t, map_name, at, title, about, middle, width, loc)
	defer done(lab, &s)
	if !ok do return
	strip_show(&s, .path)
	side: f32 = 1 if way == .Right else -1
	fastest, gained: f32 // of the run up to then, and in the one tick
	jolt: utils.Vec2
	thrown, farthest := 0, f32(0)
	from: utils.Vec2
	for tick in 1 ..= 240 {
		john.buttons = {way}
		john.aim = client_me(john).body.pos + {100 * side, 0}
		was := client_me(john).body
		strip_tick(&s)
		if tick == 1 do strip_key(&s, "John starts to run")
		is := client_me(john).body
		gain := utils.length(is.velocity) - utils.length(was.velocity)
		if thrown == 0 {
			if gain > JOLT && was.next_push == {} {
				thrown, gained, jolt, from = tick, gain, is.velocity, was.pos
				strip_key_at(&s, int(lab.net.now) - 1, "The tick before John's speed jumps")
				strip_key(&s, "John's speed goes from %.1f to %.1f in one tick", utils.length(was.velocity), utils.length(is.velocity))
			} else do fastest = max(fastest, utils.length(is.velocity))
			continue
		}
		farthest = max(farthest, utils.length(is.pos - from))
		if (tick - thrown) % (AFTER / 2) == 0 do strip_key(&s, "%d ms later", strip_ms(tick - thrown))
		if tick >= thrown + AFTER do break
	}
	if thrown == 0 do strip_key(&s, "John has run for %d ms", strip_ms(240))
	lab_expect(lab, !client_me(john).vitals.dead, "John lives")
	if thrown == 0 {
		strip_found(&s, .good, "John's speed never jumps")
		return
	}
	strip_found(&s, .bad, "With only %v pressed, John is thrown %s%s at %.1f units a tick, %.1f more than the tick before", way, "up" if jolt.y < 0 else "down", " and back" if jolt.x * side < -1 else "", utils.length(jolt), gained)
	strip_found(&s, .bad if farthest > 15 else .good, "It takes John %.0f units away within %d ms", farthest, strip_ms(AFTER))
}

@(test)
polygons_06_thrown_back_by_a_wall :: proc(t: ^testing.T) {
	run_into(t, "ctf_redshep", {588, -144}, .Right, "Running up to a wall of several polygons", "John runs to the right on ctf_redshep, on level ground, to where it meets a wall.", {620, -180}, 190)
}

@(test)
polygons_07_thrown_up_by_a_corner :: proc(t: ^testing.T) {
	run_into(t, "Jungle", {369, -273}, .Left, "Running up to where many polygons meet", "John runs to the left up a slope on Jungle, to a wall where several polygons' corners come together.", {300, -345}, 310)
}
