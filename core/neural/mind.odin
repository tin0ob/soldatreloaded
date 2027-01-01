package neural

import "core:math"
import "core:math/linalg"

import "../game"
import res "../resources"
import "../utils"

// One bot's mind but for the network: what it senses, as numbers, and how what it chooses
// becomes keys and a cursor. The training (apps/botgym) and the game (core/bots) both go
// through here, so a bot plays as it learned to.
//
// It is held to what a player could know and do. It sees an enemy only in sight and
// within a screen's reach, and remembers where it last saw the rest. It decides every
// THINK_TICKS, and what it decides reaches the keys THINK_TICKS later still, so it acts
// on what was 80 to 170 ms ago.
//
// A bot of Bravo senses and acts mirrored, left for right, so what it learns on one side
// it knows on the other.

THINK_TICKS :: 5
SIGHT :: utils.Vec2{700, 480} // how far to the side, and up or down, a screen shows
ENEMIES :: 3 // the nearest it minds, of any number
FRIENDS :: 2
SHOTS :: 3
FEELERS :: 16
MEMORY_TICKS :: 600
TRAIL_TICKS :: 240 // its flag out of sight this long is taken to be where a thief takes it: their base
THROW_FAR, THROW_NEAR :: 36, 18 // the frames of winding up a grenade is let go of at

// What it chooses, a number each.
Head :: enum {
	Move,   // back, none, on: by the side
	Leap,   // none, jump, crouch, lie down: up again with any of the others
	Jet,
	Fire,
	Throw,  // none, a grenade far, or near: wound up and let go of without more choosing
	Aim,    // off the led shot, AIM_OFFSETS
	Target, // which of the enemies it minds
	Hands,  // none, reload, change
}
HEAD_SIZES :: [Head]int{.Move = 3, .Leap = 4, .Jet = 2, .Fire = 2, .Throw = 3, .Aim = 16, .Target = ENEMIES, .Hands = 3}
CHOICES :: 3 + 4 + 2 + 2 + 3 + 16 + ENEMIES + 3
AIM_OFFSETS := [16]f32{0, -0.015, 0.015, -0.03, 0.03, -0.06, 0.06, -0.12, 0.12, -0.25, 0.25, -0.5, 0.5, -1, 1, math.PI} // radians; the last behind it, as a backflip wants

Choice :: [Head]i32
NO_CHOICE :: Choice{.Move = 1, .Leap = 0, .Jet = 0, .Fire = 0, .Throw = 0, .Aim = 0, .Target = 0, .Hands = 0}

Memory :: struct {
	pos, velocity: utils.Vec2,
	tick:          u32,
	known:         bool,
	life:          u8,
}

Mind :: struct {
	seen:    [game.MAX_PLAYERS]Memory,
	minded:  [ENEMIES]Maybe(game.Soldier_Id), // the enemies as last sensed, in order
	led:     [ENEMIES]utils.Vec2, // where to aim at each, at the time of sensing
	carried: [ENEMIES]utils.Vec2, // and how that moves a tick
	lobbed:  [ENEMIES][2]utils.Vec2, // where to aim a grenade, far and near
	winding: i32,  // a throw being wound up: 1 far, 2 near
	wound:   i32,  // ticks it has been
	held:    i32,  // the grenades it began with
	onward:  utils.Vec2, // the way ahead, for the cursor with nobody to aim at
	flag_at: utils.Vec2, // where it takes its own flag to be
	flag_seen: u32, // the tick it last knew
	choice:  Choice, // the last it made
	keys:    game.Buttons, // in force now, and the cursor
	aim:     utils.Vec2,
	aim_velocity: utils.Vec2,
	aim_rides: bool, // the cursor goes with the soldier
	next_keys: game.Buttons, // from the next think
	next_aim, next_aim_velocity: utils.Vec2,
	next_aim_rides: bool,
	life:    u8,
	race:    Maybe(utils.Vec2), // in training alone: with no flags about, where to run to
	homing:  bool, // that as if with their flag, home
}

// The goals of capture the flag as this bot knows them.
Goal :: enum {
	Their_Flag, // to take
	Our_Flag,   // to bring home, or guard
	Our_Base,   // to bring theirs to
}

