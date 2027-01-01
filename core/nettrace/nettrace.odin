package nettrace

import "base:runtime"
import "core:hash"
import "core:mem"
import "core:os"
import "core:reflect"

import "../game"
import "../network"
import "../utils"

// A run of a game over the network, kept whole: each side's world after every tick, every
// packet and what became of it, and what the test said of it. The netlab makes one
// (tests/netlab), and so does the netplay of a moment marked in it (live.odin); the viewer
// shows it (apps/netview).
//
// A world is kept as its memory, in blocks: every KEY_TICKS all that is not zero, and in
// the ticks between those that have changed since the tick before, as what differs (xor). So nothing of it is left out,
// and a file is only for the build it came of: the head holds the world's layout, and
// another's is refused.
//
//   file  "SRNT", the format and the layout, then the counts and the arrays below as they are
//         in memory, but for their zeros, most of it, which are counted (zeros_out)

EXTENSION :: ".nettrace"
SIDES :: 7 // the server, then the clients: three on three
KEY_TICKS :: 60
MAGIC :: "SRNT"
FORMAT :: 7 // changed with what this file writes

Side_Info :: struct {
	name: utils.Short_String(24),
	conn: int, // the client's connection (Packet.conn); -1 for the server
}

// What a side had after a tick, but for its world.
Side_At :: struct {
	there:   bool,
	slot:    game.Soldier_Id, // a client's own
	round:   game.Round,
	at, len: int, // its world's blocks, in `blocks`
	newest, applied: u32, // a client's stream's
	interp:  int,
	ping:    int, // ms, as its line has it
	stats:   network.Client_Stream_Stats,
	blend:   [game.MAX_PLAYERS]utils.Vec2, // the corrections still easing in
}

Tick :: struct {
	sides: [SIDES]Side_At,
}

Mark_Kind :: enum u8 {
	Note,    // the test's: what it does from here
	Event,   // a death, a life
	Odd,     // the sides disagree, or something didn't come out as it should
	Failure, // a check that failed
	Moment,  // a player's own, who marked it (apps/netplay)
}

Mark :: struct {
	tick: u32,
	kind: Mark_Kind,
	text: utils.Short_String(200),
}

// A hit as one side had it, in its tick: struck on a client's screen by its own bullet, or
// given by the server, which alone wounds.
Blow :: struct {
	tick:   u32,
	side:   int,
	from, target: game.Soldier_Id,
	amount: f32,
	pos:    utils.Vec2,
}

// Where a bullet stopped on a side, by its slot in the world: the world itself keeps only
// where its last whole step had it.
Bullet_Stop :: struct {
	tick: u32,
	side: int,
	slot: game.Bullet_Id,
	pos:  utils.Vec2,
}

Packet :: struct {
	id, copy_of: u32,
	conn:     int,
	way:      Fake_Way,
	what:     Fake_What,
	fate:     Fake_Fate,
	reliable: bool,
	kind:     network.Msg_Kind,
	sent, came, tries: u32,
	at, len:  int, // its bytes, in `bytes`
}

// A snapshot, and a client's state, of before the trace, which one in it is a delta on: what an Inspector of the
// connection has seen to begin with. None in a run kept from its start.
Base :: struct {
	conn:  int,
	frame: network.Snap_Frame,
}

State_Base :: struct {
	conn:  int,
	frame: State_Frame,
}

// ticks[i] is the network's tick i + 1.
Trace :: struct {
	title:    utils.Short_String(120),
	map_name: network.Map_Name,
	sides:    [SIDES]Side_Info,
	side_count: int,
	ticks:    [dynamic]Tick,
	blocks:   [dynamic]u8,
	packets:  [dynamic]Packet,
	bytes:    [dynamic]u8,
	marks:    [dynamic]Mark, // by tick
	blows:    [dynamic]Blow, // by tick
	stops:    [dynamic]Bullet_Stop, // by tick
	bases:    [dynamic]Base,
	states:   [dynamic]State_Base,
	last:     [SIDES]^game.World, // while recording: the tick before's
}

