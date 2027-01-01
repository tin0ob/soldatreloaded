package network

@(require) import "../utils" // only a generic proc uses it: a program that never calls that would fail -vet

// Sending and receiving by protocol. The current wire (NMS) is what the rest of this
// package already does; Mach builds v0.14.0's layouts and wraps current-only messages
// in extension packets for this tree's client.

// Build one message for `protocol`, into `buf`. `extended` says the Mach peer is this
// tree's client (a v0.14.0 client gets only the old layouts). `routine` is the current
// message routine and is used for NMS and for wrapped extensions.
protocol_build_message :: proc(
	protocol: Protocol,
	extended: bool,
	buf: []u8,
	kind: Msg_Kind,
	routine: proc(b: ^Buffer, m: ^$M),
	m: ^M,
) -> []u8 {
	switch protocol {
	case .NMS:
		return build(buf, kind, routine, m)
	case .Mach:
		if kind <= .Map_Art && kind != .Invalid {
			if extended && kind == .Chat {
				// The old Chat has no sender name; this tree's client takes the current
				// Chat whole, in an extension packet instead.
				inner: [MTU]u8
				bytes := build(inner[:], kind, routine, m)
				if bytes == nil do return nil
				return mach_wrap_extension(buf, bytes)
			}
			return mach_build_message(buf, kind, rawptr(m), extended)
		}
		if !extended do return nil
		inner: [MTU]u8
		bytes := build(inner[:], kind, routine, m)
		if bytes == nil do return nil
		return mach_wrap_extension(buf, bytes)
	}
	return nil
}

// One message to a peer, chosen by `protocol` and whether the peer is this tree's Mach
// client (`extended`). False if it couldn't be built or queued (or if a Mach extension
// would go to a v0.14.0 client, which can't read it).
protocol_send_message :: proc(
	protocol: Protocol,
	extended: bool,
	peer: Peer,
	kind: Msg_Kind,
	routine: proc(b: ^Buffer, m: ^$M),
	m: ^M,
	streams := false,
) -> bool {
	if protocol == .NMS do return net_send_message(peer, kind, routine, m)
	// Mach.
	if kind <= .Map_Art && kind != .Invalid {
		if extended && kind == .Chat {
			inner: [MTU - 1]u8
			bytes := build(inner[:], kind, routine, m)
			if bytes == nil do return false
			out: [MTU]u8
			wrapped := mach_wrap_extension(out[:], bytes)
			if wrapped == nil do return false
			return net_send_reliable(peer, wrapped, kind in RELIABLE)
		}
		buf: [MTU]u8
		bytes := mach_build_message(buf[:], kind, rawptr(m), extended)
		if bytes == nil do return false
		ok := net_send_reliable(peer, bytes, kind in RELIABLE)
		if ok && extended && kind == .Map {
			// The current Map's extra fields, after the old Map it extends.
			inner: [MTU - 1]u8
			// The extension's hostname is this tree's stream-capability marker: the old
			// client ignores it, and current clients use it to pick the stream format
			// this server's Hello recognized. Only a peer whose streams are current gets
			// it; the old Map above always has the real hostname.
			map_msg := (^Msg_Map)(rawptr(m))^
			if streams do utils.short_string_set(&map_msg.hostname, MACH_EXT_STREAMS_MARKER)
			nms := build(inner[:], .Mach_Map_Info, msg_map, &map_msg)
			if nms != nil {
				out: [MTU]u8
				wrapped := mach_wrap_extension(out[:], nms)
				if wrapped != nil do net_send_reliable(peer, wrapped, true)
			}
		}
		return ok
	}
	if !extended do return false
	inner: [MTU - 1]u8
	bytes := build(inner[:], kind, routine, m)
	if bytes == nil do return false
	out: [MTU]u8
	wrapped := mach_wrap_extension(out[:], bytes)
	if wrapped == nil do return false
	return net_send_reliable(peer, wrapped, kind in RELIABLE)
}

// Sends bytes already built for the link's protocol (the streams).
protocol_send_raw :: proc(protocol: Protocol, peer: Peer, kind: Msg_Kind, bytes: []u8) -> bool {
	if protocol == .NMS do return net_send(peer, kind, bytes)
	reliable := kind in RELIABLE
	return net_send_reliable(peer, bytes, reliable)
}
