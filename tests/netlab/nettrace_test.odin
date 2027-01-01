package netlab_test

import "core:mem"
import "core:os"
import "core:testing"

import "../../core/game"
import "../../core/nettrace"

// A trace written and read back gives every side's world as it was, to the byte, at any
// tick in any order.
@(test)
r09_trace_round_trip :: proc(t: ^testing.T) {
	lab := lab_open(t, BAD_LINE)
	defer lab_close(lab)
	_, b, ok := lab_duel(lab)
	if !lab_expect(lab, ok, "both in") do return
	b.buttons = {.Jump, .Right}
	kept := make([][2]game.World, 100)
	defer delete(kept)
	first := len(lab.trace.ticks)
	for &worlds in kept {
		lab_tick(lab)
		worlds = {lab.sv.game.world, b.world.world}
	}
	path := lab_save(lab)
	defer if !NETLAB_SAVE do os.remove(path)
	read := new(nettrace.Trace)
	defer free(read)
	testing.expect_value(t, nettrace.load(read, path), "")
	defer nettrace.destroy(read)
	testing.expect_value(t, len(read.packets), len(lab.net.packets))
	world := new(game.World)
	defer free(world)
	for i in ([?]int{99, 0, 37, 60, 98, 1}) {
		for side, k in ([?]int{0, 2}) {
			testing.expect(t, nettrace.world_at(read, side, first + i, world))
			world.polymap = kept[i][k].polymap
			testing.expectf(t, mem.compare(mem.ptr_to_bytes(world), mem.ptr_to_bytes(&kept[i][k])) == 0, "side %d's world %d is as it was", side, i)
		}
	}
}