destroy :: proc(t: ^Trace) {
	for world in t.last do free(world)
	delete(t.ticks)
	delete(t.blocks)
	delete(t.packets)
	delete(t.bytes)
	delete(t.marks)
	delete(t.blows)
	delete(t.stops)
	delete(t.bases)
	delete(t.states)
	t^ = {}
}

// ---------------------------------------------------------------------------------
// The worlds

@(private = "file")
BLOCK :: 64
@(private = "file")
BLOCKS :: (size_of(game.World) + BLOCK - 1) / BLOCK

@(private = "file")
block_of :: proc(world: ^game.World, i: int) -> []u8 {
	all := mem.ptr_to_bytes(world)
	return all[i * BLOCK:min((i + 1) * BLOCK, len(all))]
}

// A tick begun; its sides follow with record_side.
record_tick :: proc(t: ^Trace) {
	append(&t.ticks, Tick{})
}

// Side `side`'s world as the tick left it, and the rest of it in `at`.
record_side :: proc(t: ^Trace, side: int, world: ^game.World, at: Side_At) {
	index := len(t.ticks) - 1
	it := &t.ticks[index].sides[side]
	it^ = at
	it.there = true
	it.at = len(t.blocks)
	last := t.last[side]
	if last == nil {
		last = new(game.World)
		t.last[side] = last
	}
	// a first tick, or a key: against a world of nothing
	if index % KEY_TICKS == 0 || !t.ticks[index - 1].sides[side].there do last^ = {}
	world_diff(&t.blocks, last, world)
	it.len = len(t.blocks) - it.at
}

// The blocks of `world` that differ from `last`'s onto `out`; `last` is then `world`.
@(private)
world_diff :: proc(out: ^[dynamic]u8, last, world: ^game.World) {
	for i in 0 ..< BLOCKS {
		now, was := block_of(world, i), block_of(last, i)
		if mem.compare(now, was) == 0 do continue
		number := u16(i)
		append(out, ..mem.ptr_to_bytes(&number))
		at := len(out)
		append(out, ..now)
		for &b, k in out[at:] do b ~= was[k] // mostly zeros, which the file leaves out
	}
	last^ = world^
}

// Whether `blocks` can be put onto a world.
@(private)
blocks_sound :: proc(blocks: []u8) -> bool {
	at := 0
	for at < len(blocks) {
		if at + 2 > len(blocks) do return false
		number := int(blocks[at]) | int(blocks[at + 1]) << 8
		if number >= BLOCKS do return false
		at += 2 + min(BLOCK, size_of(game.World) - number * BLOCK)
	}
	return at == len(blocks)
}

// And back: `blocks` onto the world they were taken against.
@(private)
world_patch :: proc(world: ^game.World, blocks: []u8) {
	rest := blocks
	for len(rest) >= 2 {
		number := int((^u16)(raw_data(rest))^)
		into := block_of(world, number)
		for &b, k in into do b ~= rest[2 + k]
		rest = rest[2 + len(into):]
	}
}

// The run from here alone: the worlds of the ticks before are let go of. Their packets and
// marks stay, and the ticks' numbers.
cut :: proc(t: ^Trace) {
	for &tick in t.ticks do tick = {}
	clear(&t.blocks)
	clear(&t.blows)
	clear(&t.stops)
}

// Side `side`'s world after tick index `index`, into `world`; its map's pointer is nil.
// False if the side wasn't there.
world_at :: proc(t: ^Trace, side, index: int, world: ^game.World) -> bool {
	if index < 0 || index >= len(t.ticks) || !t.ticks[index].sides[side].there do return false
	first := index
	for first % KEY_TICKS != 0 && t.ticks[first - 1].sides[side].there do first -= 1
	world^ = {}
	for i in first ..= index do world_step_on(t, side, i, world)
	world.polymap = nil
	return true
}

// Every world of a side in turn, for a walk through it all: `world` as the last call left
// it (index - 1's), onto `index`'s.
world_next :: proc(t: ^Trace, side, index: int, world: ^game.World) -> bool {
	if !t.ticks[index].sides[side].there do return false
	if index % KEY_TICKS == 0 || !t.ticks[index - 1].sides[side].there do world^ = {}
	world_step_on(t, side, index, world)
	return true
}

