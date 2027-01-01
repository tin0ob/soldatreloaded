package neural

import sa "core:container/small_array"
import "core:math/linalg"

import "../game"
import "../utils"

// Looking before leaping. With no enemy in sight, a bot on its way to a flag, or home with
// one, tries out its next second or so in its head, a few ways, and sets off on the best.
// The network's own running can't be told what a slope will do to a jump; this finds out.
//
// What is tried is its own body alone against the map, in a world of its own (`dream`): it
// knows nothing here of anyone else, and the game's world is only read. The first way tried
// is the best of the last thought, the second a small network's that learned by racing, and
// the rest are the best so far with a stretch of it changed.

LOOK_THINKS :: 14 // how far ahead

Look :: struct {
	racer:   Net,
	tries:   int, // ways tried a thought
	dodges:  bool, // it steps out of the way of shots too
	dream:   ^game.Game,
	plans:   [game.MAX_PLAYERS][LOOK_THINKS]Choice,
	planned: [game.MAX_PLAYERS]u32, // the tick each was made
}

look_make :: proc(racer: Net, tries: int) -> ^Look {
	l := new(Look)
	l.racer, l.tries = racer, tries
	l.dream = new(game.Game)
	return l
}

// The racer is the caller's.
look_destroy :: proc(l: ^Look) {
	free(l.dream)
	free(l)
}

// The choice the network made, its legs' part changed for the best way found; as it was
// where there is no call for one. After `sense`, before `choose`.
look_ahead :: proc(l: ^Look, c: ^Chart, g: ^game.Game, mind: ^Mind, me: game.Soldier_Id, choice: Choice, rng: ^game.Rng) -> Choice {
	if l.dodges do if better, dodged := dodge(l, c, g, mind, me, choice); dodged do return better
	target, homing, called := look_target(g, mind, me)
	if !called do return choice
	way := way_to(c, target)
	from := way_cost(c, way, g.world.soldiers[me].body.pos)
	if from >= FAR || from < 60 do return choice

	d := dream_of(l, g)
	start := mind^
	start.race, start.homing = target, homing

	plan := &l.plans[me]
	if g.world.tick - l.planned[me] != THINK_TICKS do for &p in plan do p = any_choice(rng)
	else {
		copy(plan[:], plan[1:])
		plan[LOOK_THINKS - 1] = any_choice(rng)
	}
	l.planned[me] = g.world.tick

	best := FAR
	senses: [SENSES]f32
	for n in 0 ..< l.tries {
		way_tried := plan^
		if n > 1 do change(&way_tried, n, rng)
		d.world.tick = g.world.tick
		d.world.rng = g.world.rng
		d.world.soldiers[me] = g.world.soldiers[me]
		m := start
		if value := try(l, c, d, &m, me, way, &way_tried, n == 1, senses[:], rng); value < best do best, plan^ = value, way_tried
	}
	d.world.soldiers[me].active = false
	if best >= FAR do return choice
	better := choice
	better[.Move], better[.Leap], better[.Jet] = plan[0][.Move], plan[0][.Leap], plan[0][.Jet]
	if mind.minded[0] == nil do better[.Aim] = plan[0][.Aim] // else it watches for whom it remembers
	return better
}

// Where it is off to, when that is plain and nobody is in sight: their flag, or home with
// it and its own there.
@(private = "file")
look_target :: proc(g: ^game.Game, mind: ^Mind, me: game.Soldier_Id) -> (target: utils.Vec2, homing, called: bool) {
	s := &g.world.soldiers[me]
	if s.vitals.dead || mind.winding != 0 do return
	if foe, any := mind.minded[0].?; any && mind.seen[foe].tick == g.world.tick do return
	if race, racing := mind.race.?; racing do return race, mind.homing, true
	ours, theirs := flag_of(&g.world, s.team), flag_of(&g.world, foe_of(s.team))
	if ours == nil || theirs == nil || !ours.in_base do return
	if theirs.holder == me do return flag_home(g.world.polymap, s.team), true, true
	if theirs.holder != nil do return
	return theirs.points[0], false, true
}

