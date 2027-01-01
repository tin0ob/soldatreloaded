package match

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"

import rl "vendor:raylib"

import "../../../core/nettrace"
import "../../../core/utils"
import "../hud"

// The netplay's ear in the game it opened (-nettrace:<port>, apps/netplay): told how I have
// the world after each of my ticks, and when I mark a moment with TAP_KEY, which it then
// keeps for the netview. A game started any other way does none of it.

TAP_KEY :: rl.KeyboardKey.F8 // in a demo another speed, but there is no marking one

@(private = "file")
TAP_RETRY :: 5 * time.Second // before the netplay is looked for again

@(private = "file")
ear: struct {
	port:    int, // 0 for none
	tap:     nettrace.Tap,
	sampler: nettrace.Sampler,
	tried:   time.Tick,
}

tap_arg :: proc(args: []string) {
	for arg in args do if strings.has_prefix(arg, "-nettrace:") do ear.port = strconv.parse_int(arg[len("-nettrace:"):], 10) or_else 0
}

// After my tick on a server.
@(private = "package")
tap_tick :: proc(match: ^Match) {
	if ear.port == 0 do return
	if !ear.tap.open {
		if ear.tried != {} && time.tick_since(ear.tried) < TAP_RETRY do return
		ear.tried = time.tick_now()
		if !nettrace.tap_join(&ear.tap, ear.port) do return
		nettrace.sampler_destroy(&ear.sampler) // from a whole world again
	}
	n := match.line
	at := nettrace.client_at(&n.stream, n.link.peer, n.slot, match.game)
	nettrace.tap_send(&ear.tap, .Sample, nettrace.sample(&ear.sampler, match.game, utils.short_string_text(&n.map_name), time.tick_now()._nsec, &at))
}

// Each frame on a server.
@(private = "package")
tap_frame :: proc(match: ^Match) {
	if ear.port == 0 do return
	if rl.IsKeyPressed(TAP_KEY) {
		now := time.tick_now()._nsec
		if !nettrace.tap_send(&ear.tap, .Mark, mem.ptr_to_bytes(&now)) do hud.console_add(&match.hud.feed, {240, 120, 110, 255}, "The netplay isn't listening: nothing is marked")
	}
	for {
		kind, data := nettrace.tap_take(&ear.tap) or_break
		if kind == .Text do hud.console_add(&match.hud.feed, {255, 208, 92, 255}, string(data))
	}
}
