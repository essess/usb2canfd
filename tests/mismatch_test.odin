package tests

import "core:testing"
import "core:thread"
import "core:time"
import can ".."

// Loopback with the two adapters set apart. A mismatched bit rate can't be acknowledged, so the sender should be told
// the frame was rejected, not left waiting. Whatever reaches the receiver must be an exact copy of a frame that was sent.

MISMATCH_FRAMES :: 60

// Frame `i` of a mismatch run, with its payload derived from `i`, so a garbled copy can be recognised.
mismatch_classic :: proc(i: int) -> can.Frame {
    f := can.Classic_Standard{id = u32(0x500 + i)}
    _ = can.set_payload(&f, {u8(i), 0x5A})
    return f
}

mismatch_fd :: proc(i: int) -> can.Frame {
    f := can.FD_Standard_BRS{id = u32(0x500 + i)}
    bytes: [16]u8
    for k in 0 ..< 16 do bytes[k] = u8(i + k)
    _ = can.set_payload(&f, bytes[:])
    return f
}

// Reports whether `f` is an exact copy of the frame `mismatch_classic` or `mismatch_fd` builds, for an id in range.
mismatch_intact :: proc(f: can.Frame, fd: bool) -> bool {
    frame := f
    #partial switch &v in frame {
    case can.Classic_Standard:
        i := int(v.id) - 0x500
        p := can.payload(&v)
        return !fd && i >= 0 && i < MISMATCH_FRAMES && len(p) == 2 && p[0] == u8(i) && p[1] == 0x5A
    case can.FD_Standard_BRS:
        i := int(v.id) - 0x500
        p := can.payload(&v)
        if !fd || i < 0 || i >= MISMATCH_FRAMES || len(p) != 16 do return false
        for k in 0 ..< 16 {
            if p[k] != u8(i + k) do return false
        }
        return true
    }
    return false
}

// Sends `count` frames and returns how many got each reply.
send_mismatch :: proc(d: ^can.Device, count: int, fd: bool) -> (replies: [can.Error]int) {
    for i in 0 ..< count {
        f: can.Frame
        if fd {
            f = mismatch_fd(i)
        } else {
            f = mismatch_classic(i)
        }
        replies[can.transmit(d, f)] += 1
    }
    return replies
}

// Sends matched frames after a run of rejected ones, and checks the pair works again. A sender that has failed many
// times can be error passive, and then a receiver can accept a frame that nothing acknowledged. Acknowledged frames seem
// to lower the sender's error count, so this helps the next test start clean, but it doesn't always clear it.
restore_after_mismatch :: proc(t: ^testing.T, p: ^Pair) {
    reset_pair(p)
    acked := 0
    for i in 0 ..< 100 {
        if can.transmit(p.a, mismatch_classic(i)) == .None do acked += 1
    }
    testing.expect_value(t, acked, 100)
    _, _ = drain_mismatch(p.b, false)
}

// Reads what `d` receives until it's been quiet for 300 ms. Returns how many frames arrived, and how many weren't
// intact copies of a sent frame.
drain_mismatch :: proc(d: ^can.Device, fd: bool) -> (got, garbled: int) {
    last := time.tick_now()
    for time.tick_since(last) < 300 * time.Millisecond {
        f, ok := can.receive(d)
        if !ok {
            thread.yield()
            continue
        }
        got += 1
        last = time.tick_now()
        if !mismatch_intact(f, fd) do garbled += 1
    }
    return got, garbled
}

@(test)
test_loopback_nominal_rate_mismatch_is_rejected :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer restore_after_mismatch(t, &p)

    testing.expect_value(t, can.set_nominal_bitrate(p.a, 1_000_000), can.Error.None)
    testing.expect_value(t, can.set_nominal_bitrate(p.b, 250_000), can.Error.None)
    replies := send_mismatch(p.a, 20, false)
    testing.expect_value(t, replies[.Device_Rejected], 20)
    testing.expect_value(t, replies[.Timeout], 0)
    _, garbled := drain_mismatch(p.b, false)
    testing.expect_value(t, garbled, 0)
}

@(test)
test_loopback_data_rate_mismatch_is_rejected :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer restore_after_mismatch(t, &p)

    testing.expect_value(t, can.set_data_bitrate(p.a, 5_000_000), can.Error.None)
    testing.expect_value(t, can.set_data_bitrate(p.b, 1_000_000), can.Error.None)
    replies := send_mismatch(p.a, 20, true)
    testing.expect_value(t, replies[.Device_Rejected], 20)
    testing.expect_value(t, replies[.Timeout], 0)
    _, garbled := drain_mismatch(p.b, true)
    testing.expect_value(t, garbled, 0)
}

@(test)
test_loopback_near_rate_mismatch_never_delivers_garbled_frames :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer restore_after_mismatch(t, &p)

    // Both at 500 kbit/s nominal, but the receiver's bit is 115 time quanta to the sender's 120, so its rate is 4.3% higher.
    // Sample points stay near 80%. This is close enough to the tolerance that some frames may fail, and the test
    // doesn't need them to succeed. It needs the ones that get through to be exact.
    testing.expect_value(t, can.set_nominal_timing(p.a, 1, 95, 24), can.Error.None)
    testing.expect_value(t, can.set_nominal_timing(p.b, 1, 90, 24), can.Error.None)
    replies := send_mismatch(p.a, MISMATCH_FRAMES, false)
    testing.expect_value(t, replies[.Timeout], 0)
    testing.expect_value(t, replies[.Malformed_Reply], 0)
    _, garbled := drain_mismatch(p.b, false)
    testing.expect_value(t, garbled, 0)
}

@(test)
test_loopback_pair_recovers_after_rate_mismatch :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer restore_after_mismatch(t, &p)

    testing.expect_value(t, can.set_nominal_bitrate(p.a, 1_000_000), can.Error.None)
    testing.expect_value(t, can.set_nominal_bitrate(p.b, 250_000), can.Error.None)
    _ = send_mismatch(p.a, 10, false)
    _, _ = drain_mismatch(p.b, false)

    // Match the rates again. Both adapters must still answer, and a frame must get through.
    testing.expect_value(t, can.set_nominal_bitrate(p.b, 1_000_000), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x5F0)), "matching rates should deliver after a mismatch")
    version, verr := can.version(p.a)
    defer delete(version)
    testing.expect_value(t, verr, can.Error.None)
}
