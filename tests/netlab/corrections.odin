package netlab_test

import sa "core:container/small_array"

import "../../core/game"
import "../../core/utils"

// What the server's word moves on a client's screen from where it had got to there by itself. It is the
// thing itself that is moved: the game eases the picture of a soldier over to it.

Corrected :: enum {
	Me,     // only in a pause today: else a player's own soldier is the player's to say
	Others,
	Flags,
	Items,  // guns lying about, kits, parachutes
	Shots,  // grenades, rockets and knives in flight, put where the server had them end
}

Correction :: struct {
	what: Corrected,
	by:   f32, // units
}

// The server's word is in the client's world and its tick hasn't run yet; `before` is the world without it.
// What begins anew (a life, a kit come up again, a flag back at its base) is no correction.
corrections_see :: proc(c: ^Lab_Client, before: ^game.World) {
	w := &c.world.world
	sa.clear(&c.corrections)
	say :: proc(c: ^Lab_Client, what: Corrected, by: f32) {
		if by > 0 do sa.push_back(&c.corrections, Correction{what, by})
	}
	for &s, i in w.soldiers {
		was := &before.soldiers[i]
		if !s.active || !was.active || s.vitals.dead || was.vitals.dead || s.vitals.life != was.vitals.life do continue
		say(c, .Me if game.Soldier_Id(i) == c.line.slot else .Others, utils.length(s.body.pos - was.body.pos))
	}
	for &t, i in w.things {
		was := &before.things[i]
		if t.kind == .None || t.kind != was.kind || t.last_spawn != was.last_spawn || t.point_count != was.point_count || t.holder != nil do continue
		flag := t.kind == .Alpha_Flag || t.kind == .Bravo_Flag
		if flag && t.in_base != was.in_base do continue
		if !flag && (t.weapon != was.weapon || t.timeout > was.timeout + game.TICK_RATE) do continue // another gun in the slot
		// A gun let go of is there twice for a tick: once by the snapshot, and made once more by the word of it.
		// The second one's slot is then another gun's, which hasn't moved.
		twin := false
		if !flag do for &other, j in before.things do if j != i && other.kind == t.kind && other.weapon == was.weapon && other.ammo == was.ammo {
			twin ||= utils.length(other.points[0] - was.points[0]) < 10 && abs(other.timeout - was.timeout) <= 2
		}
		if twin do continue
		say(c, .Flags if flag else .Items, utils.length(t.points[0] - was.points[0]))
	}
	for hearing in sa.slice(&w.heard) {
		end := hearing.word.(game.Shot_End) or_continue
		for &b in w.bullets {
			if !b.active || b.owner != end.owner || b.shot != end.shot || b.weapon != end.weapon do continue
			// It ended somewhere on its way through this tick, or a step short of a wall.
			from, way := b.pos - b.velocity, 2 * b.velocity
			long := way.x * way.x + way.y * way.y
			to := end.pos - from
			along := clamp((to.x * way.x + to.y * way.y) / long, 0, 1) if long > 0 else 0
			say(c, .Shots, utils.length(to - way * along))
			break
		}
	}
}
