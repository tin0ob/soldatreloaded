package neural

import "core:math"
import "core:mem"
import "core:simd"

import "../game"

// The network a bot thinks with, as apps/botgym/export.py writes it: two layers of
// `width`, and a number for every choice of every head.

NET_MAGIC :: u32(0x314E4253) // "SBN1"
LANES :: 8
F32s :: #simd[LANES]f32

Net_Header :: struct #packed {
	magic, senses, width, choices: u32,
}

Net :: struct {
	width:       int,
	mean, scale: []f32,
	// by output, a row padded to whole lanes
	weights:     [3][]f32,
	biases:      [3][]f32,
}

Net_Error :: enum {
	None,
	Not_A_Network,
	Other_Senses, // made for bots that sense or choose otherwise than these
	Cut_Short,
}

@(private = "file")
padded :: proc(n: int) -> int {return (n + LANES - 1) / LANES * LANES}

net_load :: proc(data: []byte, allocator := context.allocator) -> (net: Net, err: Net_Error) {
	header: Net_Header
	if len(data) < size_of(header) do return {}, .Not_A_Network
	mem.copy(&header, raw_data(data), size_of(header))
	if header.magic != NET_MAGIC do return {}, .Not_A_Network
	if header.senses != SENSES || header.choices != CHOICES do return {}, .Other_Senses
	width := int(header.width)
	if width <= 0 || width > 4096 do return {}, .Not_A_Network
	ins, outs := [3]int{SENSES, width, width}, [3]int{width, width, CHOICES}
	size := 2 * SENSES
	for k in 0 ..< 3 do size += ins[k] * outs[k] + outs[k]
	if len(data) != size_of(header) + size * size_of(f32) do return {}, .Cut_Short

	rest := data[size_of(header):]
	take :: proc(rest: ^[]byte, into: []f32) {
		mem.copy(raw_data(into), raw_data(rest^), len(into) * size_of(f32))
		rest^ = rest[len(into) * size_of(f32):]
	}
	net.width = width
	net.mean, net.scale = make([]f32, SENSES, allocator), make([]f32, SENSES, allocator)
	take(&rest, net.mean)
	take(&rest, net.scale)
	for k in 0 ..< 3 {
		row := padded(ins[k])
		net.weights[k] = make([]f32, row * outs[k], allocator)
		net.biases[k] = make([]f32, outs[k], allocator)
		for o in 0 ..< outs[k] do take(&rest, net.weights[k][o * row:][:ins[k]])
		take(&rest, net.biases[k])
	}
	return
}

net_destroy :: proc(net: ^Net) {
	delete(net.mean); delete(net.scale)
	for w in net.weights do delete(w)
	for b in net.biases do delete(b)
	net^ = {}
}

@(private = "file")
layer :: proc(weights, biases, x, y: []f32, rectify: bool) {
	row := len(x)
	for &out, o in y {
		w := weights[o * row:][:row]
		sum: F32s
		for i := 0; i < row; i += LANES {
			a := intrinsics_load(&w[i])
			b := intrinsics_load(&x[i])
			sum += a * b
		}
		v := simd.reduce_add_ordered(sum) + biases[o]
		out = max(v, 0) if rectify else v
	}
	intrinsics_load :: #force_inline proc(p: ^f32) -> F32s {
		v: F32s
		mem.copy_non_overlapping(&v, p, size_of(v))
		return v
	}
}

// How much the network is for each choice.
net_think :: proc(net: ^Net, senses: []f32, out: ^[CHOICES]f32) {
	x := make([]f32, padded(SENSES), context.temp_allocator)
	a := make([]f32, padded(net.width), context.temp_allocator)
	b := make([]f32, padded(net.width), context.temp_allocator)
	for v, i in senses do x[i] = clamp((v - net.mean[i]) * net.scale[i], -6, 6)
	layer(net.weights[0], net.biases[0], x, a[:net.width], true)
	layer(net.weights[1], net.biases[1], a, b[:net.width], true)
	layer(net.weights[2], net.biases[2], b, out[:], false)
}

// One choice a head, by the network's odds.
net_draw :: proc(logits: ^[CHOICES]f32, rng: ^game.Rng) -> (choice: Choice) {
	at := 0
	sizes := HEAD_SIZES
	for head in Head {
		part := logits[at:][:sizes[head]]
		at += sizes[head]
		best := -FAR
		for v, i in part {
			// the greatest of the odds and a Gumbel each is a draw by the odds
			u := (f32(game.rng_below(rng, 1 << 23)) + 0.5) / (1 << 23)
			if g := v - math.ln(-math.ln(u)); g > best do best, choice[head] = g, i32(i)
		}
	}
	return
}
