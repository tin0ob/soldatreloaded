package netplay

import "core:fmt"
import "core:slice"
import "core:strings"

import "../../core/bots"
import "../../core/game"
import res "../../core/resources"
import "../../core/utils"

// What is played and on what lines: kept in assets/netplay.config.mjson, written as a
// session starts and as the window closes.

SETUP_FILE :: "netplay.config.mjson"
SETUP_HEADER :: `// The netplay's (apps/netplay): a game on this machine against neural bots, everyone on a
// line of their own. Its window writes this file whole.
`

MAX_SEATS :: 16 // me and the bots
ME :: 0         // my seat

// A player's line to the server and back.
Line_Settings :: struct {
	ping:       i32 `jsoncomment:"milliseconds there and back"`,
	jitter:     i32 `jsoncomment:"milliseconds the ping goes over that at most, at random; packets stay in order"`,
	loss:       i32 `jsoncomment:"percent of the packets lost, each way"`,
	drop_for:   i32 `jsoncomment:"milliseconds nothing gets through, either way, every drop_every seconds; 0 for never"`,
	drop_every: i32 `jsoncomment:"seconds from one drop to the next"`,
}

Seat :: struct {
	name:      string `jsoncomment:"a bot's of data/bots"`,
	team:      res.Team `jsoncomment:"1 alpha, 2 bravo"`,
	primary:   res.Weapon `jsoncomment:"punch for another of the allowed ones every life"`,
	secondary: res.Weapon `jsoncomment:"likewise"`,
	line:      Line_Settings,
}

Setup :: struct {
	map_name:   string,
	guns:       res.Gun_Settings `jsoncomment:"the weapons allowed"`,
	shuriken:   bool,
	difficulty: i32 `jsoncomment:"the bots': 300 stupid, 200 poor, 100 normal, 50 hard, 10 impossible"`,
	me:         Line_Settings `jsoncomment:"my line"`,
	before:     i32 `jsoncomment:"seconds kept of the game before a moment marked in it"`,
	after:      i32 `jsoncomment:"and after"`,
	bots:       []Seat,
}

PRIMARIES :: [?]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Steyr_AUG, .Spas12, .Ruger77, .M79, .Barrett, .Minimi, .Minigun}
SECONDARIES :: [?]res.Weapon{.USSOCOM, .Knife, .Chainsaw, .LAW, .Shuriken}
ANY :: res.Weapon.Punch // as a bot's: another every life

@(rodata)
GUN_NAMES := #partial [res.Weapon]string {
	.Punch         = "Random",
	.Desert_Eagles = "Eagles",
	.MP5           = "MP5",
	.AK74          = "AK-74",
	.Steyr_AUG     = "Steyr",
	.Spas12        = "Spas-12",
	.Ruger77       = "Ruger 77",
	.M79           = "M79",
	.Barrett       = "Barrett",
	.Minimi        = "Minimi",
	.Minigun       = "Minigun",
	.USSOCOM       = "USSOCOM",
	.Knife         = "Knife",
	.Chainsaw      = "Chainsaw",
	.LAW           = "LAW",
	.Shuriken      = "Shuriken",
}

@(rodata)
FIRST_BOTS := [?]Seat {
	{"Dutch", .Alpha, .AK74, .USSOCOM, {60, 5, 0, 0, 5}},
	{"Blain", .Bravo, .Minigun, .USSOCOM, {30, 0, 0, 0, 5}},
	{"Sniper", .Bravo, .Barrett, .USSOCOM, {150, 10, 0, 0, 5}},
	{"Poncho", .Bravo, ANY, ANY, {120, 20, 2, 100, 5}},
}

setup_default :: proc() -> Setup {
	return {
		map_name   = "ctf_Ash",
		guns       = res.ALL_GUNS,
		shuriken   = true,
		difficulty = bots.DIFFICULTY_NORMAL,
		me         = {ping = 100, drop_every = 5},
		before     = 10,
		after      = 10,
		bots       = FIRST_BOTS[:],
	}
}

setup_load :: proc(path := SETUP_FILE) -> Setup {
	s := setup_default()
	res.config_read(path, &s, context.allocator)
	if len(s.bots) > MAX_SEATS - 1 do s.bots = s.bots[:MAX_SEATS - 1]
	s.bots = slice.clone(s.bots) // the first ones aren't to be written to
	line_hold(&s.me)
	s.before = clamp(s.before, 1, MOMENT_MOST)
	s.after = clamp(s.after, 0, MOMENT_MOST)
	for &seat in s.bots {
		line_hold(&seat.line)
		if seat.team != .Alpha do seat.team = .Bravo
	}
	return s
}

setup_save :: proc(s: ^Setup, path := SETUP_FILE) -> bool {
	return res.config_write(path, s, SETUP_HEADER)
}

PING_MOST :: 500
JITTER_MOST :: 200
LOSS_MOST :: 50
DROP_FOR_MOST :: 3000
DROP_EVERY_MOST :: 60
MOMENT_MOST :: 30

// A line as a file has it, held to what the window sets.
@(private = "file")
line_hold :: proc(l: ^Line_Settings) {
	l.ping = clamp(l.ping, 0, PING_MOST)
	l.jitter = clamp(l.jitter, 0, JITTER_MOST)
	l.loss = clamp(l.loss, 0, LOSS_MOST)
	l.drop_for = clamp(l.drop_for, 0, DROP_FOR_MOST)
	l.drop_every = clamp(l.drop_every, 1, DROP_EVERY_MOST)
}

// The line in words: "150 ms +10, 2% lost, 100 ms out / 5 s".
line_said :: proc(l: Line_Settings) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d ms", l.ping)
	if l.jitter > 0 do fmt.sbprintf(&b, " +%d", l.jitter)
	if l.loss > 0 do fmt.sbprintf(&b, ", %d%% lost", l.loss)
	if l.drop_for > 0 do fmt.sbprintf(&b, ", %d ms out / %d s", l.drop_for, l.drop_every)
	return strings.to_string(b)
}

// The weapons the setup doesn't allow.
setup_off :: proc(guns: res.Gun_Settings, shuriken: bool) -> res.Weapon_Set {
	off := res.guns_off(guns)
	if !shuriken do off += {.Shuriken}
	return off
}

// What a bot asked to carry `asked` gets: that if it is allowed, else one of `from` that
// is, at random; the fists where none is.
gun_pick :: proc(asked: res.Weapon, from: []res.Weapon, off: res.Weapon_Set, rng: ^game.Rng) -> res.Weapon {
	if asked != ANY && asked not_in off do return asked
	allowed := make([dynamic]res.Weapon, context.temp_allocator)
	for gun in from do if gun not_in off do append(&allowed, gun)
	if len(allowed) == 0 do return .Punch
	return allowed[game.rng_below(rng, len(allowed))]
}

// The profile named `name`; the first where none is.
profile_named :: proc(profiles: []res.Bot_Profile, name: string) -> int {
	for &p, i in profiles do if strings.equal_fold(utils.short_string_text(&p.name), name) do return i
	return 0
}
