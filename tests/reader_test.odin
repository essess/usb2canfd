package tests

import "core:testing"
import can ".."

// The reader's byte handling and reply state, driven through `feed_bytes`. No adapter is needed. The tests run one at a
// time, so the globals below are only touched by one test at once.

seen_errors: [can.Error]int
seen_drops: [dynamic]u32 // ids of the frames the handler got with `.Drop`

record_error :: proc(err: can.Error, user: rawptr) {
    if err == .Drop {
        frame := (^can.Frame)(user)
        append(&seen_drops, frame_id(frame^))
    }
    seen_errors[err] += 1
}

reset_seen :: proc() {
    seen_errors = {}
    clear(&seen_drops)
}

// Frees the drop list. Only the drop test appends to it, so it calls this when it's done.
free_seen_drops :: proc() {
    delete(seen_drops)
    seen_drops = {}
}

// A device with no port. Its reader thread is never started, so the tests feed it bytes directly.
new_fake_device :: proc() -> ^can.Device {
    d := new(can.Device)
    d._frames = new(can.Rx_Queue)
    d._bytes_in = make([dynamic]u8)
    _ = can.set_error_handler(d, record_error)
    return d
}

free_fake_device :: proc(d: ^can.Device) {
    delete(d._bytes_in)
    free(d._frames)
    free(d)
}

// Two frames with the same encoding are the same frame.
same_frame :: proc(a, b: can.Frame) -> bool {
    ba, bb: [can.MAX_ENCODED]u8
    na, ea := can.encode_frame(a, &ba)
    nb, eb := can.encode_frame(b, &bb)
    return ea == .None && eb == .None && string(ba[:na]) == string(bb[:nb])
}

// Small xorshift generator, so a test run is the same every time.
Rng :: struct {
    state: u64,
}

rng_next :: proc(r: ^Rng) -> u64 {
    r.state ~= r.state << 13
    r.state ~= r.state >> 7
    r.state ~= r.state << 17
    return r.state
}

rng_below :: proc(r: ^Rng, n: int) -> int {
    return int(rng_next(r) % u64(n))
}

random_payload :: proc(r: ^Rng, f: ^$T, n: int) {
    bytes: [can.MAX_DATA]u8
    for i in 0 ..< n do bytes[i] = u8(rng_next(r))
    _ = can.set_payload(f, bytes[:n])
}

random_frame :: proc(r: ^Rng) -> can.Frame {
    fd_lengths := [?]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64}
    switch rng_below(r, 8) {
    case 0:
        f := can.Classic_Standard{id = u32(rng_below(r, 0x800))}
        random_payload(r, &f, rng_below(r, 9))
        return f
    case 1:
        f := can.Classic_Extended{id = u32(rng_below(r, 0x2000_0000))}
        random_payload(r, &f, rng_below(r, 9))
        return f
    case 2:
        f := can.Remote_Standard{id = u32(rng_below(r, 0x800))}
        _ = can.set_length(&f, rng_below(r, 9))
        return f
    case 3:
        f := can.Remote_Extended{id = u32(rng_below(r, 0x2000_0000))}
        _ = can.set_length(&f, rng_below(r, 9))
        return f
    case 4:
        f := can.FD_Standard{id = u32(rng_below(r, 0x800))}
        random_payload(r, &f, fd_lengths[rng_below(r, len(fd_lengths))])
        return f
    case 5:
        f := can.FD_Standard_BRS{id = u32(rng_below(r, 0x800))}
        random_payload(r, &f, fd_lengths[rng_below(r, len(fd_lengths))])
        return f
    case 6:
        f := can.FD_Extended{id = u32(rng_below(r, 0x2000_0000))}
        random_payload(r, &f, fd_lengths[rng_below(r, len(fd_lengths))])
        return f
    }
    f := can.FD_Extended_BRS{id = u32(rng_below(r, 0x2000_0000))}
    random_payload(r, &f, fd_lengths[rng_below(r, len(fd_lengths))])
    return f
}

