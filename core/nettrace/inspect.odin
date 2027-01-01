package nettrace

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:strings"

import "../game"
import "../network"
import res "../resources"
import "../utils"

// Messages said in words, for a trace: what each held, field by field, a delta by the
// fields it changed. NMS's wire alone.
//
// The streams are deltas against earlier packets, so an Inspector is given a line's
// packets in the order they were sent, the lost ones too: a base is always one the far
// side acknowledged, sent earlier, and so is in hand. It reads with the wire's own
// routines and touches no game. A player's password, token and hardware ID are not said.

Inspector :: struct {
	snaps:  ^[network.STREAM_RING]network.Snap_Frame, // the snapshots seen, by tick
	states: ^[network.STREAM_RING]State_Frame, // the client states seen, by seq
}

// A client state as it was sent.
State_Frame :: struct {
	seq:   u32, // 0 for none
	owned: game.Soldier,
}

Inspected :: struct {
	kind:    network.Msg_Kind,
	error:   string, // why it couldn't be read, else ""
	head:    string, // its numbers, on a line
	details: [dynamic]string, // what it held, a line each
	words:   [dynamic]Inspected_Word, // of a stream's: its words, which are said in `details` too
	buttons: game.Buttons,    // of a client's state: those held
}

Inspected_Word :: struct {
	seq:  u32,
	name: string, // Shot, Damage, Kill
	word: game.Word,
}

inspector_init :: proc(i: ^Inspector) {
	i^ = {snaps = new([network.STREAM_RING]network.Snap_Frame), states = new([network.STREAM_RING]State_Frame)}
}

inspector_destroy :: proc(i: ^Inspector) {
	free(i.snaps)
	free(i.states)
	i^ = {}
}

// The packet `data` in words, which are `allocator`'s; and kept, if of a stream, as a base
// for those after it.
inspect :: proc(i: ^Inspector, data: []u8, allocator := context.temp_allocator) -> (said: Inspected) {
	context.allocator = allocator
	said.details = make([dynamic]string)
	said.words = make([dynamic]Inspected_Word)
	b := network.buffer_reader(data)
	network.msg_kind(&b, &said.kind)
	if !network.buffer_ok(&b) {
		said.error = "no kind that is known"
		return
	}
	switch said.kind {
	case .Client_State: state_inspect(i, &b, &said)
	case .Snapshot:     snapshot_inspect(i, &b, &said)
	case .Hello:
		m: network.Msg_Hello
		network.msg_hello(&b, &m)
		m.password, m.token, m.hwid = {}, {}, {}
		value_say(&said.details, "", m)
	case .Welcome:         whole(&b, &said, network.msg_welcome)
	case .Denied:          whole(&b, &said, network.msg_denied)
	case .Chat:            whole(&b, &said, network.msg_chat)
	case .Map, .Mach_Map_Info: whole(&b, &said, network.msg_map)
	case .Vote:            whole(&b, &said, network.msg_vote)
	case .Map_Change:      whole(&b, &said, network.msg_map_change)
	case .Map_Query:       whole(&b, &said, network.msg_map_query)
	case .Map_Reply:       whole(&b, &said, network.msg_map_reply)
	case .Weapons:         whole(&b, &said, network.msg_weapons)
	case .Map_Fetch:       whole(&b, &said, network.msg_map_fetch)
	case .Map_Part:        whole(&b, &said, network.msg_map_part)
	case .Map_Art:         whole(&b, &said, network.msg_map_art)
	case .Text:            whole(&b, &said, network.msg_text)
	case .Gather_Pool:     whole(&b, &said, network.msg_gather_pool)
	case .Gather_State:    whole(&b, &said, network.msg_gather_state)
	case .Gather_Action:   whole(&b, &said, network.msg_gather_action)
	case .Gather_Summary:  whole(&b, &said, network.msg_gather_summary)
	case .Pause:           whole(&b, &said, network.msg_pause)
	case .Gather_Party:    whole(&b, &said, network.msg_gather_party)
	case .Voice:           whole(&b, &said, network.msg_voice)
	case .SSM_Action:      whole(&b, &said, network.msg_ssm_action)
	case .SSM_State:       whole(&b, &said, network.msg_ssm_state)
	case .SSM_Frame:       whole(&b, &said, network.msg_ssm_frame)
	case .SSM_Input:       whole(&b, &said, network.msg_ssm_input)
	case .Gather_Redirect: whole(&b, &said, network.msg_gather_redirect)
	case .Voice_Status:    whole(&b, &said, network.msg_voice_status)
	case .Invalid, .Mach_Extension:
		said.error = "not a message of this wire"
		return
	}
	if said.error == "" && !network.buffer_done(&b) do said.error = "cut short, or bytes left over"
	return
}

