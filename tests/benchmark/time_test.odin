package benchmark_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

import "../../apps/server"
import "../../core/nettrace"
import netlab "../netlab"

// How long a tick takes on this machine, for the server and for a client.
// It plays the same match as cpu_cost. That one counts work, this one also sees slow memory.
//
// !! Run it with scripts/netlab-time.py. One run says little: other programs slow it down, and every
// build is a bit faster or slower by chance. The script makes several builds and runs each many times.

NETLAB_TIME :: #config(NETLAB_TIME, false)

// A stopwatch.
@(private = "file")
Watch :: struct {
	running: bool,
	began:   time.Tick,
	spent:   time.Duration,
}
@(private = "file")
watch: Watch // global, because the lab's `aside` callback takes no arguments

// Starts it, or stops it if it runs.
@(private = "file")
watch_toggle :: proc "c" () {
	now := time.tick_now()
	if watch.running do watch.spent += time.tick_diff(watch.began, now)
	watch.running = !watch.running
	watch.began = now
}

// Returns the time in nanoseconds and resets it.
@(private = "file")
watch_take :: proc() -> i64 {
	defer watch.spent = 0
	return i64(watch.spent)
}

@(test)
time_ctf :: proc(t: ^testing.T) {
	if !NETLAB_TIME do return
	context.allocator = runtime.heap_allocator() // what the real game uses. The test runner's own would skew the times
	lab := ctf_open(t, watch_toggle)
	defer netlab.lab_close(lab)
	if t.error_count > 0 do return
	played := ctf_played(lab)
	took := strings.builder_make()
	defer strings.builder_destroy(&took)
	watch = {} // drop what it timed during the warm-up
	for _ in 0 ..< CTF_TICKS {
		nettrace.fake_net_step(&lab.net)
		watch_toggle()
		server.server_pump(lab.sv, server.TICK_SECONDS)
		watch_toggle()
		fmt.sbprintf(&took, "tick: %d", watch_take())
		for c in lab.clients {
			watch_toggle()
			netlab.client_tick(c)
			watch_toggle()
			fmt.sbprintf(&took, " %d", watch_take())
		}
		fmt.sbprintln(&took)
		ctf_see(&played, lab)
		free_all(context.temp_allocator)
	}
	// One line per tick, in nanoseconds: the server, then each client. The script reads them.
	fmt.print(strings.to_string(took))
	ctf_say(&played, lab, "time_ctf")
}
