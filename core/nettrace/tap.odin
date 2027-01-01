package nettrace

import "core:mem"
import "core:net"
import "core:time"

// The line between the game and the netplay that opened it (-nettrace:<port>), on this
// machine alone: the game says how it has the world after every tick (live.odin) and when
// its player marks a moment, and is told what came of that. One end of it, either side's.
// Neither ever waits long for the other: a line that stalls is let go of.

Tap_Kind :: enum u32 {
	Hello,  // the game's first: its layout, u64, which has to be the netplay's
	Sample, // a tick of the game's
	Mark,   // the player marks the moment, i64
	Text,   // from the netplay, for the player
}

Tap :: struct {
	socket: net.TCP_Socket,
	open:   bool,
	came:   [dynamic]u8,
	read:   int, // of those, handed over
}

@(private = "file")
Tap_Head :: struct {
	kind: Tap_Kind,
	size: u32,
}

@(private = "file")
TAP_WAIT :: 50 * time.Millisecond // for the far end to take what is sent

tap_join :: proc(t: ^Tap, port: int) -> bool {
	socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
	if err != nil do return false
	tap_over(t, socket)
	version := layout()
	return tap_send(t, .Hello, mem.ptr_to_bytes(&version))
}

// The line carried by `socket`, from now.
tap_over :: proc(t: ^Tap, socket: net.TCP_Socket) {
	tap_close(t)
	net.set_blocking(socket, false)
	t.socket, t.open = socket, true
}

tap_close :: proc(t: ^Tap) {
	if t.open do net.close(t.socket)
	delete(t.came)
	t^ = {}
}

// False, and the line closed, if it couldn't be sent.
tap_send :: proc(t: ^Tap, kind: Tap_Kind, data: []u8) -> bool {
	if !t.open do return false
	head := Tap_Head{kind, u32(len(data))}
	began := time.tick_now()
	for part in ([2][]u8{mem.ptr_to_bytes(&head), data}) {
		rest := part
		for len(rest) > 0 {
			sent, err := net.send_tcp(t.socket, rest)
			rest = rest[sent:]
			if err == nil do continue
			if err != .Would_Block || time.tick_since(began) > TAP_WAIT {
				tap_close(t)
				return false
			}
			time.sleep(100 * time.Microsecond)
		}
	}
	return true
}

// The next thing come, if one has whole: its bytes are the line's until the next call.
tap_take :: proc(t: ^Tap) -> (kind: Tap_Kind, data: []u8, ok: bool) {
	if !t.open do return
	for {
		rest := t.came[t.read:]
		if len(rest) >= size_of(Tap_Head) {
			head: Tap_Head
			mem.copy(&head, raw_data(rest), size_of(head))
			if head.kind > max(Tap_Kind) || head.size > SAMPLE_MOST {
				tap_close(t)
				return
			}
			whole := size_of(Tap_Head) + int(head.size)
			if len(rest) >= whole {
				t.read += whole
				return head.kind, rest[size_of(Tap_Head):whole], true
			}
		}
		if t.read > 0 {
			remove_range(&t.came, 0, t.read)
			t.read = 0
		}
		had := len(t.came)
		resize(&t.came, had + 64 * 1024)
		n, err := net.recv_tcp(t.socket, t.came[had:])
		resize(&t.came, had + max(n, 0))
		if err == .Would_Block do return
		if err != nil || n == 0 { // it hung up
			tap_close(t)
			return
		}
	}
}