SENSES :: 14 + 6 + 2 * WEAPON_KINDS + 5 + FEELERS + 2 + len(Goal) * 6 + 7 + ENEMIES * 17 + FRIENDS * 8 + SHOTS * 5 + 2 * 5 + 2 * 3 + STRIDE + CHOICES
STRIDE :: 6 + 3 * ENEMIES
WEAPON_KINDS :: 16 // the hands, the ten and the five

@(private = "file")
Writer :: struct {
	out:  []f32,
	n:    int,
	side: f32,
}

@(private = "file")
put :: proc(w: ^Writer, values: ..f32) {
	for v in values {
		w.out[w.n] = clamp(v, -5, 5)
		w.n += 1
	}
}

@(private = "file")
put_at :: proc(w: ^Writer, v: utils.Vec2, scale: f32) {
	put(w, v.x * w.side / scale, v.y / scale)
}

@(private = "file")
put_one :: proc(w: ^Writer, index, count: int) {
	for i in 0 ..< count do put(w, 1 if i == index else 0)
}

side_of :: proc(team: res.Team) -> f32 {
	return -1 if team == .Bravo else 1
}

foe_of :: proc(team: res.Team) -> res.Team {
	return .Alpha if team == .Bravo else .Bravo
}

flag_of :: proc(world: ^game.World, team: res.Team) -> ^game.Thing {
	kind: game.Thing_Kind = .Bravo_Flag if team == .Bravo else .Alpha_Flag
	for &thing in world.things do if thing.kind == kind do return &thing
	return nil
}

flag_home :: proc(m: ^res.Poly_Map, team: res.Team) -> utils.Vec2 {
	kind: res.Spawn_Kind = .Bravo_Flag if team == .Bravo else .Alpha_Flag
	for s in m.spawnpoints do if s.active && s.kind == kind do return s.pos
	return {}
}

chest_of :: proc(s: ^game.Soldier) -> utils.Vec2 {
	return s.body.pos + {0, -8 if s.controls.stance == .Stand else -4 if s.controls.stance == .Crouch else 0}
}

sees :: proc(g: ^game.Game, from, to: ^game.Soldier) -> bool {
	d := to.body.pos - from.body.pos
	if abs(d.x) > SIGHT.x || abs(d.y) > SIGHT.y do return false
	eye := from.body.pos + {0, -14}
	for at in ([2]utils.Vec2{{0, -14}, {0, -3}}) {
		if _, blocked := res.ray_cast(g.world.polymap, eye, to.body.pos + at, 900); !blocked do return true
	}
	return false
}

// Where the goals are, as the bot knows it. False where the map has no flags.
goals_of :: proc(mind: ^Mind, g: ^game.Game, me: game.Soldier_Id) -> (at: [Goal]utils.Vec2, ok: bool) {
	team := g.world.soldiers[me].team
	if target, racing := mind.race.?; racing {
		at = {.Their_Flag = flag_home(g.world.polymap, foe_of(team)) if mind.homing else target, .Our_Flag = flag_home(g.world.polymap, team), .Our_Base = target if mind.homing else flag_home(g.world.polymap, team)}
		return at, true
	}
	ours, theirs := flag_of(&g.world, team), flag_of(&g.world, foe_of(team))
	if ours == nil || theirs == nil do return
	at[.Our_Base] = flag_home(g.world.polymap, team)
	at[.Their_Flag] = theirs.points[0]
	at[.Our_Flag] = mind.flag_at
	return at, true
}

