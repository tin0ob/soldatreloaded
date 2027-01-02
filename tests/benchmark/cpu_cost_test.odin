#+build amd64
package benchmark_test

import "core:sys/valgrind"
import "core:testing"

import "../../apps/server"
import "../../core/nettrace"
import netlab "../netlab"

// How much CPU work a tick is, for the server and for a client, in instructions.
// Instructions, because unlike time they come out the same on every run.
//
// !! Run it with scripts/netlab-callgrind.py. It needs valgrind: only that can count them.
//
// Counted: the server's tick and the clients' ticks.
// Not counted: joining, the bots' thinking, drawing, sound, and ENet (the network is a fake one).
//
// If the script fails, a tick costs more or less than it did. Update EXPECTED_CPU_COST if you know why.

Cpu_Cost :: struct {
	server: int, // instructions per tick, serving all 6 players
	client: int, // instructions per tick, average of the 6 clients
	game:   u64, // hash of the match. If it differs, the bots played another match: don't compare
}

// The script reads these numbers from this file, so keep the format.
EXPECTED_CPU_COST :: Cpu_Cost{
	server = 1_668_590,
	client = 453_476,
	game   = 0xaaea2deed0d7f206,
}

NETLAB_CPU_COST :: #config(NETLAB_CPU_COST, false)

@(test)
cpu_cost_ctf :: proc(t: ^testing.T) {
	if !NETLAB_CPU_COST do return
	lab := ctf_open(t, valgrind.toggle_collect)
	defer netlab.lab_close(lab)
	if t.error_count > 0 do return
	played := ctf_played(lab)
	valgrind.start_instrumentation()
	for _ in 0 ..< CTF_TICKS {
		nettrace.fake_net_step(&lab.net)
		valgrind.toggle_collect()
		cpu_cost_server(lab)
		cpu_cost_clients(lab)
		valgrind.toggle_collect()

		ctf_see(&played, lab)
		free_all(context.temp_allocator)
	}
	valgrind.stop_instrumentation()

	ctf_say(&played, lab, "cpu_cost_ctf") // the script reads this line
}

// Never inlined, because the script finds these two by name in valgrind's output.
@(private = "file")
cpu_cost_server :: #force_no_inline proc(lab: ^netlab.Lab) {
	server.server_pump(lab.sv, server.TICK_SECONDS)
}

@(private = "file")
cpu_cost_clients :: #force_no_inline proc(lab: ^netlab.Lab) {
	for c in lab.clients do netlab.client_tick(c)
}