@(test)
test_reader_splits_lines_across_reads :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    rng := Rng{state = 0x9E37_79B9_7F4A_7C15}
    stream: [dynamic]u8
    defer delete(stream)
    want: [dynamic]can.Frame
    defer delete(want)
    for _ in 0 ..< 500 {
        f := random_frame(&rng)
        append(&want, f)
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(f, &buf)
        append(&stream, ..buf[:n])
    }

    // Feed the stream in pieces of 1 to 40 bytes, so most lines straddle reads.
    pos := 0
    for pos < len(stream) {
        n := min(1 + rng_below(&rng, 40), len(stream) - pos)
        can.feed_bytes(d, stream[pos:pos + n])
        pos += n
    }

    got := 0
    for {
        f, ok := can.receive(d)
        if !ok do break
        testing.expect(t, got < len(want) && same_frame(f, want[got]), "frame should match the one sent, in order")
        got += 1
    }
    testing.expect_value(t, got, len(want))
    testing.expect_value(t, seen_errors[.Malformed_Reply], 0)
}

@(test)
test_reader_survives_garbage :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    rng := Rng{state = 0x1234_5678}
    starters := [?]u8{'t', 'T', 'r', 'R', 'd', 'D', 'b', 'B'}
    chunk: [256]u8
    for _ in 0 ..< 2000 {
        n := 1 + rng_below(&rng, 256)
        for i in 0 ..< n {
            // Lean toward terminators and frame starters, so the parser sees many near-valid lines.
            switch rng_below(&rng, 8) {
            case 0: chunk[i] = '\r'
            case 1: chunk[i] = 0x07
            case 2: chunk[i] = starters[rng_below(&rng, len(starters))]
            case: chunk[i] = u8(rng_next(&rng))
            }
        }
        can.feed_bytes(d, chunk[:n])
        for {
            f, ok := can.receive(d)
            if !ok do break
            buf: [can.MAX_ENCODED]u8
            _, err := can.encode_frame(f, &buf)
            testing.expect_value(t, err, can.Error.None)
        }
    }
    testing.expect_value(t, d._failure, can.Error.None)
    testing.expect(t, seen_errors[.Malformed_Reply] > 0, "garbage should produce malformed lines")
}

@(test)
test_reader_reports_malformed_frame_line :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    can.feed_bytes(d, transmute([]u8)string("t12\r"))
    testing.expect_value(t, seen_errors[.Malformed_Reply], 1)
    _, ok := can.receive(d)
    testing.expect(t, !ok, "a malformed frame line isn't queued")
    testing.expect_value(t, d._failure, can.Error.None)
}

@(test)
test_reader_stray_reply_is_reported_not_fatal :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    // Nothing is waiting, so this reply belongs to no command.
    can.feed_bytes(d, transmute([]u8)string("\r"))
    testing.expect_value(t, seen_errors[.Malformed_Reply], 1)
    testing.expect_value(t, d._failure, can.Error.None)
}

@(test)
test_reader_junk_reply_fails_the_command :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    d._waiting = .Ack
    can.feed_bytes(d, transmute([]u8)string("xyz\r"))
    testing.expect(t, d._done, "junk should end the waiting command")
    testing.expect_value(t, d._result, can.Error.Malformed_Reply)
    testing.expect_value(t, d._failure, can.Error.Malformed_Reply)

    // The device now fails every command without touching the port, which this fake device doesn't have.
    f := can.Classic_Standard{id = 0x123}
    testing.expect_value(t, can.transmit(d, f), can.Error.Malformed_Reply)
    _, verr := can.version(d)
    testing.expect_value(t, verr, can.Error.Malformed_Reply)
    frames := [?]can.Frame{f}
    sent, berr := can.transmit_batch(d, frames[:])
    testing.expect_value(t, sent, 0)
    testing.expect_value(t, berr, can.Error.Malformed_Reply)
}