@(private = "file")
any_choice :: proc(rng: ^game.Rng) -> (choice: Choice) {
	choice = NO_CHOICE
	choice[.Move] = 2 if game.rng_below(rng, 5) != 0 else i32(game.rng_below(rng, 3))
	leaps := [10]i32{0, 0, 0, 0, 1, 1, 1, 1, 2, 3}
	choice[.Leap] = leaps[game.rng_below(rng, 10)]
	choice[.Jet] = 1 if game.rng_below(rng, 5) < 2 else 0
	choice[.Aim] = BEHIND if game.rng_below(rng, 4) == 0 else 0
	return
}

@(private = "file")
BEHIND :: len(AIM_OFFSETS) - 1

// A stretch of the way otherwise: one of the keys, or all.
@(private = "file")
change :: proc(way: ^[LOOK_THINKS]Choice, n: int, rng: ^game.Rng) {
	first := game.rng_below(rng, 6) if n % 2 == 0 else 0
	long := 1 + game.rng_below(rng, 4)
	other := any_choice(rng)
	which := game.rng_below(rng, 4)
	for k in first ..< first + long {
		if which == 0 || which == 3 do way[k][.Leap] = other[.Leap]
		if which == 1 || which == 3 do way[k][.Jet] = other[.Jet]
		if which == 2 || which == 3 do way[k][.Aim] = other[.Aim]
		if which == 3 do way[k][.Move] = other[.Move]
	}
}

// What a way costs from where it ends, less what it leaves the bot with: its speed and its
// fuel, at what those were measured to bring. FAR if it is the death of it.
@(private = "file")
try :: proc(l: ^Look, c: ^Chart, d: ^game.Game, m: ^Mind, me: game.Soldier_Id, way: ^Way, tried: ^[LOOK_THINKS]Choice, racing: bool, senses: []f32, rng: ^game.Rng) -> f32 {
	s := &d.world.soldiers[me]
	for k in 0 ..< LOOK_THINKS {
		if racing {
			sense(m, c, d, me, senses)
			logits: [CHOICES]f32
			net_think(&l.racer, senses, &logits)
			tried[k] = net_draw(&logits, rng)
			tried[k][.Fire], tried[k][.Throw], tried[k][.Hands] = 0, 0, 0
		} else {
			m.minded = {}
			_, _, far := way_ahead(c, way, s.body.pos, 4, 14)
			m.onward = s.body.pos + utils.normalize(far - s.body.pos) * 200 if far != s.body.pos else {s.body.pos.x + 200 * f32(s.body.direction), s.body.pos.y - 8}
		}
		choose(m, d, me, tried[k])
		for _ in 0 ..< THINK_TICKS {
			sa.clear(&d.output.events)
			sa.clear(&d.output.rulings)
			game.soldier_update(&d.world, &d.resources, me, command(m, d, me), nil, &d.output)
			d.world.tick += 1
			for event in sa.slice(&d.output.events) do if hit, any := event.(game.Hit); any && hit.target == me {
				s.vitals.health -= hit.amount
				if s.vitals.health < 1 do return FAR
			}
		}
		if way_cost(c, way, s.body.pos) < 40 do return -1000 + f32(k) * 20 // there
	}
	fuel := f32(s.body.jet_fuel)
	value := way_cost(c, way, s.body.pos) - 2 * min(fuel, 100) - 0.16 * max(fuel - 100, 0)
	if _, _, far := way_ahead(c, way, s.body.pos, 4, 14); far != s.body.pos {
		value -= 45 * linalg.dot(s.body.velocity, utils.normalize(far - s.body.pos)) - 12 * s.body.velocity.y
	}
	return value
}

// The world as it stands, with nobody in it.
@(private = "file")
dream_of :: proc(l: ^Look, g: ^game.Game) -> ^game.Game {
	d := l.dream
	d.resources = g.resources
	d.world.polymap, d.world.gravity, d.world.rules = g.world.polymap, g.world.gravity, g.world.rules
	d.world.motion_scale, d.world.jump_scale, d.world.side_jump_scale = g.world.motion_scale, g.world.jump_scale, g.world.side_jump_scale
	d.world.rules.frozen = false
	return d
}

DODGE_THINKS :: 6
DODGED_SHOTS :: 6

