package netlab_test

import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/demo"
import "../../apps/client/online"
import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// A client's demo, played back, shows what the client showed: the same soldiers in the same
// places at each tick, and the same blasts, to a unit: it begins from a snapshot in the
// middle of the game, which doesn't say quite all there is of a soldier.
@(test)
r12_demos_play :: proc(t: ^testing.T) {
	lab := lab_open(t, {delay = 6})
	defer lab_close(lab)
	blasts, ok := passing_throw(lab)
	if !lab_expect(lab, ok, "both in") do return
	c := lab.clients[1]
	first := len(lab.frames) - int(c.demo.ticks) // the frame of the demo's first tick
	path := TRACE_DIR + "/r12_demos_play.srdm"
	if !lab_expect(lab, demo.recorder_save(&c.demo, path), "the demo is written") do return

	player: demo.Player
	why, opened := demo.player_open(&player, path)
	if !lab_expect(lab, opened, "the demo opens: %s", why) do return
	defer demo.player_close(&player)
	line := new(online.Line)
	defer free(line)
	online.line_init_extra(line)
	defer online.line_shutdown_extra(line)
	online.line_play(line, game.Soldier_Id(player.header.slot))
	world := new(game.Game)
	defer free(world)
	if !lab_expect(lab, game.game_init(world, game.DEFAULT_GAME_SETTINGS, authority = false), "a world") do return
	defer game.game_destroy(world)

	made, off := false, 0
	blast: Maybe(Blast)
	records: for {
		switch record in demo.player_next(&player) {
		case []u8:
			online.line_feed(line, world if made else nil, record)
		case demo.Frame:
			if online.line_take_map(line) do made = world_make(line, world)
		case ^demo.Tick: // as match.online_step and demo_apply_self
			line.stream.view_at = record.view
			online.line_begin_tick(line, world, 0)
			commands := commands_of_others(line, world)
			commands[line.slot] = record.command
			game.game_tick(world, &commands)
			me := &world.world.soldiers[line.slot]
			if record.present && me.active {
				me.loadout = record.self.loadout
				me.aim.hit_spray = record.self.aim.hit_spray
				if record.self.vitals.life == me.vitals.life do net.soldier_take_owned(world.resources.animations, me, &record.self)
			}
			frame := first + int(player.tick) - 1
			was := &lab.frames[frame].clients[1]
			for &s, i in world.world.soldiers do if s.active != was.soldiers[i].active || s.active && utils.length(s.body.pos - was.soldiers[i].pos) > 1 do off += 1
			for event in sa.slice(&world.output.events) {
				if x, is := event.(game.Explosion); is && blast == nil do blast = Blast{frame + 1, x.pos}
			}
			free_all(context.temp_allocator)
		case nil:
			break records
		}
	}
	lab_expect(lab, player.tick == c.demo.ticks, "all %d ticks play, not %d", c.demo.ticks, player.tick)
	lab_expect(lab, off == 0, "the soldiers are where they were, not elsewhere %d times", off)
	was, _ := blasts[1].?
	now, blasted := blast.?
	lab_expect(lab, blasted && now.tick == was.tick && utils.length(now.pos - was.pos) < 1, "the grenade goes off as it did, %v, not %v", blasts[1], blast)
}
