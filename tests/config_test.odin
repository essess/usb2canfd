package tests

import "core:testing"
import "core:time"
import can ".."

// Configuration commands are checked on the loopback pair. Each test resets both adapters to the defaults when it
// finishes, so one test's settings don't leak into the next.

reset_device :: proc(d: ^can.Device) {
    _ = can.set_nominal_bitrate(d, 125_000)
    _ = can.set_data_bitrate(d, 2_000_000)
    _ = can.set_mode(d, .Normal)
    _ = can.set_auto_retransmit(d, false)
    _ = can.set_standard_filter(d, 0, 0)
    _ = can.set_extended_filter(d, 0, 0)
}

reset_pair :: proc(p: ^Pair) {
    reset_device(p.a)
    reset_device(p.b)
}

classic_standard :: proc(id: u32) -> can.Frame {
    f := can.Classic_Standard{id = id}
    _ = can.set_payload(&f, {0x5A})
    return f
}

classic_extended :: proc(id: u32) -> can.Frame {
    f := can.Classic_Extended{id = id}
    _ = can.set_payload(&f, {0x5A})
    return f
}

fd_brs :: proc(id: u32) -> can.Frame {
    f := can.FD_Standard_BRS{id = id}
    bytes: [16]u8
    for i in 0 ..< 16 do bytes[i] = u8(i)
    _ = can.set_payload(&f, bytes[:])
    return f
}

// True if `f` is transmitted and the peer receives a frame with the same id within 300 ms.
delivered :: proc(p: ^Pair, f: can.Frame) -> bool {
    if can.transmit(p.a, f) != .None do return false
    got, ok := next_frame(p.b, 300 * time.Millisecond)
    return ok && frame_id(got) == frame_id(f)
}

@(test)
test_config_rejects_invalid_parameters :: proc(t: ^testing.T) {
    // Validation runs before the device is used, so a nil device is safe here.
    testing.expect_value(t, can.set_nominal_bitrate(nil, 123_456), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_data_bitrate(nil, 6_000_000), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_nominal_timing(nil, 0, 15, 4), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_nominal_timing(nil, 6, 1, 4), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_data_timing(nil, 1, 0, 2), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_data_timing(nil, 1, 2, 0x11), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_standard_filter(nil, 0x800, 0), can.Error.Invalid_Parameter)
    testing.expect_value(t, can.set_extended_filter(nil, 0x2000_0000, 0), can.Error.Invalid_Parameter)
}

@(test)
test_loopback_nominal_bitrate :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_nominal_bitrate(p.a, 250_000), can.Error.None)
    testing.expect_value(t, can.set_nominal_bitrate(p.b, 250_000), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x101)), "matching 250 kbit/s should deliver")

    testing.expect_value(t, can.set_nominal_bitrate(p.a, 500_000), can.Error.None)
    testing.expect(t, !delivered(&p, classic_standard(0x102)), "mismatched nominal bitrates should not deliver")
}

@(test)
test_loopback_data_bitrate :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_data_bitrate(p.a, 1_000_000), can.Error.None)
    testing.expect_value(t, can.set_data_bitrate(p.b, 1_000_000), can.Error.None)
    testing.expect(t, delivered(&p, fd_brs(0x201)), "matching 1 Mbit/s data phase should deliver")

    testing.expect_value(t, can.set_data_bitrate(p.a, 5_000_000), can.Error.None)
    testing.expect(t, !delivered(&p, fd_brs(0x202)), "mismatched data bitrates should not deliver")
}

@(test)
test_loopback_custom_nominal_timing :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    // 60 MHz / 6 = 10 MHz, and 1 + 15 + 4 = 20 time quanta, so this is 500 kbit/s. Peer stays at the 125 kbit/s default.
    testing.expect_value(t, can.set_nominal_timing(p.a, 6, 15, 4), can.Error.None)
    testing.expect(t, !delivered(&p, classic_standard(0x301)), "custom timing should differ from the 125 kbit/s peer")

    testing.expect_value(t, can.set_nominal_timing(p.b, 6, 15, 4), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x302)), "matching custom timing should deliver")
}

@(test)
test_loopback_silent_peer_does_not_acknowledge :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_mode(p.b, .Silent), can.Error.None)
    testing.expect_value(t, can.transmit(p.a, classic_standard(0x401)), can.Error.Device_Rejected)

    // Whether the silent peer keeps the frame depends on the sender's error state. A sender that has failed many times
    // can be error passive, and then a receiver can take a frame nothing acknowledged. So this test checks only the
    // sender's reply. Here we just drop whatever the silent peer took, so the check below sees its own frames.
    _, _ = next_frame(p.b, 100 * time.Millisecond)
    for {
        if _, ok := can.receive(p.b); !ok do break
    }

    testing.expect_value(t, can.set_mode(p.b, .Normal), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x402)), "normal mode should acknowledge again")
}

@(test)
test_loopback_standard_filter :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_standard_filter(p.b, 0x2A5, 0x7FF), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x2A5)), "the filtered id should be received")
    testing.expect(t, !delivered(&p, classic_standard(0x2A6)), "other ids should be filtered out")
}

@(test)
test_loopback_extended_filter :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_extended_filter(p.b, 0x1ABC_DEF0, 0x1FFF_FFFF), can.Error.None)
    testing.expect(t, delivered(&p, classic_extended(0x1ABC_DEF0)), "the filtered id should be received")
    testing.expect(t, !delivered(&p, classic_extended(0x1ABC_DEF1)), "other ids should be filtered out")
}

@(test)
test_loopback_auto_retransmit :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    testing.expect_value(t, can.set_auto_retransmit(p.a, true), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x501)), "frames should deliver with retransmission enabled")

    testing.expect_value(t, can.set_auto_retransmit(p.a, false), can.Error.None)
    testing.expect(t, delivered(&p, classic_standard(0x502)), "frames should deliver with retransmission disabled")
}

@(test)
test_loopback_custom_data_timing :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    // 60 MHz / 2 = 30 MHz, and 1 + 20 + 9 = 30 time quanta, so this is 1 Mbit/s. Peer stays at the 2 Mbit/s default.
    testing.expect_value(t, can.set_data_timing(p.a, 2, 20, 9), can.Error.None)
    testing.expect(t, !delivered(&p, fd_brs(0x203)), "custom data timing should differ from the 2 Mbit/s peer")

    testing.expect_value(t, can.set_data_timing(p.b, 2, 20, 9), can.Error.None)
    testing.expect(t, delivered(&p, fd_brs(0x204)), "matching custom data timing should deliver")
}