@(private = "file")
whole :: proc(b: ^network.Buffer, said: ^Inspected, routine: proc(b: ^network.Buffer, m: ^$M)) {
	m := new(M, context.temp_allocator)
	routine(b, m)
	value_say(&said.details, "", m^)
}

// A client's state read, but for its words, and kept; `base` is the one it is a delta on,
// nil for a whole one's.
@(private = "file")
state_see :: proc(i: ^Inspector, b: ^network.Buffer) -> (m: network.Msg_Client_State, base: Maybe(game.Soldier), seen: bool) {
	network.msg_client_state_header(b, &m.header)
	if m.base != 0 {
		frame := &i.states[m.base % network.STREAM_RING]
		if frame.seq != m.base do return
		base = frame.owned
		m.owned = frame.owned
	}
	network.msg_client_state_body(b, &m, &base.? if base != nil else nil)
	if network.buffer_ok(b) do i.states[m.seq % network.STREAM_RING] = {m.seq, m.owned}
	return m, base, true
}

@(private = "file")
state_inspect :: proc(i: ^Inspector, b: ^network.Buffer, said: ^Inspected) {
	m, base, seen := state_see(i, b)
	said.head = fmt.aprintf("round %d state %d on %d, has snapshot %d and words to %d, life %d", m.round, m.seq, m.base, m.ack, m.event_ack, m.life)
	if !seen {
		said.error = "a delta on a state not seen"
		return
	}
	if !network.buffer_ok(b) do return
	said.buttons = m.owned.controls.buttons
	if text := fields_said({{network.SOLDIER_OWNED_FIELDS, game.Soldier}, {network.SOLDIER_LOADOUT_FIELDS, game.Soldier}}, &m.owned, &base.? if base != nil else nil); text != "" do append(&said.details, text)
	if m.typing do append(&said.details, "typing")
	words_inspect(b, said)
}

@(private = "file")
snapshot_inspect :: proc(i: ^Inspector, b: ^network.Buffer, said: ^Inspected) {
	m := new(network.Msg_Snapshot, context.temp_allocator)
	network.msg_snapshot_header(b, &m.header)
	said.head = fmt.aprintf("round %d tick %d on %d, has state %d and words to %d", m.round, m.tick, m.base, m.client_ack, m.client_event_ack)
	base: network.Snap_Base
	against: ^network.Snap_Base
	if frame, seen := base_of(i, m); !seen {
		said.error = "a delta on a snapshot not seen"
		return
	} else if frame != nil {
		base, against = base_from(frame), &base
	}
	network.msg_snapshot_body(b, m, against)
	if !network.buffer_ok(b) do return

	round := network.round_wire(m.match)
	before: network.Round_Wire
	if against != nil do before = network.round_wire(base.round^)
	if text := fields_said({{network.ROUND_FIELDS, network.Round_Wire}}, &round, &before if against != nil else nil); text != "" do append(&said.details, fmt.aprintf("round: %s", text))
	for word, k in m.word {
		switch word {
		case .Gone:
			if against != nil && base.word[k] != .Gone do append(&said.details, fmt.aprintf("soldier %d: gone", k))
		case .Same: append(&said.details, fmt.aprintf("soldier %d: held back", k))
		case .State:
			from := &base.soldiers[k] if against != nil && base.word[k] == .State else nil
			text := fields_said({{network.SOLDIER_SERVED_FIELDS, game.Soldier}, {network.SOLDIER_OWNED_FIELDS, game.Soldier}}, &m.soldiers[k], from)
			if from == nil do append(&said.details, fmt.aprintf("soldier %d whole (%s): %s", k, utils.short_string_text(&m.names[k]), text))
			else if text != "" do append(&said.details, fmt.aprintf("soldier %d: %s", k, text))
		case .Rope:
			from := &base.soldiers[k].rope if against != nil && (base.word[k] == .State || base.word[k] == .Rope) else nil
			append(&said.details, fmt.aprintf("soldier %d's rope: %s", k, fields_said({{network.ROPE_FIELDS, type_of(m.soldiers[k].rope)}}, &m.soldiers[k].rope, from)))
		}
	}
	for word, k in m.thing_word {
		#partial switch word {
		case .Same: append(&said.details, fmt.aprintf("thing %d: held back", k))
		case .State:
			from := &base.things[k] if against != nil && base.thing_word[k] == .State else nil
			if text := fields_said({{network.THING_FIELDS, game.Thing}}, &m.things[k], from); text != "" do append(&said.details, fmt.aprintf("thing %d%s: %s", k, " whole" if from == nil else "", text))
		}
	}
	i.snaps[m.tick % network.STREAM_RING] = {state = m.state, match = m.match, tick = m.tick}
	words_inspect(b, said)
}

