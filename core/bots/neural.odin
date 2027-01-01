package bots

import "core:log"
import "core:math"
import "core:os"

import "../game"
import "../neural"
import "../utils"

// The bots that learned to play (core/neural), in place of the original's thinking: with
// Settings.neural, and on a map with both flags, which is all they learned. Elsewhere, or
// with no network to be read, the original's play as ever.

// How unsteady a bot's hand is by the difficulty: the network plays as well as it can at
// the hardest, and lower down its aim wanders, in radians (a standard deviation).
@(private = "file")
SWAY := [?]struct {
	difficulty, sway: f32,
}{{10, 0}, {50, 0.04}, {100, 0.09}, {200, 0.18}, {300, 0.5}}
WAYS_KEPT :: 100
SWAY_KEPT :: 0.85 // of it from one thought to the next

NEURAL_FILE :: "bots/neural.net" // under the data directory
RACER_FILE :: "bots/racer.net" // the small one that looking ahead goes by; without it they don't

// Up to which difficulty they try their next moves in their heads first (core/neural's
// look.odin), and up to which they step out of the way of shots by it.
LOOKS_TO, DODGES_TO :: 100, 50
LOOK_TRIES :: 12

Neural :: struct {
	net:   neural.Net,
	racer: neural.Net,
	look:  ^neural.Look, // nil where they don't
	chart: ^neural.Chart, // the round's map; nil until first asked for
	flags: bool,          // it has both
	minds: [game.MAX_PLAYERS]neural.Mind,
	sway:  [game.MAX_PLAYERS]f32, // how far off its hand is, in radians
}

// The network of `data_dir`, for bots with Settings.neural. False if there is none to
// use, said in the log.
@(private)
neural_load :: proc(b: ^Bots, data_dir: string) -> bool {
	net := net_read(data_dir, NEURAL_FILE) or_return
	b.neural = new(Neural)
	b.neural.net = net
	if b.settings.difficulty > LOOKS_TO do return true
	if racer, ok := net_read(data_dir, RACER_FILE); ok {
		b.neural.racer = racer
		b.neural.look = neural.look_make(racer, LOOK_TRIES)
		b.neural.look.dodges = b.settings.difficulty <= DODGES_TO
	}
	return true
}

@(private = "file")
net_read :: proc(data_dir, file: string) -> (net: neural.Net, ok: bool) {
	path := utils.temp_path(data_dir, file)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		log.warnf("the neural bots go without %s: it can't be read (%v)", path, read_err)
		return
	}
	err: neural.Net_Error
	if net, err = neural.net_load(data); err != .None {
		log.warnf("the neural bots go without %s: it isn't theirs (%v)", path, err)
		return
	}
	return net, true
}

bots_destroy :: proc(b: ^Bots) {
	if b.neural == nil do return
	neural.net_destroy(&b.neural.net)
	if b.neural.look != nil {
		neural.look_destroy(b.neural.look)
		neural.net_destroy(&b.neural.racer)
	}
	if b.neural.chart != nil do neural.chart_destroy(b.neural.chart)
	free(b.neural)
	b.neural = nil
}

// A new round may be on another map.
@(private)
neural_new_round :: proc(n: ^Neural) {
	if n.chart != nil do neural.chart_destroy(n.chart)
	n.chart, n.flags, n.minds = nil, false, {}
}

// Whether the bots think with the network here; the map charted if it isn't yet.
@(private)
neural_plays :: proc(b: ^Bots, g: ^game.Game) -> bool {
	n := b.neural
	if n == nil do return false
	if n.chart == nil {
		n.chart = neural.chart_make(&g.polymap)
		n.flags = neural.flag_of(&g.world, .Alpha) != nil && neural.flag_of(&g.world, .Bravo) != nil
	}
	return n.flags
}

// A bot's command by the network: thought anew every THINK_TICKS, the bots by turns.
@(private)
neural_command :: proc(b: ^Bots, br: ^Brain, g: ^game.Game, me: game.Soldier_Id) -> game.Command {
	n := b.neural
	mind := &n.minds[me]
	if (g.world.tick + u32(me)) % neural.THINK_TICKS == 0 {
		neural.ways_trim(n.chart, WAYS_KEPT)
		senses: [neural.SENSES]f32
		neural.sense(mind, n.chart, g, me, senses[:])
		logits: [neural.CHOICES]f32
		neural.net_think(&n.net, senses[:], &logits)
		sway_on(&n.sway[me], sway_of(b.settings.difficulty), &br.rng)
		choice := neural.net_draw(&logits, &br.rng)
		if n.look != nil do choice = neural.look_ahead(n.look, n.chart, g, mind, me, choice, &br.rng)
		neural.choose(mind, g, me, choice, n.sway[me])
	}
	return neural.command(mind, g, me)
}

@(private = "file")
sway_of :: proc(difficulty: i32) -> f32 {
	d := f32(difficulty)
	for at, i in SWAY do if d <= at.difficulty {
		if i == 0 do return at.sway
		before := SWAY[i - 1]
		return math.lerp(before.sway, at.sway, (d - before.difficulty) / (at.difficulty - before.difficulty))
	}
	return SWAY[len(SWAY) - 1].sway
}

@(private = "file")
sway_on :: proc(sway: ^f32, size: f32, rng: ^game.Rng) {
	push: f32 // of about a standard deviation of 1
	for _ in 0 ..< 12 do push += f32(game.rng_below(rng, 1000)) / 1000
	sway^ = sway^ * SWAY_KEPT + (push - 6) * size * math.sqrt(f32(1 - SWAY_KEPT * SWAY_KEPT))
}
