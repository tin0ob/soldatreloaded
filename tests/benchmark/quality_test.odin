package benchmark_test

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

import sa "core:container/small_array"

import "../../apps/server"
import "../../core/game"
import "../../core/nettrace"
import res "../../core/resources"
import "../../core/utils"
import netlab "../netlab"

// What the netcode is like to play on: do hits count, are the others where I see them, how late is
// everything, how fast does it recover. The other benchmarks only say what it costs.
//
// !! Run it with scripts/netlab-quality.py. One match proves nothing: any netcode change makes the
// bots play differently. The script plays many matches and tells real changes from luck.
//
// 3v3 on ctf_Ash with bots. Everyone has the same connection and the same gun, and no grenades, so
// that a problem with one gun or one kind of connection isn't hidden by the others.
// This test plays one match. The script picks it with QUALITY_LINE, QUALITY_GUN and QUALITY_SEED.

NETLAB_QUALITY :: #config(NETLAB_QUALITY, false)
QUALITY_SECONDS :: #config(QUALITY_SECONDS, 60)

@(private = "file")
Quality_Line :: struct {
	name: string,
	line: nettrace.Fake_Line,
	out:  int, // cut one player off for this many ticks, then the next one. 0: never
}
@(private = "file", rodata)
QUALITY_LINES := [?]Quality_Line {
	{"clean",  {delay = 1}, 0},             // 33 ms ping
	{"far",    {delay = 4}, 0},             // 150 ms
	{"jitter", {delay = 4, jitter = 3}, 0}, // 150 ms, packets up to 50 ms late
	{"loss",   {delay = 4, loss = 5}, 0},   // 150 ms, 5% of packets lost
	{"outage", {delay = 4}, 30},            // 150 ms, with half-second cuts
}
@(private = "file")
OUTAGE_EVERY :: 6 * game.TICK_RATE // a new cut every 6 seconds
@(private = "file")
MENDED_FOR :: 10 // recovered means everything was right for this many ticks in a row
@(private = "file")
NEVER_MENDED :: OUTAGE_EVERY - 60 // stop waiting here, and count it as this long

@(private = "file")
OUT_OF_PLACE :: f32(10) // units. A soldier is about 26 tall
@(private = "file")
THROWN :: f32(30) // units in one tick. Nobody moves faster than about 5, so this is a teleport

@(private = "file", rodata)
QUALITY_GUNS := [?]struct {name: string, gun: res.Weapon} {
	{"steyr", .Steyr_AUG},  // many bullets
	{"m79", .M79},          // explosions
	{"barrett", .Barrett},  // single shots
	{"spas12", .Spas12},    // many pellets at once
}

@(private = "file")
Measure :: enum {
	Uncounted, // my hits that the server never counted
	Back,      // of all my hits, those of them that the server looked back for (the scene bug_04)
	Flying,    // and those where it had the shot in flight (the scene bug_05)
	Unseen,    // the server counted my hit, but on my screen it never landed (the scene bug_07)
	Early,     // I was told of my hit before it landed on my screen (the scene bug_06)
	Elsewhere, // others' explosions that aren't on my screen where they are on the server
	On_Someone, // and those of them on a body, as I heard of the shot (the scene bug_01)
	On_Me,     // and those on myself, of a shot that was flying on my screen (the scene bug_09)
	Double,    // shots that explode twice on the server (the scene bug_03)
	Twice,     // wounds that are taken off twice on my screen (the scene bug_08)
	Guns_Twice, // guns let go of that are on my screen twice for a while (the scene bug_10)
	Place,     // how far the others are from where the server had them on that tick
	Far_Out,   // how often that is more than OUT_OF_PLACE
	Apart,     // how far the others are from where they see themselves right now
	View,      // how many ticks my screen is behind the server
	Moved,     // how far the others get moved by corrections
	Moves,     // and how often, by a unit or more
	Me_Moved,  // how far I get moved myself. Nothing today: a player's own soldier is the player's to say, but for a pause
	Me_Moves,  // and how often
	Flag_Moved, Flag_Moves, // the same of the flags on my screen,
	Item_Moved, Item_Moves, // of guns lying about and kits,
	Shot_Moved, Shot_Moves, // and of shots in flight, put where the server had them end
	Thrown,    // how often my own soldier teleports
	Told,      // ticks from pulling the trigger until the target knows it was hit
	Covered,   // how often I learn of a hit when I'm already behind cover
	Mended,    // ticks until all is right again after a cut
	Left_Out,  // how often a snapshot didn't fit in a packet, so the server left something out
}

// A total and how many times we looked. The script divides them, over all matches.
@(private = "file")
Sum :: struct {
	of, over: f64,
}