// The frame `m`'s delta is on, which `m` is begun from; nil for a whole one's. False if it
// wasn't seen.
@(private = "file")
base_of :: proc(i: ^Inspector, m: ^network.Msg_Snapshot) -> (frame: ^network.Snap_Frame, seen: bool) {
	if m.base == 0 do return nil, true
	frame = &i.snaps[m.base % network.STREAM_RING]
	if frame.tick != m.base do return nil, false
	snapshot_from_base(m, frame)
	return frame, true
}

@(private = "file")
base_from :: proc(frame: ^network.Snap_Frame) -> network.Snap_Base {
	return {soldiers = &frame.soldiers, word = &frame.word, things = &frame.things, thing_word = &frame.thing_word, round = &frame.match}
}

// The packet `data` seen and nothing said of it: kept, if of a stream, as a base for those
// after it.
inspector_see :: proc(i: ^Inspector, data: []u8) {
	b := network.buffer_reader(data)
	kind: network.Msg_Kind
	network.msg_kind(&b, &kind)
	if !network.buffer_ok(&b) do return
	if kind == .Client_State do state_see(i, &b)
	if kind != .Snapshot do return
	m := new(network.Msg_Snapshot, context.temp_allocator)
	network.msg_snapshot_header(&b, &m.header)
	base: network.Snap_Base
	frame, seen := base_of(i, m)
	if !seen do return
	if frame != nil do base = base_from(frame)
	network.msg_snapshot_body(&b, m, &base if frame != nil else nil)
	if !network.buffer_ok(&b) do return
	i.snaps[m.tick % network.STREAM_RING] = {state = m.state, match = m.match, tick = m.tick}
}

@(private = "file")
words_inspect :: proc(b: ^network.Buffer, said: ^Inspected) {
	count: u32
	network.net_range(b, &count, network.WIRE_PER_PACKET)
	for _ in 0 ..< count {
		seq: u32
		item: network.Stamped
		network.net_stamped(b, &seq, &item)
		if !network.buffer_ok(b) do return
		id := reflect.union_variant_typeid(item.word)
		if ruling, is_ruling := item.word.(game.Ruling); is_ruling do id = reflect.union_variant_typeid(ruling)
		append(&said.words, Inspected_Word{seq, fmt.aprintf("%v", id), item.word})
		append(&said.details, fmt.aprintf("word %d of tick %d: %v", seq, item.tick, item.word))
	}
}

// A table and the struct it is of.
@(private = "file")
Table :: struct {
	fields: network.Field_Table,
	of:     typeid,
}

