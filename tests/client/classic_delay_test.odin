package client_test

// Classic mode as Soldat 1.7.1: the soldier aims, the camera leads and the buttons act
// on what the last tick read; the drawn cursor starts each tick where the soldier aims.

import "core:testing"

import "../../apps/client/input"

@(test)
classic_aim_is_where_the_drawn_cursor_starts :: proc(t: ^testing.T) {
	state: input.Input
	input.input_start(&state, {640, 480})
	input.input_tick_begin(&state, true)
	for tick in 0 ..< 5 {
		for _ in 0 ..< 4 do input.input_mouse_motion(&state, {15, 0})
		input.input_tick_begin(&state, true)
		aimed := input.input_aim_cursor(&state, true)
		drawn0 := input.input_cursor_between(&state, 0, true)
		drawn1 := input.input_cursor_between(&state, 1, true)
		testing.expectf(t, aimed == drawn0, "tick %d: aim %v, drawn cursor starts at %v", tick, aimed, drawn0)
		testing.expectf(t, drawn1.x - aimed.x == 60, "tick %d: the newest read is %.1f ahead of the aim, not one tick (60)", tick, drawn1.x - aimed.x)
	}
}

@(test)
classic_buttons_act_a_tick_later :: proc(t: ^testing.T) {
	state: input.Input
	input.input_start(&state, {640, 480})
	// tick 1: fire held and a weapon change pressed this tick
	state.held = {.Fire}
	state.pressed = {.Change}
	c1 := input.input_take_command(&state, 1, {}, classic = true)
	testing.expectf(t, c1.buttons == {}, "classic tick 1 acted at once: %v", c1.buttons)
	// tick 2: fire still held, nothing new pressed: tick 1's read acts now, the press once
	c2 := input.input_take_command(&state, 2, {}, classic = true)
	testing.expectf(t, c2.buttons == {.Fire, .Change}, "classic tick 2: %v", c2.buttons)
	state.held = {}
	c3 := input.input_take_command(&state, 3, {}, classic = true)
	testing.expectf(t, c3.buttons == {.Fire}, "classic tick 3 (tick 2's read: fire, no second change): %v", c3.buttons)
	c4 := input.input_take_command(&state, 4, {}, classic = true)
	testing.expectf(t, c4.buttons == {}, "classic tick 4: %v", c4.buttons)
}

@(test)
nonclassic_unchanged :: proc(t: ^testing.T) {
	state: input.Input
	input.input_start(&state, {640, 480})
	input.input_tick_begin(&state, false)
	state.held = {.Fire}
	state.pressed = {.Change}
	c1 := input.input_take_command(&state, 1, {}, classic = false)
	testing.expectf(t, c1.buttons == {.Fire, .Change}, "non-classic tick 1: %v", c1.buttons)
	input.input_mouse_motion(&state, {15, 0})
	testing.expect_value(t, input.input_aim_cursor(&state, false), state.cursor)
}

@(test)
classic_glide_filter_sees_the_tick_that_acts :: proc(t: ^testing.T) {
	state: input.Input
	input.input_start(&state, {640, 480})
	// read on the ground, acted on in the air: glide roll off still drops the crouch
	state.held = {.Crouch, .Jet, .Left}
	_ = input.input_take_command(&state, 1, {}, glide_roll = false, airborne = false, classic = true)
	c2 := input.input_take_command(&state, 2, {}, glide_roll = false, airborne = true, classic = true)
	testing.expectf(t, .Crouch not_in c2.buttons && .Jet in c2.buttons, "glide filter: %v", c2.buttons)
}

@(test)
classic_toggle_injects_no_stale_buttons :: proc(t: ^testing.T) {
	state: input.Input
	input.input_start(&state, {640, 480})
	state.pressed = {.Throw}
	_ = input.input_take_command(&state, 1, {}, classic = true) // read, held for tick 2
	state.held = {.Fire}
	_ = input.input_take_command(&state, 2, {}, classic = false) // option turned off: acts at once, nothing kept
	state.held = {}
	c3 := input.input_take_command(&state, 3, {}, classic = true) // turned back on
	testing.expectf(t, c3.buttons == {}, "a stale button came back: %v", c3.buttons)
}