// What the bot in slot `me` senses, into `out` (SENSES long); and its memory brought up.
sense :: proc(mind: ^Mind, c: ^Chart, g: ^game.Game, me: game.Soldier_Id, out: []f32) {
	world := &g.world
	s := &world.soldiers[me]
	if s.vitals.life != mind.life { // a new life: what it held is let go of
		mind.life = s.vitals.life
		mind.keys, mind.next_keys = {}, {}
		mind.winding = 0
		mind.choice = NO_CHOICE
		mind.aim, mind.next_aim = {s.body.pos.x + 50 * f32(s.body.direction), s.body.pos.y}, {s.body.pos.x + 50 * f32(s.body.direction), s.body.pos.y}
	}
	w := Writer{out = out, side = side_of(s.team)}
	body := &s.body
	arsenal := &s.arsenal
	alive := !s.vitals.dead
	stats := &g.resources.weapons[arsenal.primary.weapon].stats
	animation := s.pose.body.id

	// itself
	put(&w, 1 if alive else 0, f32(s.vitals.respawn_counter) / 300 if !alive else 0)
	put(&w, s.vitals.health / game.DEFAULT_HEALTH, f32(body.jet_fuel) / f32(game.jet_cap(world)), f32(game.jet_cap(world)) / 200)
	put_at(&w, body.velocity, 5)
	put(&w, 1 if body.on_ground else 0, f32(body.direction) * w.side, f32(max(s.vitals.cease_fire, 0)) / 90, f32(arsenal.grenades) / 2, f32(s.aim.hit_spray) / 50)
	put(&w, 1 if s.controls.stance == .Crouch else 0, 1 if s.controls.stance == .Prone else 0)
	put(&w, 1 if animation == .Throw else 0, 1 if animation == .Roll || animation == .Roll_Back else 0, 1 if s.pose.legs.id == .Roll || s.pose.legs.id == .Roll_Back else 0)
	put(&w, 1 if animation == .Change else 0, 1 if animation == .Clip_In || animation == .Clip_Out || animation == .Reload else 0, 1 if s.pose.legs.id == .Jump || s.pose.legs.id == .Jump_Side else 0)
	put_one(&w, weapon_kind(arsenal.primary.weapon), WEAPON_KINDS)
	put_one(&w, weapon_kind(arsenal.secondary.weapon), WEAPON_KINDS)
	put(&w, f32(arsenal.primary.ammo) / f32(max(stats.ammo, 1)), f32(arsenal.primary.fire_count) / 60, f32(arsenal.primary.reload_count) / 200 if arsenal.primary.ammo == 0 else 0)
	put(&w, stats.speed / 30, f32(arsenal.primary.startup_count) / 25)

	// the map about it
	middle := body.pos + {0, -8}
	for i in 0 ..< FEELERS {
		angle := f32(i) / FEELERS * math.TAU
		dir := utils.Vec2{math.cos(angle) * w.side, math.sin(angle)}
		put(&w, feel(c, middle, dir) / RAY_LENGTH)
	}
	x, y := cell_of(c, body.pos)
	put(&w, c.height[y * c.w + x] / 300, c.clearance[y * c.w + x] / 100)

	// who can be seen, and who is remembered
	Minded :: struct {
		id:       game.Soldier_Id,
		visible:  bool,
		distance: f32,
	}
	foes: [ENEMIES]Minded
	friends: [FRIENDS]Minded
	foe_count, friend_count := 0, 0
	insert :: proc(list: []Minded, count: ^int, it: Minded) {
		at := count^
		for at > 0 && list[at - 1].distance > it.distance do at -= 1
		if at >= len(list) do return
		count^ = min(count^ + 1, len(list))
		for k := count^ - 1; k > at; k -= 1 do list[k] = list[k - 1]
		list[at] = it
	}
	ours, theirs := flag_of(world, s.team), flag_of(world, foe_of(s.team))
	for &o, i in world.soldiers {
		id := game.Soldier_Id(i)
		if !o.active || o.team == .Spectator || id == me do continue
		if o.team == s.team && s.team != .None {
			if !o.vitals.dead do insert(friends[:], &friend_count, {id, true, utils.length(o.body.pos - body.pos)})
			continue
		}
		memory := &mind.seen[i]
		if o.vitals.dead || o.vitals.life != memory.life {
			memory^ = {life = o.vitals.life}
			if o.vitals.dead do continue
		}
		visible := alive && sees(g, s, &o)
		if visible do memory^ = {o.body.pos, o.body.velocity, world.tick, true, o.vitals.life}
		if !memory.known || world.tick - memory.tick > MEMORY_TICKS do continue
		distance := utils.length(memory.pos - body.pos)
		insert(foes[:], &foe_count, {id, visible, distance if visible else distance + 1000 + f32(world.tick - memory.tick) * 3})
	}
	// its own flag: at home, or where it lies or goes if that is in sight; or, long out of
	// sight, where it will have been taken
	if ours != nil {
		known := ours.in_base
		if holder, held := ours.holder.?; held do known = mind.seen[holder].known && mind.seen[holder].tick == world.tick
		else if !known {
			d := ours.points[0] - body.pos
			known = abs(d.x) < SIGHT.x && abs(d.y) < SIGHT.y
		}
		if known do mind.flag_at, mind.flag_seen = ours.points[0], world.tick
		else if world.tick - mind.flag_seen > TRAIL_TICKS do mind.flag_at = flag_home(world.polymap, foe_of(s.team))
	}

	// the goals, and the way to each
	mind.onward = {body.pos.x + 200 * f32(body.direction), body.pos.y - 8}
	carrying := false
	if at, flags := goals_of(mind, g, me); flags {
		racing := mind.race != nil
		carrying = mind.homing if racing else theirs.holder == me
		for goal in Goal {
			way := way_to(c, at[goal])
			cost, near, far := way_ahead(c, way, body.pos, 4, 14)
			put(&w, min(cost / 2000, 3))
			put_at(&w, near - body.pos, 64)
			put_at(&w, far - body.pos, 224)
			put(&w, 1 if utils.length(at[goal] - body.pos) < 100 else 0)
			if goal == (.Our_Base if carrying else .Their_Flag) && far != body.pos do mind.onward = body.pos + utils.normalize(far - body.pos) * 200
		}
		if racing do put(&w, 1, 1 if carrying else 0, 0, 0, 1, 0, 0)
		else do put(&w, 1, 1 if carrying else 0, 1 if theirs.holder != nil && !carrying else 0, 1 if theirs.holder == nil && !theirs.in_base else 0)
		if !racing do put(&w, 1 if ours.in_base else 0, 1 if ours.holder != nil else 0, 1 if ours.holder == nil && !ours.in_base else 0)
	} else do for _ in 0 ..< len(Goal) * 6 + 7 do put(&w, 0)

	muzzle := body.pos + {0, -11}
	frag := &g.resources.weapons[.Frag_Grenade].stats
	mind.minded = {}
	for k in 0 ..< ENEMIES {
		if k >= foe_count {
			for _ in 0 ..< 17 do put(&w, 0)
			continue
		}
		f := foes[k]
		o := &world.soldiers[f.id]
		memory := &mind.seen[f.id]
		ago := f32(world.tick - memory.tick)
		mind.minded[k] = f.id
		chest := memory.pos + (chest_of(o) - o.body.pos if f.visible else utils.Vec2{0, -8})
		goes := memory.velocity if f.visible else {}
		mind.led[k] = lead(world, stats.speed, stats.inherited_velocity, muzzle, body.velocity, chest, goes)
		mind.lobbed[k] = {lead(world, THROW_FAR / frag.speed, frag.inherited_velocity, muzzle, body.velocity, chest, goes), lead(world, 0.65 * THROW_NEAR / frag.speed, frag.inherited_velocity, muzzle, body.velocity, chest, goes)}
		mind.carried[k] = memory.velocity if f.visible else {}
		d := memory.pos - body.pos
		distance := max(utils.length(d), 1)
		theirs_stats := &g.resources.weapons[o.arsenal.primary.weapon].stats
		put(&w, 1, 1 if f.visible else 0, ago / MEMORY_TICKS)
		put_at(&w, d, 400)
		put_at(&w, d / distance, 1)
		put(&w, min(distance / 400, 3))
		put_at(&w, memory.velocity, 5)
		if !f.visible {
			for _ in 0 ..< 7 do put(&w, 0)
			continue
		}
		style := g.resources.weapons[o.arsenal.primary.weapon].bullet_style
		put(&w, f32(o.body.direction) * w.side, 1 if style == .Punch || style == .Knife else 0, 1 if style == .M79 || style == .LAW else 0)
		put(&w, theirs_stats.speed / 30, 1 if theirs != nil && ours != nil && ours.holder == f.id else 0)
		put(&w, 1 if o.vitals.cease_fire > 0 else 0, 1 if o.pose.body.id == .Throw else 0)
	}
	for k in 0 ..< FRIENDS {
		if k >= friend_count {
			for _ in 0 ..< 8 do put(&w, 0)
			continue
		}
		o := &world.soldiers[friends[k].id]
		put(&w, 1)
		put_at(&w, o.body.pos - body.pos, 600)
		put_at(&w, o.body.velocity, 5)
		put(&w, o.vitals.health / game.DEFAULT_HEALTH, 1 if theirs != nil && theirs.holder == friends[k].id else 0, 1 if friends[k].distance < 60 else 0)
	}

	// what is flying at it, soonest first, and the grenades about
	Danger :: struct {
		id:   int,
		when_: f32,
	}
	shots: [SHOTS]Danger
	grenades: [2]Danger
	for &d in shots do d.id = -1
	for &d in grenades do d.id = -1
	note :: proc(list: []Danger, it: Danger) {
		for k in 0 ..< len(list) do if list[k].id < 0 || list[k].when_ > it.when_ {
			for j := len(list) - 1; j > k; j -= 1 do list[j] = list[j - 1]
			list[k] = it
			return
		}
	}
	for &b, i in world.bullets {
		if !b.active do continue
		to := middle - b.pos
		if b.style == .Frag_Grenade {
			if b.owner == me || abs(to.x) < 300 && abs(to.y) < 300 do note(grenades[:], {i, utils.length(to)})
			continue
		}
		if b.owner == me || (world.soldiers[b.owner].team == s.team && s.team != .None) || abs(to.x) > SIGHT.x || abs(to.y) > SIGHT.y do continue
		speed2 := linalg.dot(b.velocity, b.velocity)
		if speed2 < 1 do continue
		when_ := linalg.dot(to, b.velocity) / speed2
		if when_ < 0 || when_ > 60 do continue
		if utils.length(to - b.velocity * when_) > 90 do continue
		note(shots[:], {i, when_})
	}
	for d in shots {
		if d.id < 0 {
			put(&w, 0, 0, 0, 0, 0)
			continue
		}
		b := &world.bullets[d.id]
		miss := b.pos + b.velocity * d.when_ - middle
		put(&w, 1, d.when_ / 30)
		put_at(&w, miss, 40)
		put(&w, 1 if b.style == .M79 || b.style == .LAW else 0)
	}
	for d in grenades {
		if d.id < 0 {
			put(&w, 0, 0, 0, 0, 0)
			continue
		}
		b := &world.bullets[d.id]
		put(&w, 1, f32(b.timeout) / game.GRENADE_TIMEOUT if b.owner == me else 0.5)
		put_at(&w, b.pos - middle, 150)
		put(&w, 1 if b.owner == me || (world.soldiers[b.owner].team == s.team && s.team != .None) else 0)
	}
	// the nearest kits it could use
	for kind in ([2]game.Thing_Kind{.Medical_Kit, .Grenade_Kit}) {
		best := FAR
		at: utils.Vec2
		for &thing in world.things do if thing.kind == kind {
			d := thing.points[0] - body.pos
			if abs(d.x) < SIGHT.x && abs(d.y) < SIGHT.y && utils.length(d) < best do best, at = utils.length(d), d
		}
		put(&w, 1 if best < FAR else 0)
		put_at(&w, at, 300)
	}
	// where it is in its stride, to time the next move by
	legs := s.pose.legs
	put(&w, f32(legs.frame) / 30, f32(s.pose.body.frame) / 30, 1 if legs.id == .Get_Up else 0, 1 if body.on_ground_permanent else 0)
	put(&w, 1 if legs.id == .Fall else 0, 1 if legs.id == .Run || legs.id == .Run_Back else 0)
	// where each enemy in sight points its gun: at the bot, or how far to which side; and
	// whether it can fire
	for k in 0 ..< ENEMIES {
		id, minded := mind.minded[k].?
		if !minded || !foes[k].visible {
			put(&w, 0, 0, 0)
			continue
		}
		o := &world.soldiers[id]
		aims := utils.normalize(o.controls.aim - o.body.pos)
		to := utils.normalize(body.pos - o.body.pos)
		put(&w, linalg.dot(aims, to), (aims.x * to.y - aims.y * to.x) * w.side * 3, 1 if o.arsenal.primary.ammo == 0 || o.pose.body.id == .Change else 0)
	}
	sizes := HEAD_SIZES
	for head in Head do put_one(&w, int(mind.choice[head]), sizes[head])
	assert(w.n == SENSES)
}