// What of `state` went, as name=value: with no base all of it, what is zero left out; else
// what differs from the base.
@(private = "file")
fields_said :: proc(tables: []Table, state, base: rawptr) -> string {
	b := strings.builder_make()
	nothing: game.Soldier // the largest there is a table of
	#assert(size_of(game.Soldier) >= size_of(network.Round_Wire) && size_of(game.Soldier) >= size_of(game.Thing))
	against := base if base != nil else rawptr(&nothing)
	for table in tables {
		for &f, k in table.fields {
			if network.fields_equal(table.fields[k:][:1], state, against) do continue
			at := rawptr(uintptr(state) + f.offset)
			if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
			if f.kind == .Animation {
				animation := (^res.Animation_State)(at)
				fmt.sbprintf(&b, "%s=%v:%d", f.name, animation.id, animation.frame)
			} else do fmt.sbprintf(&b, "%s=%v", f.name, any{at, type_at(table.of, f.offset, f.size)})
		}
	}
	return strings.to_string(b)
}

// A value's parts that say something, a line each: texts as text, what is zero left out.
@(private = "file")
value_say :: proc(lines: ^[dynamic]string, name: string, value: any) {
	info := runtime.type_info_base(type_info_of(value.id))
	bytes := ([^]u8)(value.data)[:info.size]
	zero := true
	for v in bytes do zero &&= v == 0
	if zero do return
	#partial switch v in info.variant {
	case runtime.Type_Info_Struct:
		if v.field_count == 2 && v.names[0] == "length" && v.names[1] == "chars" { // a Short_String
			append(lines, fmt.aprintf("%s=%q", name, string(bytes[1:][:min(int(bytes[0]), info.size - 1)])))
			return
		}
		for f in reflect.struct_fields_zipped(value.id) {
			value_say(lines, f.name if name == "" else fmt.tprintf("%s.%s", name, f.name), any{rawptr(uintptr(value.data) + f.offset), f.type.id})
		}
	case runtime.Type_Info_Array:
		if v.elem.size == 1 && v.count > 16 {
			append(lines, fmt.aprintf("%s=(%d bytes)", name, v.count))
			return
		}
		if v.count <= 4 && reflect.is_float(v.elem) {
			append(lines, fmt.aprintf("%s=%v", name, value))
			return
		}
		for k in 0 ..< v.count do value_say(lines, fmt.tprintf("%s[%d]", name, k), any{rawptr(uintptr(value.data) + uintptr(k * v.elem_size)), v.elem.id})
	case runtime.Type_Info_Enumerated_Array:
		for k in 0 ..< v.count do value_say(lines, fmt.tprintf("%s[%d]", name, k), any{rawptr(uintptr(value.data) + uintptr(k * v.elem_size)), v.elem.id})
	case:
		append(lines, fmt.aprintf("%s=%v", name, value))
	}
}

// The type of the value of `size` bytes at `offset` in a struct, for saying it.
@(private = "file")
type_at :: proc(id: typeid, offset: uintptr, size: int) -> typeid {
	id, offset := id, offset
	down: for {
		if id == utils.Vec2 || id == utils.Rgba do return id
		#partial switch v in runtime.type_info_base(type_info_of(id)).variant {
		case runtime.Type_Info_Struct:
			for f in reflect.struct_fields_zipped(id) do if offset >= f.offset && offset < f.offset + uintptr(f.type.size) {
				id, offset = f.type.id, offset - f.offset
				continue down
			}
		case runtime.Type_Info_Array:
			id, offset = v.elem.id, offset % uintptr(v.elem_size)
			continue down
		case runtime.Type_Info_Enumerated_Array:
			id, offset = v.elem.id, offset % uintptr(v.elem_size)
			continue down
		}
		return id
	}
}

// A snapshot begun from its base before its body is read, as the client begins it
// (network.client_stream_hear): the soldiers and things where it carried them.
@(private = "file")
snapshot_from_base :: proc(m: ^network.Msg_Snapshot, frame: ^network.Snap_Frame) {
	for i in 0 ..< game.MAX_PLAYERS {
		switch frame.word[i] {
		case .State: m.soldiers[i] = frame.soldiers[i]
		case .Rope:  m.soldiers[i].rope = frame.soldiers[i].rope
		case .Gone, .Same:
		}
	}
	for i in 0 ..< game.MAX_THINGS {
		if frame.thing_word[i] == .State do m.things[i] = frame.things[i]
	}
}