@(test)
test_reader_junk_in_batch_stops_the_count :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    d._waiting = .Batch
    d._expect = 3
    can.feed_bytes(d, transmute([]u8)string("\r"))
    testing.expect_value(t, d._expect, 2)
    testing.expect(t, !d._done, "one acknowledgement of three isn't the end of the batch")

    can.feed_bytes(d, transmute([]u8)string("xyz\r"))
    testing.expect(t, d._done, "junk should end the batch")
    testing.expect_value(t, d._result, can.Error.Malformed_Reply)
    // The junk line isn't counted, so the acknowledged count is 3 - 2 = 1.
    testing.expect_value(t, d._expect, 2)
}

@(test)
test_reader_overlong_line_is_not_a_reply :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    d._waiting = .Ack
    junk: [256]u8
    for i in 0 ..< len(junk) do junk[i] = 'x'
    // More than RX_LIMIT bytes with no terminator.
    for _ in 0 ..< 300 do can.feed_bytes(d, junk[:])
    testing.expect_value(t, seen_errors[.Malformed_Reply], 1)
    testing.expect(t, !d._done, "bytes with no terminator aren't a reply")

    // The end of the overlong line is a bare CR. It must be dropped, not taken as the acknowledgement.
    can.feed_bytes(d, transmute([]u8)string("\r"))
    testing.expect(t, !d._done, "the end of an overlong line isn't an acknowledgement")

    can.feed_bytes(d, transmute([]u8)string("\r"))
    testing.expect(t, d._done && d._result == .None, "a CR that starts a new line is the acknowledgement")
    testing.expect_value(t, d._failure, can.Error.None)
}

@(test)
test_reader_reports_dropped_frames :: proc(t: ^testing.T) {
    reset_seen()
    defer free_seen_drops()
    d := new_fake_device()
    defer free_fake_device(d)

    for i in 0 ..< can.RX_CAPACITY + 3 {
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(can.Classic_Standard{id = u32(i % 0x800)}, &buf)
        can.feed_bytes(d, buf[:n])
    }
    testing.expect_value(t, seen_errors[.Drop], 3)
    testing.expect_value(t, can.dropped_frames(d), u64(3))
    testing.expect(
        t,
        len(seen_drops) == 3 && seen_drops[0] == 0 && seen_drops[1] == 1 && seen_drops[2] == 2,
        "the handler should get the three oldest frames, in order",
    )
}

@(test)
test_set_error_handler_returns_previous :: proc(t: ^testing.T) {
    d := new_fake_device()
    defer free_fake_device(d)
    _ = can.set_error_handler(d, nil)

    testing.expect(t, can.set_error_handler(d, record_error) == nil, "no handler was set before")
    testing.expect(t, can.set_error_handler(d, nil) == record_error, "the previous handler should come back")
    testing.expect(t, can.set_error_handler(d, record_error) == nil, "nil was set in between")
}

@(test)
test_recover_timeout_clears_owed_without_port :: proc(t: ^testing.T) {
    d := new_fake_device()
    defer free_fake_device(d)

    d._failure = .Timeout
    d._owed = 2
    testing.expect_value(t, can.recover_device(d), can.Error.None)
    testing.expect_value(t, d._failure, can.Error.None)
    testing.expect_value(t, d._owed, 0)
    testing.expect_value(t, can.recover_device(d), can.Error.None)
}

@(test)
test_recover_stays_failed_when_port_is_gone :: proc(t: ^testing.T) {
    d := new_fake_device()
    defer free_fake_device(d)

    d._port = "/nonexistent/usb2canfd"
    d._failure = .Read_Failed
    err := can.recover_device(d)
    testing.expect(t, err != .None, "a port that doesn't exist can't be reopened")
    testing.expect_value(t, d._failure, err)
    _, verr := can.version(d)
    testing.expect_value(t, verr, err)
}