// The game's weapons as the sixteen a loadout has.
weapon_kind :: proc(weapon: res.Weapon) -> int {
	switch {
	case weapon >= .Desert_Eagles && weapon <= .Minigun: return 1 + int(weapon) - int(res.Weapon.Desert_Eagles)
	case weapon >= .USSOCOM && weapon <= .Shuriken:      return 11 + int(weapon) - int(res.Weapon.USSOCOM)
	}
	return 0
}

// Where to put the cursor for a shot from `from` to meet a body going on as it goes by the
// time it gets there, falling as shots do; and by the time the keys hear of it.
@(private = "file")
lead :: proc(world: ^game.World, muzzle_speed, inherited: f32, from, velocity, at, goes: utils.Vec2) -> utils.Vec2 {
	start := from + velocity * THINK_TICKS
	target := at + goes * THINK_TICKS
	speed := max(muzzle_speed, 3)
	flight := utils.length(target - start) / speed
	for _ in 0 ..< 2 {
		met := target + (goes - velocity * inherited) * flight
		flight = min(utils.length(met - start) / speed * (1 + 0.005 * flight), 90)
	}
	met := target + (goes - velocity * inherited) * flight
	met.y -= 0.5 * world.gravity * game.BULLET_GRAVITY * flight * flight
	return met
}

