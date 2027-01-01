package netlab_test

import "core:fmt"
import "core:log"

import "../../apps/client/demo"
import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// A run as each client's own game would have recorded it: a demo a client, kept beside the
// run's trace as <run>_<name>.srdm, for the game itself to play:
//
//   cd assets && ../build/client -playdemo:../build/netlab/<run>_<name>.srdm

// The middle of the view the demo is told the cursor was in, and how far the cursor is
// from it at most: the camera leads towards it.
@(private = "file")
VIEW_MIDDLE :: utils.Vec2{VIEW_WIDTH / 2, 240}
@(private = "file")
VIEW_WIDTH :: 854
@(private = "file")
CURSOR_MOST :: 100

// Every message the line brings, before it is heard. A Map ends the round's demo, as it
// does the game's (match.recording_tap).
demo_tap :: proc(user: rawptr, data: []u8, kind: net.Msg_Kind) {
	c := cast(^Lab_Client)user
	#partial switch kind {
	case .Map: demo.recorder_close(&c.demo)
	case .Map_Part:
	case: demo.recorder_packet(&c.demo, data)
	}
}

// The tick's packets are in: a demo begun of the round if there is none.
demo_follow :: proc(c: ^Lab_Client) {
	if !demo.recording(&c.demo) do demo_begin(c)
	demo.recorder_frame(&c.demo)
}

// The client's demo from here alone.
demo_begin :: proc(c: ^Lab_Client) {
	header := demo.Header{slot = u8(c.line.slot), map_name = c.line.map_name}
	utils.short_string_set(&header.name, fmt.tprintf("Netlab %d", c.id))
	demo.recorder_open_memory(&c.demo, header)
	demo.recorder_join(&c.demo, &c.line)
}

demo_tick :: proc(c: ^Lab_Client, view: u32, command: game.Command) {
	me := client_me(c)
	toward := command.aim - me.body.pos
	if away := utils.length(toward); away > CURSOR_MOST do toward *= CURSOR_MOST / away
	demo.recorder_tick(&c.demo, view, command, VIEW_MIDDLE + toward, me if me.active else nil)
}

demos_save :: proc(lab: ^Lab) {
	for c, i in lab.clients {
		if !demo.recording(&c.demo) || c.demo.ticks == 0 do continue
		name := utils.short_string_text(&lab.trace.sides[i + 1].name) if i + 1 < lab.trace.side_count else fmt.tprintf("%d", i)
		path := fmt.tprintf("%s/%s_%s%s", TRACE_DIR, lab.name, name, demo.EXTENSION)
		if !demo.recorder_save(&c.demo, path) do log.errorf("could not write %s", path)
	}
}