@(private = "file")
world_step_on :: proc(t: ^Trace, side, index: int, world: ^game.World) {
	it := &t.ticks[index].sides[side]
	world_patch(world, t.blocks[it.at:][:it.len])
}

// ---------------------------------------------------------------------------------
// The packets and the marks

packets_take :: proc(t: ^Trace, net: ^Fake_Net) {
	clear(&t.packets)
	clear(&t.bytes)
	for p in net.packets {
		append(&t.packets, Packet {
			id = p.id, copy_of = p.copy_of, conn = p.conn, way = p.way, what = p.what, fate = p.fate, reliable = p.reliable, kind = p.kind,
			sent = p.sent, came = p.came, tries = p.tries, at = len(t.bytes), len = len(p.data),
		})
		append(&t.bytes, ..p.data)
	}
}

// An Inspector of connection `conn`, for its packets from the first.
inspector_of :: proc(t: ^Trace, i: ^Inspector, conn: int) {
	inspector_init(i)
	for &b in t.bases do if b.conn == conn do i.snaps[b.frame.tick % network.STREAM_RING] = b.frame
	for &b in t.states do if b.conn == conn do i.states[b.frame.seq % network.STREAM_RING] = b.frame
}

packet_bytes :: proc(t: ^Trace, p: ^Packet) -> []u8 {
	return t.bytes[p.at:][:p.len]
}

mark :: proc(t: ^Trace, tick: u32, kind: Mark_Kind, text: string) {
	m := Mark{tick = tick, kind = kind}
	utils.short_string_set(&m.text, text)
	append(&t.marks, m)
}

// ---------------------------------------------------------------------------------
// The file

@(private = "file")
Head :: struct {
	magic:    [4]u8,
	format:   u32,
	layout:   u64,
	title:    utils.Short_String(120),
	map_name: network.Map_Name,
	sides:    [SIDES]Side_Info,
	side_count, ticks, blocks, packets, bytes, marks, blows, stops, bases, states: int,
}

save :: proc(t: ^Trace, path: string) -> bool {
	head := Head {
		format = FORMAT, layout = layout(), title = t.title, map_name = t.map_name, sides = t.sides, side_count = t.side_count,
		ticks = len(t.ticks), blocks = len(t.blocks), packets = len(t.packets), bytes = len(t.bytes), marks = len(t.marks), blows = len(t.blows), stops = len(t.stops), bases = len(t.bases), states = len(t.states),
	}
	copy(head.magic[:], MAGIC)
	out := make([dynamic]u8)
	defer delete(out)
	append(&out, ..mem.ptr_to_bytes(&head))
	for part in ([?][]u8{mem.slice_to_bytes(t.ticks[:]), t.blocks[:], mem.slice_to_bytes(t.packets[:]), t.bytes[:], mem.slice_to_bytes(t.marks[:]), mem.slice_to_bytes(t.blows[:]), mem.slice_to_bytes(t.stops[:]), mem.slice_to_bytes(t.bases[:]), mem.slice_to_bytes(t.states[:])}) do zeros_out(&out, part)
	return os.write_entire_file(path, out[:]) == nil
}

@(private = "file")
LOAD_MAX :: 1 << 32 // bytes of one array, for a file that is not what it says

@(private = "file")
ZEROS_LEAST :: 8 // a shorter run of zeros is written as it is

// `data` as pairs: how many bytes follow as they are (u32) and how many zeros come after
// them (u32).
@(private = "file")
zeros_out :: proc(out: ^[dynamic]u8, data: []u8) {
	for at := 0; at < len(data); {
		plain, zeros := at, 0
		for ; plain < len(data); plain += 1 {
			if data[plain] != 0 do continue
			zeros = 1
			for plain + zeros < len(data) && data[plain + zeros] == 0 do zeros += 1
			if zeros >= ZEROS_LEAST || plain + zeros == len(data) do break
			plain += zeros - 1
			zeros = 0
		}
		counts := [2]u32{u32(plain - at), u32(zeros)}
		append(out, ..mem.ptr_to_bytes(&counts))
		append(out, ..data[at:plain])
		at = plain + zeros
	}
}

