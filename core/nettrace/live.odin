package nettrace

import "core:mem"

import sa "core:container/small_array"

import "../game"
import "../network"
import "../utils"

// A trace of a game played live, whose sides each tick by a clock of their own, one of them
// in another program: a Sampler makes a sample of each tick of a side, a Ring keeps the last
// of them, and live_worlds lays every side's out over one row of ticks, as the netlab's
// are. The netplay makes one of a moment marked in it (apps/netplay/capture.odin).

// A side after one of its ticks: this, then its stops, its blows and its world's
// blocks, as bytes, so it goes as it is from the game to the netplay.
Sample :: struct {
	size:     int, // of it all, this too
	at:       i64, // when: time.tick_now's, the same clock for every program on a machine
	key:      bool, // its world is whole, not against the sample before
	map_name: network.Map_Name,
	side:     Side_At,
	stops, blows: int,
}

SAMPLE_MOST :: 1 << 20 // bytes, over the largest there can be

// The keys are a tick's in KEY_TICKS, as a trace's.
Sampler :: struct {
	last:  ^game.World,
	count: int,
	out:   [dynamic]u8,
}

sampler_destroy :: proc(s: ^Sampler) {
	free(s.last)
	delete(s.out)
	s^ = {}
}

// The tick just run of `g`, at `now`: its bytes are the sampler's until the next. The
// server's if `client` is nil.
sample :: proc(s: ^Sampler, g: ^game.Game, map_name: string, now: i64, client: ^Side_At = nil) -> []u8 {
	if s.last == nil do s.last = new(game.World)
	head := Sample{at = now, key = s.count % KEY_TICKS == 0}
	s.count += 1
	utils.short_string_set(&head.map_name, map_name)
	if client != nil do head.side = client^
	else do head.side = {round = g.round}
	head.side.there = true

	clear(&s.out)
	resize(&s.out, size_of(Sample))
	for event in sa.slice(&g.output.events) {
		ended := event.(game.Bullet_Ended) or_continue
		stop := Bullet_Stop{slot = ended.bullet, pos = ended.pos}
		append(&s.out, ..mem.ptr_to_bytes(&stop))
		head.stops += 1
	}
	if client != nil {
		for event in sa.slice(&g.output.events) {
			hit := event.(game.Hit) or_continue
			if hit.shooter != client.slot || hit.target == hit.shooter || hit.amount <= 0 do continue
			blow := Blow{from = hit.shooter, target = hit.target, amount = hit.amount, pos = hit.pos}
			append(&s.out, ..mem.ptr_to_bytes(&blow))
			head.blows += 1
		}
	} else {
		for ruling in sa.slice(&g.output.rulings) {
			hurt := ruling.(game.Damage) or_continue
			if hurt.attacker == hurt.target do continue
			blow := Blow{from = hurt.attacker, target = hurt.target, amount = hurt.amount, pos = hurt.pos}
			append(&s.out, ..mem.ptr_to_bytes(&blow))
			head.blows += 1
		}
	}
	if head.key do s.last^ = {}
	world_diff(&s.out, s.last, &g.world)
	head.size = len(s.out)
	mem.copy(raw_data(s.out), &head, size_of(head))
	return s.out[:]
}

// A client's side of a trace, but for its world.
client_at :: proc(stream: ^network.Client_Stream, peer: network.Peer, slot: game.Soldier_Id, g: ^game.Game) -> Side_At {
	return {
		slot = slot, round = g.round, newest = stream.newest, applied = stream.applied, interp = stream.interp,
		ping = int(network.peer_ping(peer)) if peer != nil else 0, stats = stream.stats, blend = stream.blend,
	}
}

// Whether `bytes`, from another program, are a sample whole.
sample_sound :: proc(bytes: []u8) -> bool {
	if len(bytes) < size_of(Sample) do return false
	head := sample_head(bytes)
	most := len(bytes)
	if head.size != len(bytes) || head.stops < 0 || head.stops > most || head.blows < 0 || head.blows > most do return false
	rest := len(bytes) - size_of(Sample) - head.stops * size_of(Bullet_Stop) - head.blows * size_of(Blow)
	return rest >= 0 && blocks_sound(bytes[len(bytes) - rest:])
}

// Bytes are at no particular alignment, so a copy.
sample_head :: proc(bytes: []u8) -> (head: Sample) {
	mem.copy(&head, raw_data(bytes), size_of(head))
	return
}

// ---------------------------------------------------------------------------------
// The last of a side's samples

