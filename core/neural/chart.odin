package neural

import "core:math"
import "core:slice"
import "core:sync"

import res "../resources"
import "../utils"

// A map as the bots know it: which of it is solid, on a grid; how far every part is from
// the solid; and the way from anywhere to a goal. Made from the map alone, so any map
// will do, with or without waypoints. A goal's way is worked out when it is first asked
// for and kept, so a chart may be shared by many games on many threads.

CELL :: 16          // units a cell
GOAL_CELLS :: 4     // goals this near each other share a way
RAY_LENGTH :: 480   // units a feeler reaches
FAR :: f32(1e9)

Chart :: struct {
	low:       utils.Vec2, // the corner of cell 0, 0
	w, h:      int,
	solid:     []bool,     // a soldier can't be there
	stops:     []bool,     // a shot can't
	deadly:    []bool,
	clearance: []f32,      // units to the nearest solid
	height:    []f32,      // units down to the ground
	ways:      map[int]^Way, // by goal
	lock:      sync.Mutex,
}

// The cost, in units run on the flat, from every cell to a goal.
Way :: struct {
	goal: utils.Vec2,
	cost: []f32,
}

chart_make :: proc(m: ^res.Poly_Map) -> ^Chart {
	c := new(Chart)
	low, high := utils.Vec2{FAR, FAR}, utils.Vec2{-FAR, -FAR}
	for polygon in m.polygons do for v in polygon.vertices {
		low = {min(low.x, v.x), min(low.y, v.y)}
		high = {max(high.x, v.x), max(high.y, v.y)}
	}
	bound := f32(m.sector_reach * m.sector_size - 50)
	low = {max(low.x, -bound), max(low.y - 200, -bound)}
	high = {min(high.x, bound), min(high.y, bound)}
	c.low = low
	c.w = max(int((high.x - low.x) / CELL) + 1, 1)
	c.h = max(int((high.y - low.y) / CELL) + 1, 1)
	n := c.w * c.h
	c.solid, c.stops, c.deadly = make([]bool, n), make([]bool, n), make([]bool, n)
	c.clearance, c.height = make([]f32, n), make([]f32, n)
	SAMPLES :: [5]utils.Vec2{{0.5, 0.5}, {0.2, 0.2}, {0.8, 0.2}, {0.2, 0.8}, {0.8, 0.8}}
	for y in 0 ..< c.h do for x in 0 ..< c.w {
		solid, stops := 0, 0
		at := y * c.w + x
		for sample in SAMPLES {
			p := c.low + (utils.Vec2{f32(x), f32(y)} + sample) * CELL
			is_solid, is_stop := false, false
			for index in res.polygons_near(m, p) {
				polygon := &m.polygons[index]
				if !res.point_in_polygon(p, polygon) do continue
				#partial switch polygon.type {
				case .Doesnt, .Background, .Background_Transition, .Only_Flaggers, .Not_Flaggers, .Non_Flagger_Collides,
				     .Red_Player, .Blue_Player, .Yellow_Player, .Green_Player, .Red_Bullets, .Blue_Bullets, .Yellow_Bullets, .Green_Bullets:
				case .Only_Bullets: is_stop = true
				case .Only_Player:  is_solid = true
				case .Deadly, .Bloody_Deadly, .Hurts, .Lava, .Explodes:
					is_solid, is_stop = true, true
					c.deadly[at] = true
				case:
					is_solid, is_stop = true, true
				}
			}
			solid += int(is_solid)
			stops += int(is_stop)
		}
		c.solid[at] = solid >= 2
		c.stops[at] = stops >= 2
	}
	// the clearance, by two sweeps
	for solid, i in c.solid do c.clearance[i] = 0 if solid else FAR
	relax :: proc(c: ^Chart, x, y, dx, dy: int) {
		if x + dx < 0 || x + dx >= c.w || y + dy < 0 || y + dy >= c.h do return
		step: f32 = CELL if dx == 0 || dy == 0 else CELL * 1.41421
		at := &c.clearance[y * c.w + x]
		at^ = min(at^, c.clearance[(y + dy) * c.w + x + dx] + step)
	}
	for y in 0 ..< c.h do for x in 0 ..< c.w {
		relax(c, x, y, -1, 0); relax(c, x, y, 0, -1); relax(c, x, y, -1, -1); relax(c, x, y, 1, -1)
	}
	for y := c.h - 1; y >= 0; y -= 1 do for x := c.w - 1; x >= 0; x -= 1 {
		relax(c, x, y, 1, 0); relax(c, x, y, 0, 1); relax(c, x, y, 1, 1); relax(c, x, y, -1, 1)
	}
	for x in 0 ..< c.w {
		down := f32(600)
		for y := c.h - 1; y >= 0; y -= 1 {
			at := y * c.w + x
			down = 0 if c.solid[at] else min(down + CELL, 600)
			if c.deadly[at] do down = 600 // no ground to stand on
			c.height[at] = down
		}
	}
	return c
}

chart_destroy :: proc(c: ^Chart) {
	for _, way in c.ways {
		delete(way.cost)
		free(way)
	}
	delete(c.ways)
	delete(c.solid); delete(c.stops); delete(c.deadly); delete(c.clearance); delete(c.height)
	free(c)
}

// The ways let go of, once there are more than `most`: goals that move leave many. Not
// while another thread may be on one.
ways_trim :: proc(c: ^Chart, most: int) {
	if len(c.ways) <= most do return
	for _, way in c.ways {
		delete(way.cost)
		free(way)
	}
	clear(&c.ways)
}

cell_of :: proc(c: ^Chart, p: utils.Vec2) -> (x, y: int) {
	return clamp(int((p.x - c.low.x) / CELL), 0, c.w - 1), clamp(int((p.y - c.low.y) / CELL), 0, c.h - 1)
}