@(private = "file")
add :: proc(sum: ^Sum, of: f64, over: f64 = 1) {
	sum.of += of
	sum.over += over
}

// Where everyone was on one tick, in the server's world or in a client's.
@(private = "file")
Placed :: struct {
	tick:     u32,
	soldiers: [6]struct {alive: bool, life: u8, pos: utils.Vec2},
}

@(private = "file")
placed_of :: proc(g: ^game.Game, lab: ^netlab.Lab) -> (p: Placed) {
	p.tick = g.world.tick
	for c, k in lab.clients {
		s := &g.world.soldiers[c.line.slot]
		p.soldiers[k] = {s.active && !s.vitals.dead, s.vitals.life, s.body.pos}
	}
	return
}

// A player cut off, and how their screen recovers.
@(private = "file")
Outage :: struct {
	who:    int,
	until:  int, // when the connection comes back. 0: nobody is cut off or recovering
	behind: int, // how far behind the server their screen was before the cut
	right:  int, // how many ticks in a row everything was right
}

@(test)
quality_ctf :: proc(t: ^testing.T) {
	if !NETLAB_QUALITY do return
	context.allocator = runtime.heap_allocator()
	name := os.get_env("QUALITY_LINE", context.allocator)
	seed, seeded := strconv.parse_u64(os.get_env("QUALITY_SEED", context.allocator))
	on: ^Quality_Line
	for &l in QUALITY_LINES do if l.name == name do on = &l
	gun := res.Weapon.Punch
	armed := os.get_env("QUALITY_GUN", context.allocator)
	for g in QUALITY_GUNS do if g.name == armed do gun = g.gun
	if !testing.expect(t, on != nil && seeded && gun != .Punch, "run it with scripts/netlab-quality.py") do return

	lab := netlab.lab_open(t, {delay = 1}, seed * 101)
	defer netlab.lab_close(lab)
	rng := game.Rng{seed * 7919}
	loadouts: [6]game.Loadout
	for &loadout in loadouts do loadout = {gun, .USSOCOM, .Jets} // bots stick to the primary, so the USSOCOM stays unused
	if !netlab.lab_six(lab, loadouts[:]) do return
	lines: [6]nettrace.Fake_Line
	for &line in lines do line = on.line
	netlab.lab_lines(lab, lines[:])
	netlab.lab_play_all(lab, &rng)
	for c in lab.clients do c.aside, c.line.tap = proc "c" () {}, nil // don't record demos, it's slow
	tick :: proc(lab: ^netlab.Lab) { // like lab_tick, but keeps no recording: it's slow too
		for c in lab.clients do for s in netlab.sides_of(lab, c) do s.arsenal.grenades = 0
		nettrace.fake_net_step(&lab.net)
		server.server_pump(lab.sv, server.TICK_SECONDS)
		for c in lab.clients do netlab.client_tick(c)
	}
	for _ in 0 ..< 5 * game.TICK_RATE { // warm up, so that joining isn't measured
		tick(lab)
		free_all(context.temp_allocator)
	}
	squeezed := snapshots_squeezed(lab)
	corrected: f64
	for c in lab.clients {
		c.line.stream.eats = {}
		corrected -= f64(c.line.stream.stats.correction)
	}

	sums: [Measure]Sum
	past := make([]Placed, 256)
	defer delete(past)
	last: [6]Placed
	// The shooter and the target learn of a hit at different times, either one first.
	// fired: the shooter saw it, the target doesn't know yet. told: the other way round.
	// Both are [shooter][target].
	fired, told: [6][6][dynamic]Bullet
	defer for k in 0 ..< 6 do for j in 0 ..< 6 {
		delete(fired[k][j])
		delete(told[k][j])
	}
	hits: netlab.Hits // for Back, Flying, and from Unseen to Guns_Twice
	defer netlab.hits_destroy(&hits)
	outage: Outage
	strays: [6][dynamic]Stray // hits with anything but the tested gun, mostly fists. Left out of Uncounted
	defer for list in strays do delete(list)

	for now in 0 ..< QUALITY_SECONDS * game.TICK_RATE {
		if on.out > 0 && now % OUTAGE_EVERY == 0 {
			who := now / OUTAGE_EVERY % 6
			outage = {who = who, until = now + on.out, behind = behind_of(lab, lab.clients[who])}
			lab.net.conns[lab.clients[who].id].lines = {.Up = {loss = 100}, .Down = {loss = 100}}
		}
		if outage.until == now && now > 0 {
			lab.net.conns[lab.clients[outage.who].id].lines = {.Up = on.line, .Down = on.line}
		}
		tick(lab)
		netlab.hits_tick(&hits, lab, now, gun)
		past[lab.sv.game.world.tick % 256] = placed_of(lab.sv.game, lab)
		screens: [6]Placed
		for c, k in lab.clients do screens[k] = placed_of(c.world, lab)

		for c, k in lab.clients {
			me := netlab.client_me(c)
			its := &screens[k]
			then := &past[its.tick % 256]
			known := then.tick == its.tick
			add(&sums[.View], f64(behind_of(lab, c)))
			right := known
			for j in 0 ..< 6 {
				mine := &its.soldiers[j]
				if j == k {
					if mine.alive {
						sums[.Me_Moved].over += 1
						sums[.Me_Moves].over += 1
					}
					was := &last[k].soldiers[k]
					if !mine.alive || !was.alive || mine.life != was.life do continue
					add(&sums[.Thrown], 1 if utils.length(mine.pos - was.pos) > THROWN else 0)
					continue
				}
				theirs, really := &then.soldiers[j], &screens[j].soldiers[j]
				if mine.alive do sums[.Moved].over += 1
				if known && mine.alive && theirs.alive && mine.life == theirs.life {
					off := utils.length(mine.pos - theirs.pos)
					add(&sums[.Place], f64(off))
					add(&sums[.Far_Out], 1 if off > OUT_OF_PLACE else 0)
					right &&= off <= OUT_OF_PLACE
				} else if known do right &&= mine.alive == theirs.alive
				if mine.alive && really.alive && mine.life == really.life {
					add(&sums[.Apart], f64(utils.length(mine.pos - really.pos)))
				}
			}
			last[k] = its^

			for event in sa.slice(&c.world.output.events) {
				hit := event.(game.Hit) or_continue
				target := &c.world.world.soldiers[hit.target]
				if hit.shooter != c.line.slot || hit.target == c.line.slot || hit.amount <= 0 || !target.active || target.team == me.team do continue
				j := whose(lab, hit.target)
				shot := Bullet{now, now - int(hit.airtime), in_sight(c.world, c.line.slot, hit.target)}
				if target.vitals.dead { // too late to count as a hit, but this may be the bullet that killed them
					if hit.weapon == gun && hit.part != 0 do if wound, early := oldest(&told[k][j], now); early do bullet_told(&sums, shot, wound)
					continue
				}
				if hit.weapon != gun {
					append(&strays[k], Stray{its.tick - 1, hit.target})
					continue
				}
				sums[.Uncounted].over += 1
				if hit.part == 0 || gun == .M79 do continue // explosions don't say when they were fired
				if wound, early := oldest(&told[k][j], now); early do bullet_told(&sums, shot, wound)
				else do append(&fired[k][j], shot)
			}
			for eat in sa.slice(&c.line.stream.eats.recent) {
				// Hits on teammates never count, and the target may have died meanwhile: not the netcode's fault.
				if eat.cause == .Target_Gone || me.team == c.world.world.soldiers[eat.target].team do continue
				stray := false
				for s in strays[k] do stray ||= s == {eat.tick, eat.target}
				if stray do continue
				sums[.Uncounted].of += 1
				netlab.hits_uncounted(&hits, k, eat)
			}
			sa.clear(&c.line.stream.eats.recent)

			if outage.who == k && outage.until > 0 && now >= outage.until {
				right &&= abs(behind_of(lab, c) - outage.behind) <= 2
				outage.right = outage.right + 1 if right else 0
				if took := now - outage.until; outage.right == MENDED_FOR || took >= NEVER_MENDED {
					add(&sums[.Mended], f64(took - MENDED_FOR + 1 if outage.right == MENDED_FOR else NEVER_MENDED))
					outage.until = 0
				}
			}
		}

		// The targets learn of their wounds. After the loop above, so that this tick's hits are known.
		for c, k in lab.clients do for ruling in sa.slice(&c.world.output.rulings) {
			wound := ruling.(game.Damage) or_continue
			if wound.target != c.line.slot || wound.attacker == c.line.slot || wound.health_before <= 0 || wound.weapon != gun do continue
			if wound.part == 0 || gun == .M79 do continue // explosions: no firing time, and they reach behind cover anyway
			shooter := whose(lab, wound.attacker)
			wounded := Bullet{now, now, in_sight(c.world, wound.attacker, c.line.slot)}
			if shot, seen := oldest(&fired[shooter][k], now); seen do bullet_told(&sums, shot, wounded)
			else do append(&told[shooter][k], wounded)
		}
		free_all(context.temp_allocator)
	}

	for count in hits.counts {
		add(&sums[.Unseen], f64(count.unseen), f64(count.told))
		add(&sums[.Early], f64(count.early), f64(count.told))
		sums[.Back].of += f64(count.back)
		sums[.Flying].of += f64(count.flying)
		add(&sums[.Elsewhere], f64(count.elsewhere), f64(count.others))
		add(&sums[.On_Someone], f64(count.on_someone), f64(count.others))
		add(&sums[.On_Me], f64(count.on_me), f64(count.others))
		sums[.Moves].of += f64(count.corrected[.Others].times)
		sums[.Me_Moved].of += f64(count.corrected[.Me].by)
		sums[.Me_Moves].of += f64(count.corrected[.Me].times)
		for to, what in ([netlab.Corrected][2]Measure{.Me = {}, .Others = {}, .Flags = {.Flag_Moved, .Flag_Moves}, .Items = {.Item_Moved, .Item_Moves}, .Shots = {.Shot_Moved, .Shot_Moves}}) {
			if what == .Me || what == .Others do continue // those are told for each soldier alive
			add(&sums[to[0]], f64(count.corrected[what].by), QUALITY_SECONDS * game.TICK_RATE)
			add(&sums[to[1]], f64(count.corrected[what].times), QUALITY_SECONDS * game.TICK_RATE)
		}
		add(&sums[.Double], f64(count.double), f64(count.blasts - count.double))
		add(&sums[.Twice], f64(count.twice), f64(count.wounds))
		add(&sums[.Guns_Twice], f64(count.guns_twice), f64(count.guns))
	}
	sums[.Back].over, sums[.Flying].over = sums[.Uncounted].over, sums[.Uncounted].over
	for c in lab.clients {
		corrected += f64(c.line.stream.stats.correction)
	}
	sums[.Left_Out] = {f64(snapshots_squeezed(lab) - squeezed), QUALITY_SECONDS * game.TICK_RATE * 6}
	sums[.Moved].of = corrected
	sums[.Moves].over = sums[.Moved].over

	// The script reads this line: each measure as total/count.
	said := strings.builder_make()
	defer strings.builder_destroy(&said)
	fmt.sbprintf(&said, "quality: line=%s gun=%s seed=%d", name, armed, seed)
	for sum, what in sums do fmt.sbprintf(&said, " %v=%.6f/%.0f", what, sum.of, sum.over)
	fmt.println(strings.to_string(said))
}