// Fills `into`, all zeros, from the front of `rest`; false if it is cut short.
@(private = "file")
zeros_in :: proc(into: []u8, rest: ^[]u8) -> bool {
	for at := 0; at < len(into); {
		if len(rest) < 8 do return false
		counts: [2]u32
		copy(mem.ptr_to_bytes(&counts), rest^)
		plain, zeros := int(counts[0]), int(counts[1])
		if plain + zeros == 0 || plain > len(rest) - 8 || at + plain + zeros > len(into) do return false
		copy(into[at:], rest[8:][:plain])
		rest^ = rest[8 + plain:]
		at += plain + zeros
	}
	return true
}

// The trace at `path`; or why it can't be shown.
load :: proc(t: ^Trace, path: string) -> (error: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return "it couldn't be read"
	defer delete(data)
	if len(data) < size_of(Head) || string(data[:4]) != MAGIC do return "it isn't a trace"
	head := new(Head, context.temp_allocator)
	copy(mem.ptr_to_bytes(head), data)
	if head.format != FORMAT || head.layout != layout() do return "it was made by another build of the game: run the test again"
	rest := data[size_of(Head):]
	take :: proc(rest: ^[]u8, into: ^[dynamic]$T, count: int) -> bool {
		if count < 0 || count > LOAD_MAX / size_of(T) do return false
		resize(into, count)
		return zeros_in(mem.slice_to_bytes(into[:]), rest)
	}
	t^ = {title = head.title, map_name = head.map_name, sides = head.sides, side_count = clamp(head.side_count, 0, SIDES)}
	whole := take(&rest, &t.ticks, head.ticks) && take(&rest, &t.blocks, head.blocks) && take(&rest, &t.packets, head.packets) && take(&rest, &t.bytes, head.bytes) && take(&rest, &t.marks, head.marks) && take(&rest, &t.blows, head.blows) && take(&rest, &t.stops, head.stops) && take(&rest, &t.bases, head.bases) && take(&rest, &t.states, head.states)
	if whole {
		for &tick in t.ticks do for &side in tick.sides do whole &&= !side.there || (side.at >= 0 && side.len >= 0 && side.at + side.len <= len(t.blocks))
		for &b in t.blows do whole &&= b.side >= 0 && b.side < SIDES
		for &b in t.stops do whole &&= b.side >= 0 && b.side < SIDES
		for &p in t.packets do whole &&= p.at >= 0 && p.len >= 0 && p.at + p.len <= len(t.bytes)
	}
	if !whole {
		destroy(t)
		return "it is cut short"
	}
	return ""
}

// The layout of what is kept as memory: every field's name and place in it.
layout :: proc() -> u64 {
	sum := u64(0xcbf29ce484222325) + u64(network.VERSION)
	walk :: proc(sum: ^u64, id: typeid) {
		info := runtime.type_info_base(type_info_of(id))
		size := info.size
		sum^ = hash.fnv64a(mem.ptr_to_bytes(&size), sum^)
		#partial switch v in info.variant {
		case runtime.Type_Info_Struct:
			for f in reflect.struct_fields_zipped(id) {
				offset := f.offset
				sum^ = hash.fnv64a(transmute([]u8)f.name, sum^)
				sum^ = hash.fnv64a(mem.ptr_to_bytes(&offset), sum^)
				walk(sum, f.type.id)
			}
		case runtime.Type_Info_Array:            walk(sum, v.elem.id)
		case runtime.Type_Info_Enumerated_Array: walk(sum, v.elem.id)
		case runtime.Type_Info_Union:            for variant in v.variants do walk(sum, variant.id)
		case runtime.Type_Info_Enum:             for name in v.names do sum^ = hash.fnv64a(transmute([]u8)name, sum^)
		}
	}
	walk(&sum, game.World)
	walk(&sum, Tick)
	walk(&sum, Packet)
	walk(&sum, Mark)
	walk(&sum, Blow)
	walk(&sum, Bullet_Stop)
	walk(&sum, Base)
	walk(&sum, State_Base)
	return sum
}