cell_middle :: proc(c: ^Chart, x, y: int) -> utils.Vec2 {
	return c.low + {(f32(x) + 0.5) * CELL, (f32(y) + 0.5) * CELL}
}

// How far a feeler goes from `from` along `dir` (of length 1) until something stops it, at
// most RAY_LENGTH.
feel :: proc(c: ^Chart, from, dir: utils.Vec2) -> f32 {
	p := (from - c.low) / CELL
	for step := f32(0); step < RAY_LENGTH / CELL; step += 0.5 {
		q := p + dir * step
		x, y := int(math.floor(q.x)), int(math.floor(q.y))
		if x < 0 || y < 0 || x >= c.w || y >= c.h do return step * CELL
		if c.solid[y * c.w + x] do return step * CELL
	}
	return RAY_LENGTH
}

// The nearest open cell to a point, within a few cells; its own if there is none.
@(private = "file")
open_near :: proc(c: ^Chart, p: utils.Vec2) -> (bx, by: int) {
	x, y := cell_of(c, p)
	bx, by = x, y
	best := FAR
	for dy in -4 ..= 4 do for dx in -4 ..= 4 {
		cx, cy := x + dx, y + dy
		if cx < 0 || cy < 0 || cx >= c.w || cy >= c.h || c.solid[cy * c.w + cx] do continue
		if d := f32(dx * dx + dy * dy); d < best do best, bx, by = d, cx, cy
	}
	return
}

NEIGHBOURS := [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}

// What the step from a cell to its neighbour costs a soldier: up is dear, and dearer the
// farther the ground, as the jets run out; along a deadly thing dearer still.
@(private = "file")
step_cost :: proc(c: ^Chart, from, to, dx, dy: int) -> f32 {
	length: f32 = CELL if dx == 0 || dy == 0 else CELL * 1.41421
	cost := length
	if dy < 0 do cost *= 1.4 + min(c.height[to] / 150, 3)
	else if dy == 0 && c.height[to] > 100 do cost *= 1.3
	if c.clearance[to] < 1.5 * CELL && dy != 0 do cost *= 1.15
	return cost
}

// The way to `goal` from everywhere.
way_to :: proc(c: ^Chart, goal: utils.Vec2) -> ^Way {
	gx, gy := cell_of(c, goal)
	key := (gy / GOAL_CELLS) * c.w + gx / GOAL_CELLS
	sync.mutex_lock(&c.lock)
	defer sync.mutex_unlock(&c.lock)
	if way, known := c.ways[key]; known do return way

	way := new(Way)
	way.goal = goal
	way.cost = make([]f32, c.w * c.h)
	slice.fill(way.cost, FAR)
	sx, sy := open_near(c, goal)
	// Dijkstra from the goal back, in buckets a quarter cell wide
	BUCKETS :: 64
	WIDTH :: f32(CELL) / 4
	buckets: [BUCKETS][dynamic]i32
	defer for b in buckets do delete(b)
	start := sy * c.w + sx
	way.cost[start] = 0
	append(&buckets[0], i32(start))
	waiting := 1
	for level := 0; waiting > 0; level += 1 {
		bucket := &buckets[level % BUCKETS]
		for len(bucket) > 0 {
			at := int(pop(bucket))
			waiting -= 1
			cost := way.cost[at]
			if int(cost / WIDTH) != level do continue // since reached cheaper
			x, y := at % c.w, at / c.w
			for d in NEIGHBOURS {
				nx, ny := x + d.x, y + d.y
				if nx < 0 || ny < 0 || nx >= c.w || ny >= c.h do continue
				next := ny * c.w + nx
				if c.solid[next] do continue
				if d.x != 0 && d.y != 0 && (c.solid[y * c.w + nx] || c.solid[ny * c.w + x]) do continue
				reached := cost + step_cost(c, next, at, -d.x, -d.y) // walked from next to here
				if reached < way.cost[next] - 0.01 {
					way.cost[next] = reached
					append(&buckets[int(reached / WIDTH) % BUCKETS], i32(next))
					waiting += 1
				}
			}
		}
	}
	c.ways[key] = way
	return way
}

// The cost from a point, FAR if there is no way.
way_cost :: proc(c: ^Chart, way: ^Way, from: utils.Vec2) -> f32 {
	x, y := open_near(c, from)
	return way.cost[y * c.w + x]
}

// Along the way from a point: where it leads after `near` cells and after `far`.
way_ahead :: proc(c: ^Chart, way: ^Way, from: utils.Vec2, near, far: int) -> (cost: f32, a, b: utils.Vec2) {
	x, y := open_near(c, from)
	cost = way.cost[y * c.w + x]
	a, b = from, from
	if cost >= FAR do return
	for step in 1 ..= far {
		best, bx, by := FAR, x, y
		for d in NEIGHBOURS {
			nx, ny := x + d.x, y + d.y
			if nx < 0 || ny < 0 || nx >= c.w || ny >= c.h do continue
			if d.x != 0 && d.y != 0 && (c.solid[y * c.w + nx] || c.solid[ny * c.w + x]) do continue
			reached := way.cost[ny * c.w + nx]
			if reached >= FAR do continue
			if total := reached + step_cost(c, y * c.w + x, ny * c.w + nx, d.x, d.y); total < best do best, bx, by = total, nx, ny
		}
		if way.cost[by * c.w + bx] >= way.cost[y * c.w + x] do break // there
		x, y = bx, by
		if step == near do a = cell_middle(c, x, y)
		b = cell_middle(c, x, y)
	}
	if a == from do a = b
	return
}