// How many ticks the client's screen is behind the server.
@(private = "file")
behind_of :: proc(lab: ^netlab.Lab, c: ^netlab.Lab_Client) -> int {
	return int(lab.sv.game.world.tick) - int(c.world.world.tick)
}

// A hit with something else than the tested gun.
@(private = "file")
Stray :: struct {
	tick:   u32, // the same tick an Eat would have, so that the two can be matched
	target: game.Soldier_Id,
}

// A bullet that hit, as seen by the shooter or by the target.
@(private = "file")
Bullet :: struct {
	now:     int,  // when they learned of it
	trigger: int,  // when it was fired. Only the shooter knows
	sight:   bool, // could they see each other at that moment, on that screen
}

// Both sides know of the bullet now: add up how late that was.
@(private = "file")
bullet_told :: proc(sums: ^[Measure]Sum, shot, wound: Bullet) {
	add(&sums[.Told], f64(wound.now - shot.trigger))
	add(&sums[.Covered], 1 if shot.sight && !wound.sight else 0)
}

// Takes the oldest bullet out of the list. Oldest first, because the messages don't say which bullet
// a wound is from. Bullets older than 2 seconds are dropped: the other side never learned of them.
@(private = "file")
oldest :: proc(list: ^[dynamic]Bullet, now: int) -> (it: Bullet, ok: bool) {
	for len(list) > 0 && now - list[0].now > 2 * game.TICK_RATE do ordered_remove(list, 0)
	if len(list) == 0 do return
	it = list[0]
	ordered_remove(list, 0)
	return it, true
}

// Could a bullet fly from one soldier to the other, with no wall between them?
@(private = "file")
in_sight :: proc(g: ^game.Game, from, to: game.Soldier_Id) -> bool {
	a, b := &g.world.soldiers[from], &g.world.soldiers[to]
	_, blocked := res.ray_cast(&g.polymap, a.body.pos + {0, -8}, b.body.pos + {0, -8}, 5000, res.Ray_Filter{bullet = true, team = a.team})
	return !blocked
}

// Which of the six clients plays this soldier.
@(private = "file")
whose :: proc(lab: ^netlab.Lab, slot: game.Soldier_Id) -> int {
	for c, k in lab.clients do if c.line.slot == slot do return k
	panic("a soldier of none of the six")
}
