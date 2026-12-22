package tests

import "core:log"
import "core:testing"
import "core:thread"
import "core:time"
import can ".."

// Two adapters wired together. Frames transmitted on `a` are received on `b`.
Pair :: struct {
    a: ^can.Device,
    b: ^can.Device,
}

// Polls `d` until a frame arrives or `timeout` passes.
next_frame :: proc(d: ^can.Device, timeout: time.Duration) -> (can.Frame, bool) {
    start := time.tick_now()
    for {
        if f, ok := can.receive(d); ok do return f, true
        if time.tick_since(start) >= timeout do return nil, false
        thread.yield()
    }
}

frame_id :: proc(f: can.Frame) -> u32 {
    switch v in f {
    case can.Classic_Standard:
        return v.id
    case can.Classic_Extended:
        return v.id
    case can.Remote_Standard:
        return v.id
    case can.Remote_Extended:
        return v.id
    case can.FD_Standard:
        return v.id
    case can.FD_Standard_BRS:
        return v.id
    case can.FD_Extended:
        return v.id
    case can.FD_Extended_BRS:
        return v.id
    }
    return 0
}

// The byte at `i` of a received frame's payload, or 0 if there is none.
@(private = "file")
frame_byte :: proc(f: ^can.Frame, i: int) -> u8 {
    data := frame_payload(f)
    if i < len(data) do return data[i]
    return 0
}

@(private = "file")
frame_payload :: proc(f: ^can.Frame) -> []u8 {
    switch &v in f^ {
    case can.Classic_Standard:
        return can.payload(&v)
    case can.Classic_Extended:
        return can.payload(&v)
    case can.Remote_Standard:
        return can.payload(&v)
    case can.Remote_Extended:
        return can.payload(&v)
    case can.FD_Standard:
        return can.payload(&v)
    case can.FD_Standard_BRS:
        return can.payload(&v)
    case can.FD_Extended:
        return can.payload(&v)
    case can.FD_Extended_BRS:
        return can.payload(&v)
    }
    return nil
}

// Opens the pair and checks the wiring with a probe frame sent from `a` to `b`. A bus has one direction to check, since
// every node can transmit. Returns false when the pair isn't configured, after logging a SKIP. Returns false, after
// failing the test, when the pair can't be opened or the probe doesn't arrive intact.
open_pair :: proc(t: ^testing.T, p: ^Pair) -> bool {
    port_a, port_b := adapter_ports()
    if port_a == "" || port_b == "" {
        log.info("SKIP loopback tests: need two adapters, set USB2CANFD_PORT and USB2CANFD_PEER to run them")
        return false
    }

    a, err_a := can.open(port_a)
    if err_a != .None {
        testing.expectf(t, false, "open %s: %v", port_a, err_a)
        return false
    }
    b, err_b := can.open(port_b)
    if err_b != .None {
        _ = can.close(a)
        testing.expectf(t, false, "open %s: %v", port_b, err_b)
        return false
    }
    p.a = a
    p.b = b

    probe := can.Classic_Standard{id = 0x7F0}
    _ = can.set_payload(&probe, {0x01})
    if err := can.transmit(a, probe); err != .None {
        testing.expectf(t, false, "probe transmit on %s: %v, check the wiring", port_a, err)
        close_pair(p)
        return false
    }
    got, ok := next_frame(b, 500 * time.Millisecond)
    if !ok {
        testing.expectf(t, false, "probe frame not seen on %s, check the wiring", port_b)
        close_pair(p)
        return false
    }
    data := frame_payload(&got)
    if frame_id(got) != 0x7F0 || len(data) != 1 || data[0] != 0x01 {
        testing.expectf(t, false, "probe arrived on %s as id %X data %X, check the wiring", port_b, frame_id(got), data)
        close_pair(p)
        return false
    }
    return true
}