Ring :: struct {
	samples: [dynamic][]u8, // oldest first; the first is a key
}

ring_destroy :: proc(r: ^Ring) {
	for s in r.samples do delete(s)
	delete(r.samples)
	r^ = {}
}

// A copy of `bytes` kept, and what is only of use to before `since` let go of.
ring_push :: proc(r: ^Ring, bytes: []u8, since: i64) {
	head := sample_head(bytes)
	if len(r.samples) == 0 && !head.key do return // against one that isn't here
	append(&r.samples, clone(bytes))
	if !head.key do return
	from := 0
	for s, i in r.samples {
		it := sample_head(s)
		if it.at > since do break
		if it.key do from = i
	}
	for s in r.samples[:from] do delete(s)
	if from > 0 do remove_range(&r.samples, 0, from)
}

ring_copy :: proc(r: ^Ring) -> (copied: Ring) {
	copied.samples = make([dynamic][]u8, 0, len(r.samples))
	for s in r.samples do append(&copied.samples, clone(s))
	return
}

@(private = "file")
clone :: proc(bytes: []u8) -> []u8 {
	copied := make([]u8, len(bytes))
	copy(copied, bytes)
	return copied
}

// ---------------------------------------------------------------------------------
// One row of ticks

HELD_MOST :: game.TICK_RATE / 2 // ticks a side with no sample is shown as it last was, before it is gone

STALL_MOST :: 6 // ticks
OUT_FOR :: 20   // ticks out of step the same way before it is put a tick nearer

// The tick index `at` falls in, of those from `from`.
tick_of :: proc(from, at: i64) -> int {
	since := at - from
	index := int(since * game.TICK_RATE / 1e9)
	return index - 1 if since < 0 else index
}

// `count` ticks from the time `from`, onto a trace with none: in each, every side's sample
// of then, `rings[side]`. A side's ticks come by its own clock, now two in a frame and now
// none, or several after a stall, so one follows the last by a tick whenever it came, as long
// as that isn't far off, or off by a little for long.
// Those of another map than `map_name` are left out.
live_worlds :: proc(t: ^Trace, rings: []Ring, map_name: string, from: i64, count: int) {
	Walk :: struct {
		world: ^game.World,
		next:  int, // the sample to come
		at:    Side_At,
		there: bool,
		since: int, // the tick it was last heard of in
	}
	picks := make([][]int, len(rings), context.temp_allocator) // by side and sample: its tick
	walks := make([]Walk, len(rings), context.temp_allocator)
	for &r, side in rings {
		walks[side].world = new(game.World)
		picks[side] = make([]int, len(r.samples), context.temp_allocator)
		last, out := 0, 0
		for s, i in r.samples {
			head := sample_head(s)
			came := tick_of(from, head.at)
			if i == 0 || abs(came - (last + 1)) > STALL_MOST {
				last, out = max(came, last) if i > 0 else came, 0
			} else {
				last += 1
				// out of step for long, and not for a stall: a tick nearer
				way := int(came > last) - int(came < last)
				out = out + way if way * out >= 0 && way != 0 else 0
				if abs(out) >= OUT_FOR {
					last += way
					out = 0
				}
			}
			picks[side][i] = last
		}
	}
	defer for &w in walks do free(w.world)

	for i in 0 ..< count {
		record_tick(t)
		for &r, side in rings {
			w := &walks[side]
			for w.next < len(r.samples) && picks[side][w.next] <= i {
				bytes := r.samples[w.next]
				head := sample_head(bytes)
				rest := bytes[size_of(Sample):]
				if head.key do w.world^ = {}
				shown := picks[side][w.next] >= 0
				for _ in 0 ..< head.stops {
					stop: Bullet_Stop
					mem.copy(&stop, raw_data(rest), size_of(stop))
					rest = rest[size_of(stop):]
					stop.tick, stop.side = u32(i + 1), side
					if shown do append(&t.stops, stop)
				}
				for _ in 0 ..< head.blows {
					blow: Blow
					mem.copy(&blow, raw_data(rest), size_of(blow))
					rest = rest[size_of(blow):]
					blow.tick, blow.side = u32(i + 1), side
					if shown do append(&t.blows, blow)
				}
				world_patch(w.world, rest)
				w.at = head.side
				w.there = utils.short_string_text(&head.map_name) == map_name
				w.since = picks[side][w.next]
				w.next += 1
			}
			if w.there && i - w.since <= HELD_MOST do record_side(t, side, w.world, w.at)
		}
	}
}
