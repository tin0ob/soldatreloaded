package netlab_test

import "core:hash"
import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/online"
import "../../core/game"
import "../../core/nettrace"
import "../../core/utils"

BAD_LINE :: nettrace.Fake_Line{delay = 4, jitter = 3, loss = 10, duplicate = 5}

// The whole way in, with no sockets and no waiting: the map, the snapshots, a soldier, a
// walk the server sees, and a line of chat back.
@(test)
r01_join_and_play :: proc(t: ^testing.T) {
	for line in ([?]nettrace.Fake_Line{{}, {delay = 3}, BAD_LINE}) {
		lab := lab_open(t, line)
		defer lab_close(lab)
		c := lab_join(lab, "Tester")
		if !testing.expectf(t, lab_enter(lab, c, 1), "in the game over %v", line) do continue
		testing.expect_value(t, utils.short_string_text(&c.line.map_name), "ctf_Ash")

		began := server_of(lab, c).body.pos
		c.buttons = {.Right}
		c.aim = client_me(c).body.pos + {200, 0}
		lab_run(lab, 60)
		testing.expect(t, utils.length(server_of(lab, c).body.pos - began) > 20, "the server saw it move")

		online.line_say(&c.line, "hello", false, false)
		heard := lab_until(lab, c, proc(lab: ^Lab, c: ^Lab_Client) -> bool {
			for &chat in sa.slice(&c.line.inbox) {
				if chat.slot == c.line.slot && utils.short_string_text(&chat.text) == "hello" do return true
			}
			return false
		})
		testing.expect(t, heard, "the line came back")
	}
}

// A run of two who move, jump and fire over a bad line, as one number: every packet, when
// it came and what became of it, and where the server had them each tick.
@(private = "file")
run_hash :: proc(t: ^testing.T, seed: u64, loc := #caller_location) -> (sum: u64, packets: int) {
	lab := lab_open(t, BAD_LINE, seed, loc = loc)
	defer lab_close(lab)
	a, b := lab_join(lab, "John"), lab_join(lab, "Kate")
	testing.expect(t, lab_enter(lab, a, 1) && lab_enter(lab, b, 2), "both in")
	keys := game.Rng{seed}
	shots, moved := 0, false
	began := [2]utils.Vec2{server_of(lab, a).body.pos, server_of(lab, b).body.pos}
	add :: proc(sum: ^u64, v: $T) {
		v := v
		sum^ = hash.fnv64a(([^]u8)(&v)[:size_of(T)], sum^)
	}
	sum = 0xcbf29ce484222325
	choices := [?]game.Buttons{{.Right}, {.Left}, {.Jump}, {.Fire}, {.Right, .Fire}, {.Jet}, {.Crouch}}
	for tick in 0 ..< 600 {
		if tick % 15 == 0 {
			for c in ([?]^Lab_Client{a, b}) {
				c.buttons = choices[game.rng_below(&keys, len(choices))]
				c.aim = {f32(game.rng_below(&keys, 1000)) - 500, f32(game.rng_below(&keys, 1000)) - 500}
			}
		}
		lab_tick(lab)
		for &bullet in lab.sv.game.world.bullets do shots += int(bullet.active)
		for c, i in ([?]^Lab_Client{a, b}) do moved ||= utils.length(server_of(lab, c).body.pos - began[i]) > 50
		for &s in lab.sv.game.world.soldiers do add(&sum, s.body.pos)
	}
	testing.expectf(t, shots > 0 && moved, "they ran and fired (%d, %v)", shots, moved)
	for p in lab.net.packets {
		add(&sum, p.sent)
		add(&sum, p.came)
		add(&sum, p.fate)
		sum = hash.fnv64a(p.data, sum)
	}
	return sum, len(lab.net.packets)
}

@(test)
r02_same_seed_same_packets :: proc(t: ^testing.T) {
	first, packets := run_hash(t, SEED)
	again, _ := run_hash(t, SEED)
	other, _ := run_hash(t, SEED + 1)
	testing.expect(t, packets > 2000, "a run with something in it")
	testing.expect_value(t, again, first)
	testing.expect(t, other != first, "another seed is another run")
}
