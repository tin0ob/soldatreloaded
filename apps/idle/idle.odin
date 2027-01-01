package idle

import rl "vendor:raylib"

// A tool's window drawn only when there is something new to draw. Everything in it is drawn
// anew each frame, so a window left alone at 60 frames a second keeps the GPU busy with the
// same picture; and the game beside it wants the GPU.
//
//	for !rl.WindowShouldClose() {
//		if !idle.due(&idler, playing) do continue
//		// the frame, to EndDrawing
//	}

SETTLE :: 3 // frames drawn after a change: what one frame finds out, the next may show

Idler :: struct {
	left:  int, // frames still to draw
	drawn: f64, // when the last was
	begun: bool,
}

// Whether to draw a frame now: the player did something, `changed` says so, or none was for
// `every` seconds (for what moves by itself, a caret, and a window uncovered). If not, a
// 60th of a second has been waited and the window's input read.
due :: proc(i: ^Idler, changed: bool, every := 1.0) -> bool {
	now := rl.GetTime()
	if changed || !i.begun || input() do i.left = SETTLE
	else if now - i.drawn >= every do i.left = max(i.left, 1)
	i.begun = true
	if i.left > 0 {
		i.left -= 1
		i.drawn = now
		return true
	}
	rl.WaitTime(1.0 / 60)
	rl.PollInputEvents()
	return false
}

// Whether the last reading of the input has anything. It takes nothing from it, so the frame
// drawn for it still finds it all.
@(private)
input :: proc() -> bool {
	if rl.GetMouseDelta() != {} || rl.GetMouseWheelMove() != 0 || rl.IsWindowResized() do return true
	for button in rl.MouseButton do if rl.IsMouseButtonDown(button) || rl.IsMouseButtonReleased(button) do return true
	for key in rl.KeyboardKey do if key != .KEY_NULL && (rl.IsKeyDown(key) || rl.IsKeyReleased(key)) do return true
	return false
}