close_pair :: proc(p: ^Pair) {
    if p.a != nil do _ = can.close(p.a)
    if p.b != nil do _ = can.close(p.b)
    p.a = nil
    p.b = nil
}

@(test)
test_loopback_standard_frame :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    f := can.Classic_Standard{id = 0x2A5}
    _ = can.set_payload(&f, {0xDE, 0xAD, 0xBE, 0xEF})
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    c, is_classic := got.(can.Classic_Standard)
    testing.expect(t, is_classic, "frame should be a standard classic frame")
    testing.expect_value(t, c.id, u32(0x2A5))
    data := can.payload(&c)
    testing.expect_value(t, len(data), 4)
    testing.expect_value(t, data[0], u8(0xDE))
    testing.expect_value(t, data[3], u8(0xEF))
}

@(test)
test_loopback_extended_frame :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    f := can.Classic_Extended{id = 0x1ABC_DEF0}
    bytes: [8]u8
    for i in 0 ..< 8 do bytes[i] = u8(i + 1)
    _ = can.set_payload(&f, bytes[:])
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    c, is_classic := got.(can.Classic_Extended)
    testing.expect(t, is_classic, "frame should be an extended classic frame")
    testing.expect_value(t, c.id, u32(0x1ABC_DEF0))
    data := can.payload(&c)
    testing.expect_value(t, len(data), 8)
    testing.expect_value(t, data[7], u8(8))
}

@(test)
test_loopback_remote_frame :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    f := can.Remote_Standard{id = 0x321}
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    r, is_remote := got.(can.Remote_Standard)
    testing.expect(t, is_remote, "frame should be a standard remote frame")
    testing.expect_value(t, r.id, u32(0x321))
    testing.expect_value(t, len(can.payload(&r)), 0)
}

@(test)
test_loopback_remote_nonzero_dlc :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    f := can.Remote_Extended{id = 0x321}
    _ = can.set_length(&f, 5)
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    r, is_remote := got.(can.Remote_Extended)
    testing.expect(t, is_remote, "frame should be an extended remote frame")
    testing.expect_value(t, r.id, u32(0x321))
    testing.expect_value(t, len(can.payload(&r)), 5)
}

@(test)
test_loopback_fd_brs_64 :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    bytes: [64]u8
    for i in 0 ..< 64 do bytes[i] = u8(255 - i)
    f := can.FD_Standard_BRS{id = 0x0F0}
    _ = can.set_payload(&f, bytes[:])
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    v, is_fd := got.(can.FD_Standard_BRS)
    testing.expect(t, is_fd, "frame should be a standard FD frame with BRS")
    testing.expect_value(t, v.id, u32(0x0F0))
    data := can.payload(&v)
    testing.expect_value(t, len(data), 64)
    for i in 0 ..< 64 do testing.expect_value(t, data[i], u8(255 - i))
}

@(test)
test_loopback_fd_without_brs :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    bytes: [12]u8
    for i in 0 ..< 12 do bytes[i] = u8(i)
    f := can.FD_Standard{id = 0x1EE}
    _ = can.set_payload(&f, bytes[:])
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    v, is_fd := got.(can.FD_Standard)
    testing.expect(t, is_fd, "frame should be a standard FD frame without BRS")
    data := can.payload(&v)
    testing.expect_value(t, len(data), 12)
    testing.expect_value(t, data[11], u8(11))
}

@(test)
test_loopback_fd_extended_brs :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    bytes: [20]u8
    for i in 0 ..< 20 do bytes[i] = u8(0x40 + i)
    f := can.FD_Extended_BRS{id = 0x1234_5678}
    _ = can.set_payload(&f, bytes[:])
    testing.expect_value(t, can.transmit(p.a, f), can.Error.None)

    got, ok := next_frame(p.b, time.Second)
    testing.expect(t, ok, "frame should arrive")
    v, is_fd := got.(can.FD_Extended_BRS)
    testing.expect(t, is_fd, "frame should be an extended FD frame with BRS")
    testing.expect_value(t, v.id, u32(0x1234_5678))
    data := can.payload(&v)
    testing.expect_value(t, len(data), 20)
    testing.expect_value(t, data[19], u8(0x40 + 19))
}