// With shots in the air that would hit it as it means to go on: another move of the legs
// that has fewer do so, if there is one. It goes by the shots it can see, and no sooner
// than its hands are.
@(private = "file")
dodge :: proc(l: ^Look, c: ^Chart, g: ^game.Game, mind: ^Mind, me: game.Soldier_Id, choice: Choice) -> (better: Choice, dodged: bool) {
	s := &g.world.soldiers[me]
	if s.vitals.dead do return
	shots: sa.Small_Array(DODGED_SHOTS, game.Bullet)
	for &b in g.world.bullets {
		if !b.active || b.owner == me || b.style == .Frag_Grenade || (g.world.soldiers[b.owner].team == s.team && s.team != .None) do continue
		to := s.body.pos + {0, -8} - b.pos
		if abs(to.x) > SIGHT.x || abs(to.y) > SIGHT.y do continue
		speed2 := linalg.dot(b.velocity, b.velocity)
		if speed2 < 1 do continue
		when_ := linalg.dot(to, b.velocity) / speed2
		if when_ < 3 || when_ > DODGE_THINKS * THINK_TICKS do continue // too late for it, or time yet
		if utils.length(to - b.velocity * when_) > 90 do continue
		sa.push_back(&shots, b)
	}
	if sa.len(shots) == 0 do return
	d := dream_of(l, g)
	hurt := dodge_try(d, c, g, mind^, me, choice, shots)
	if hurt == 0 do return
	// the network's own aim and fire, the legs by turns otherwise; what is nearest to its
	// own is tried first, and only a better one is taken
	best := hurt
	better = choice
	for k in 0 ..< 24 {
		other := choice
		other[.Leap] = (choice[.Leap] + i32(k % 4)) % 4
		other[.Jet] = (choice[.Jet] + i32(k / 4 % 2)) % 2
		other[.Move] = (choice[.Move] + i32(k / 8)) % 3
		if value := dodge_try(d, c, g, mind^, me, other, shots); value < best do best, better = value, other
		if best == 0 do break
	}
	d.world.soldiers[me].active = false
	return better, best < hurt
}

// How many of the shots hit it, going on so; the map's own harm counts for more.
@(private = "file")
dodge_try :: proc(d: ^game.Game, c: ^Chart, g: ^game.Game, mind: Mind, me: game.Soldier_Id, choice: Choice, flying: sa.Small_Array(DODGED_SHOTS, game.Bullet)) -> (hits: int) {
	m, shots := mind, flying
	d.world.tick, d.world.rng = g.world.tick, g.world.rng
	d.world.soldiers[me] = g.world.soldiers[me]
	s := &d.world.soldiers[me]
	safe := choice
	safe[.Fire], safe[.Throw], safe[.Hands] = 0, 0, 0
	for _ in 0 ..< DODGE_THINKS {
		choose(&m, d, me, safe)
		for _ in 0 ..< THINK_TICKS {
			sa.clear(&d.output.events)
			sa.clear(&d.output.rulings)
			game.soldier_update(&d.world, &d.resources, me, command(&m, d, me), nil, &d.output)
			d.world.tick += 1
			for event in sa.slice(&d.output.events) do if hit, any := event.(game.Hit); any && hit.target == me && hit.amount > 0 do return hits + 10
			for i := 0; i < sa.len(shots); i += 1 {
				b := sa.get_ptr(&shots, i)
				from := b.pos
				game.bullet_fly(b, d.world.gravity)
				reach: f32 = 30 if b.style == .M79 || b.style == .LAW else 9
				if near_line(s.body.pos + {0, -8}, from, b.pos) > reach + 14 do continue
				tall: f32 = 14 if s.controls.stance == .Stand else 8 if s.controls.stance == .Crouch else 3
				if min(near_line(s.body.pos + {0, -tall}, from, b.pos), near_line(s.body.pos + {0, -tall / 2}, from, b.pos), near_line(s.body.pos, from, b.pos)) < reach {
					hits += 1
					sa.unordered_remove(&shots, i)
					i -= 1
				}
			}
		}
	}
	// falling towards something deadly
	x, y := cell_of(c, s.body.pos + s.body.velocity * 10)
	for k in y ..< min(y + 12, c.h) {
		if c.deadly[k * c.w + x] do return hits + 5
		if c.solid[k * c.w + x] do break
	}
	return
}

@(private = "file")
near_line :: proc(p, a, b: utils.Vec2) -> f32 {
	d := b - a
	t := clamp(linalg.dot(p - a, d) / max(linalg.dot(d, d), 0.001), 0, 1)
	return utils.length(p - a - d * t)
}
