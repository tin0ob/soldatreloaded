# What the network sends, and what could be saved

Notes of 2027-01-01, at `ee5da8c`, on the NMS wire (version 58). Nothing here is built yet.

**Measured** is from the payload benchmark (six players fighting on ctf_Mint, 1836 ticks), with
counters added to a throwaway copy. **Estimate** and **from the code** are not measured.

    odin test tests/benchmark -define:NETLAB_PAYLOAD=true

## Traffic

| | message | with headers | at 60 a second |
|---|---|---|---|
| snapshot, server to one player | 523 B (median 502, 95% under 749, max 1186) | 561 B | 269 kbit/s |
| client state, player to server | 75 B (median 61, max 274) | 113 B | 54 kbit/s |
| voice, per speaker per listener (from the code, 50 a second) | about 644 B | about 682 B | about 273 kbit/s |

- The headers are 38 B a datagram: IP and UDP 28, ENet 10. The benchmark doesn't count them.
- `MTU` is 1200, within ENet's 1400: no message is fragmented.
- Voice is raw 16 kHz 16-bit PCM, 640 B every 20 ms. One speaker costs a listener as much as the
  game does. A relayed frame goes out at once in a datagram of its own, not with the snapshot.

## Where a snapshot's bytes go (measured)

| part | bytes | share |
|---|---|---|
| soldiers' position, velocity and aim, as 32-bit floats | 130.0 | 24.9% |
| delta bits, one per field, changed or not | 97.8 | 18.7% |
| words (shots, shot ends, rulings) | 87.9 | 16.8% |
| things' points and old points | 44.1 | 8.4% |
| things' `timeout`, a 32-bit countdown that changes every tick | 41.9 | 8.0% |
| slot words, 2 bits for each of 32 soldiers and 64 things | 24.0 | 4.6% |
| weapon states: ammo, fire, reload, startup | 23.4 | 4.5% |
| header | 18.6 | 3.6% |
| animations | 16.8 | 3.2% |
| jet fuel | 12.1 | 2.3% |
| the rest | 26.1 | 5.0% |

Across those rows:

- A word is sent **8.2 times** on average (29084 sent for 3542 first sendings), every tick until it
  is acknowledged, at 33 B each. 8 B of that is its number and tick.
- **7.2%** is the receiver's own soldier's owned half, sent back to it.

## What a smaller snapshot is good for

- **Not the ping.** 10% is 52 B, 0.02 ms on a 20 Mbit/s line, where an ocean and back is 80-150 ms.
  Nor the loss: a packet is mostly lost whole, whatever its size.
- **Full servers, perhaps.** A snapshot that doesn't fit in `MTU` holds back the farthest soldiers
  and things, so a smaller one is fresher word of them. **To measure first**: the benchmark with 16
  and 32 players, counting how often they are held back. If that is rare, voice is the one worth
  doing.
- **A high ping makes them bigger**: words are repeated for a whole round trip, about 9 times or more
  at 150 ms, and the base is older, so more fields differ from it.
- **The bill**: 10% is 25 kbit/s a player, 11 MB an hour.

## What to change

In the order to try them. The savings overlap, so they don't add up; all the snapshot ones
together are perhaps 25-35% (a guess).

1. **A thing's expiry tick instead of its countdown** (`timeout`, `core/game/thing.odin`). Up to 8%.
   The client works the countdown out. Mind what sets it again or stops it counting.
2. **One "nothing changed" bit per group of fields** (`fields_serialize`, `core/network/fields.odin`).
   Part of the 18.7%.
3. **Compressed voice** (`msg_voice`, `core/network/message.odin`). With headers, about 3.5x less with
   ADPCM (little code), 6-7x with Opus (a dependency). Estimates. The largest saving whenever
   someone talks.
4. **Smaller words, still resent every tick** (`net_stamped`, `core/network/wire.odin`): the number
   and the tick as short offsets, 8 B of the 33 now. Resending them less often, twice and then once
   a round trip, would save more, 10% or more of a snapshot (estimate), but it is better not done:
   the repeats bring a lost shot a tick later, and without them one lost twice comes a round trip
   later, 150 ms over an ocean.
5. **The receiver's own owned half only when it is used** (`msg_snapshot_body`,
   `core/network/stream.odin`). Up to 7%. The client takes it when placed and while paused, and the
   weapon in hand from it while dead (`stream_client.odin`): those must still be sent. The delta's
   base must not count on a half that wasn't sent.
6. **Smaller headers**: 16-bit ticks and acknowledgements, the base as an offset. About 8 B of 523
   down and 10 B of 75 up (estimate).
7. **Floats packed without loss** (`field_serialize`, `core/network/fields.odin`). See below.

Last, if at all: floats rounded.

### Floats

NMS doesn't pack them: `net_f32` writes the raw 32 bits and `net_vec2` two of those. The delta bit is
for the whole `Vec2`, so `y` goes again when only `x` changed, and any change, however small, sends
the full value. Soldiers' position, velocity and aim with the things' points are a third of a
snapshot (measured); a shot has five floats more, 20 B of its roughly 33.

- **Without loss**: XOR with the value in the base snapshot, and the leading zero bits left out. The
  value arrives bit for bit, so the game can't change. Perhaps a quarter off those floats, less for
  aim and velocity when they change fast (estimate). It needs a base, so not for shots, nor for a
  soldier or thing that goes whole. A delta bit each for `x` and `y` is a smaller step of the same
  kind.
- **Rounded**: fixed point, 1/16 px for a position say. About half off (estimate), but the server and
  the other clients then have slightly different values, which can change hits and collisions. The
  sender would have to play by the rounded value too, and the netlab's hit tests must pass.

## Tried

In the throwaway copy, one on top of the other:

| | player, bytes a tick | server, to all six |
|---|---|---|
| as it is | 75.112 | 3136.908 |
| 16 bits for weapon counters and jet fuel, 24 for `timeout` | 72.049 (-4.1%) | 2967.871 (-5.4%) |
| and 16 bits for a word's number and its tick | 70.173 (-6.6%) | 2904.512 (-7.4%) |

- `timeout` doesn't fit in 16 bits: a gun that never goes is given `respawn_time * GUN_RESIST_TIME`.
  Snapshots then can't be written, and nobody gets in.
- The 16-bit number and tick were cut short only to weigh them. A real version must handle them
  wrapping round.

## Rules for any of these

- Raise `VERSION` in `core/network/message.odin`: a client of another version can't join.
- Leave v0.14.0's Mach bodies as they are. Our own client on a Mach server (`extended`) uses the NMS
  bodies, so it needs a new `MACH_EXT_STREAMS_MARKER`, or old and new builds misread each other.
- Update `EXPECTED_PAYLOADS` in `payload_test.odin`, and run `scripts/netcode-strips.sh --commit`.

## Not worth it now: sending from another thread

ENet's socket doesn't block. A `sendmsg` took 1.5 us at the median over loopback on the development
machine (99.9% under 4.5 us), so 32 players are about 50 us of a 16.7 ms tick. ENet isn't
thread-safe and has no hook for sending, so it would take a patched ENet. Measure on the real host
before coming back to this.