// What it chose, to be in force from the next think. `sway`: how far off, in radians, an
// unsteady hand points.
choose :: proc(mind: ^Mind, g: ^game.Game, me: game.Soldier_Id, choice: Choice, sway: f32 = 0) {
	mind.keys, mind.aim, mind.aim_velocity, mind.aim_rides = mind.next_keys, mind.next_aim, mind.next_aim_velocity, mind.next_aim_rides
	mind.choice = choice
	s := &g.world.soldiers[me]
	if choice[.Throw] != 0 && mind.winding == 0 && s.arsenal.grenades > 0 && !s.vitals.dead {
		mind.winding, mind.wound, mind.held = choice[.Throw], 0, s.arsenal.grenades
	}
	side := side_of(s.team)
	keys: game.Buttons
	switch choice[.Move] {
	case 0: keys += {.Left if side > 0 else .Right}
	case 2: keys += {.Right if side > 0 else .Left}
	}
	switch choice[.Leap] {
	case 1: keys += {.Jump}
	case 2: keys += {.Crouch}
	case 3: keys += {.Prone}
	}
	if choice[.Jet] == 1 do keys += {.Jet}
	if choice[.Fire] == 1 do keys += {.Fire}
	switch choice[.Hands] {
	case 1: keys += {.Reload}
	case 2: keys += {.Change}
	}
	mind.next_keys = keys

	at := mind.onward
	mind.next_aim_velocity = {}
	mind.next_aim_rides = true
	k := int(choice[.Target])
	if mind.minded[k] == nil do k = 0
	if mind.minded[k] != nil {
		at = mind.led[k]
		if mind.winding != 0 {
			// the game throws a little above the cursor (throw_grenade): so much below, then
			from := s.body.pos + {0, -11}
			d := mind.lobbed[k][mind.winding - 1] - from
			dir := utils.normalize(d)
			at = from + d + {0, 0.125 * (1 - abs(dir.y)) * math.sin(abs(dir.x) * math.PI / 2) * utils.length(d)}
		}
		mind.next_aim_velocity = mind.carried[k]
		mind.next_aim_rides = false
	}
	from := s.body.pos + {0, -11}
	angle := AIM_OFFSETS[choice[.Aim]] * side + sway
	sin, cos := math.sincos(angle)
	d := at - from
	mind.next_aim = from + {d.x * cos - d.y * sin, d.x * sin + d.y * cos}
}

// The tick's command of the choice in force.
command :: proc(mind: ^Mind, g: ^game.Game, me: game.Soldier_Id) -> game.Command {
	s := &g.world.soldiers[me]
	mind.aim += s.body.velocity if mind.aim_rides else mind.aim_velocity
	if mind.next_aim_rides do mind.next_aim += s.body.velocity
	keys := mind.keys
	// a trigger that must be let go of between shots is
	if g.resources.weapons[s.arsenal.primary.weapon].semi_auto && g.world.tick % 2 == 1 do keys -= {.Fire}
	// the prone button lays it down and gets it up: pressed when it is to change
	if (.Prone in keys) == (s.controls.stance == .Prone) do keys -= {.Prone}
	else do keys += {.Prone}
	// the grenade: the button held until it is wound up far enough, and then let go of
	if mind.winding != 0 {
		mind.wound += 1
		near := mind.winding == 2 && s.pose.body.id == .Throw && s.pose.body.frame >= THROW_NEAR
		if s.arsenal.grenades < mind.held || near || mind.wound > 60 do mind.winding = 0
		else do keys += {.Throw}
		keys -= {.Fire}
	}
	return {sequence = g.world.tick + 1, buttons = keys, aim = mind.aim - s.body.velocity} // the step adds it again
}