@(test)
test_loopback_burst_in_order :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    count := 100
    failures := 0
    for i in 0 ..< count {
        f := can.Classic_Standard{id = u32(0x100 + i)}
        _ = can.set_payload(&f, {u8(i), u8(i >> 8)})
        if can.transmit(p.a, f) != .None {
            failures += 1
            continue
        }
        got, ok := next_frame(p.b, time.Second)
        if !ok || frame_id(got) != u32(0x100 + i) || frame_byte(&got, 0) != u8(i) {
            failures += 1
        }
    }
    testing.expect_value(t, failures, 0)
}

// Sustained traffic with one frame in flight at a time, and the receiver polling after each send.
@(test)
test_loopback_sustained_no_loss :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    run_sustained(t, &p, 500, false)
    run_sustained(t, &p, 500, true)
}

@(private = "file")
run_sustained :: proc(t: ^testing.T, p: ^Pair, count: int, fd: bool) {
    missing := 0
    bytes: [64]u8
    for i in 0 ..< count {
        bytes[0], bytes[1] = u8(i), u8(i >> 8)
        f: can.Frame
        if fd {
            v := can.FD_Standard_BRS{id = 0x100}
            _ = can.set_payload(&v, bytes[:])
            f = v
        } else {
            v := can.Classic_Standard{id = 0x100}
            _ = can.set_payload(&v, bytes[:8])
            f = v
        }
        if can.transmit(p.a, f) != .None {
            missing += 1
            continue
        }
        got, ok := next_frame(p.b, time.Second)
        if !ok || frame_byte(&got, 0) != u8(i) || frame_byte(&got, 1) != u8(i >> 8) do missing += 1
    }
    testing.expect_value(t, missing, 0)
}

@(test)
test_loopback_batch_classic_in_order :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    run_batch(t, &p, 200, false)
}

// A burst of 300 FD frames at 5 Mbit/s lost frames at the peer before transmit_batch split bursts into chunks.
@(test)
test_loopback_batch_fd_5m_no_loss :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer {
        _ = can.set_data_bitrate(p.a, 2_000_000)
        _ = can.set_data_bitrate(p.b, 2_000_000)
    }
    testing.expect_value(t, can.set_data_bitrate(p.a, 5_000_000), can.Error.None)
    testing.expect_value(t, can.set_data_bitrate(p.b, 5_000_000), can.Error.None)

    run_batch(t, &p, 300, true)
}

@(private = "file")
run_batch :: proc(t: ^testing.T, p: ^Pair, count: int, fd: bool) {
    frames := make([]can.Frame, count, context.temp_allocator)
    bytes: [64]u8
    for i in 0 ..< count {
        bytes[0], bytes[1] = u8(i), u8(i >> 8)
        if fd {
            v := can.FD_Standard_BRS{id = 0x100}
            _ = can.set_payload(&v, bytes[:])
            frames[i] = v
        } else {
            v := can.Classic_Standard{id = 0x100}
            _ = can.set_payload(&v, bytes[:8])
            frames[i] = v
        }
    }

    sent, err := can.transmit_batch(p.a, frames)
    testing.expect_value(t, err, can.Error.None)
    testing.expect_value(t, sent, count)

    missing := 0
    for i in 0 ..< count {
        got, ok := next_frame(p.b, time.Second)
        if !ok || frame_byte(&got, 0) != u8(i) || frame_byte(&got, 1) != u8(i >> 8) do missing += 1
    }
    testing.expect_value(t, missing, 0)
}

@(test)
test_loopback_no_frame_when_idle :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)

    _, ok := next_frame(p.b, 100 * time.Millisecond)
    testing.expect(t, !ok, "no frame should arrive on an idle bus")
}
