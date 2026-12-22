package tests

import "core:testing"
import can ".."

// Fuzz tests for the SLCAN codec and the reader's byte handling. They need no adapter. Each one uses a fixed seed, so a
// failure reproduces.

// Reports whether `f` encodes, decodes, and encodes again to the same text.
round_trips :: proc(f: can.Frame) -> bool {
    buf1, buf2: [can.MAX_ENCODED]u8
    n1, err1 := can.encode_frame(f, &buf1)
    if err1 != .None do return false
    decoded, derr := can.decode_frame(buf1[:n1 - 1])
    if derr != .None do return false
    n2, err2 := can.encode_frame(decoded, &buf2)
    return err2 == .None && string(buf2[:n2]) == string(buf1[:n1])
}

// Every standard-id frame, at every length, with a payload that depends on its id. Standard ids are few enough to try all.
@(test)
test_fuzz_standard_frames_round_trip :: proc(t: ^testing.T) {
    fd_lengths := [?]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64}
    failures := 0
    for id in 0 ..< 0x800 {
        rng := Rng{state = u64(id) * 0x9E37_79B9_7F4A_7C15 + 1}
        for n in 0 ..= 8 {
            c := can.Classic_Standard{id = u32(id)}
            random_payload(&rng, &c, n)
            r := can.Remote_Standard{id = u32(id)}
            _ = can.set_length(&r, n)
            if !round_trips(c) || !round_trips(r) do failures += 1
        }
        for n in fd_lengths {
            fd := can.FD_Standard{id = u32(id)}
            random_payload(&rng, &fd, n)
            brs := can.FD_Standard_BRS{id = u32(id)}
            random_payload(&rng, &brs, n)
            if !round_trips(fd) || !round_trips(brs) do failures += 1
        }
    }
    testing.expectf(t, failures == 0, "%d standard frames didn't round trip", failures)
}

@(test)
test_fuzz_random_frames_round_trip :: proc(t: ^testing.T) {
    rng := Rng{state = 0xC0FF_EE00_1234_5678}
    failures := 0
    for _ in 0 ..< 50_000 {
        if !round_trips(random_frame(&rng)) do failures += 1
    }
    testing.expectf(t, failures == 0, "%d random frames didn't round trip", failures)
}

// The first and last identifier of each width, with the longest and empty payloads, and the first id that must be rejected.
@(test)
test_fuzz_identifier_limits :: proc(t: ^testing.T) {
    standard_ids := [?]u32{0, 1, 0x7FF}
    for id in standard_ids {
        c := can.Classic_Standard{id = id}
        _ = can.set_payload(&c, {0xFF, 0x00, 0x7F, 0x80, 0xA5, 0x5A, 0x01, 0xFE})
        testing.expect(t, round_trips(c), "standard id limit should round trip")
        f := can.FD_Standard_BRS{id = id}
        _ = can.set_length(&f, 64)
        testing.expect(t, round_trips(f), "standard id limit with 64 bytes should round trip")
    }
    extended_ids := [?]u32{0, 1, 0x7FF_FFFF, 0x1FFF_FFFF}
    for id in extended_ids {
        e := can.FD_Extended_BRS{id = id}
        _ = can.set_length(&e, 64)
        testing.expect(t, round_trips(e), "extended id limit should round trip")
        r := can.Remote_Extended{id = id}
        _ = can.set_length(&r, 8)
        testing.expect(t, round_trips(r), "extended remote id limit should round trip")
    }

    over := can.Classic_Standard{id = 0x800}
    buf: [can.MAX_ENCODED]u8
    _, err := can.encode_frame(over, &buf)
    testing.expect_value(t, err, can.Error.Invalid_Frame)
}

// Bytes the decoder's branches look at, plus neighbours it should reject. CR and BEL are left out: the reader splits on
// them before a line reaches the decoder.
@(private)
fuzz_chars := "0123456789abcdefABCDEFtTrRdDbBxXgGzZ -:_+"

fuzz_byte :: proc(r: ^Rng) -> u8 {
    if rng_below(r, 4) != 0 do return fuzz_chars[rng_below(r, len(fuzz_chars))]
    for {
        c := u8(rng_next(r))
        if c != '\r' && c != 0x07 do return c
    }
}

// Applies one random edit to `line`: replace, insert, delete or truncate a byte.
mutate :: proc(r: ^Rng, line: ^[dynamic]u8) {
    switch rng_below(r, 4) {
    case 0:
        if len(line) > 0 do line[rng_below(r, len(line))] = fuzz_byte(r)
    case 1:
        inject_at(line, rng_below(r, len(line) + 1), fuzz_byte(r))
    case 2:
        if len(line) > 0 do ordered_remove(line, rng_below(r, len(line)))
    case 3:
        if len(line) > 0 do resize(line, rng_below(r, len(line)))
    }
}

// Reports whether `line` is the text of `f`, with hex digits in either case. The command letter is case sensitive.
line_matches_frame :: proc(line: []u8, f: can.Frame) -> bool {
    buf: [can.MAX_ENCODED]u8
    n, err := can.encode_frame(f, &buf)
    if err != .None || n - 1 != len(line) || line[0] != buf[0] do return false
    for i in 1 ..< len(line) {
        c := line[i]
        if 'a' <= c && c <= 'f' do c -= 'a' - 'A'
        if c != buf[i] do return false
    }
    return true
}

// Valid frames with a few random edits, and random garbage. The decoder must either reject the line with
// `.Malformed_Reply`, or accept it as a frame whose text is the line. Nothing else may happen.
@(test)
test_fuzz_decoder_accepts_only_what_it_encodes :: proc(t: ^testing.T) {
    rng := Rng{state = 0x0BAD_5EED_0000_0001}
    line: [dynamic]u8
    defer delete(line)

    accepted, rejected, bad := 0, 0, 0
    for _ in 0 ..< 100_000 {
        clear(&line)
        if rng_below(&rng, 3) == 0 {
            for _ in 0 ..< rng_below(&rng, 24) do append(&line, fuzz_byte(&rng))
        } else {
            buf: [can.MAX_ENCODED]u8
            n, _ := can.encode_frame(random_frame(&rng), &buf)
            append(&line, ..buf[:n - 1])
            for _ in 0 ..< 1 + rng_below(&rng, 3) do mutate(&rng, &line)
        }

        f, err := can.decode_frame(line[:])
        if err != .None {
            if err != .Malformed_Reply do bad += 1
            rejected += 1
            continue
        }
        accepted += 1
        if !line_matches_frame(line[:], f) do bad += 1
    }
    testing.expectf(t, bad == 0, "%d lines were rejected with the wrong error, or accepted as a different frame", bad)
    testing.expect(t, accepted > 1000, "the mutations should still produce many valid lines")
    testing.expect(t, rejected > 1000, "the mutations should produce many invalid lines")
}

// Valid frames mixed with random bytes, about `size` bytes in all.
@(private = "file")
mixed_stream :: proc(r: ^Rng, size: int) -> [dynamic]u8 {
    stream: [dynamic]u8
    for len(stream) < size {
        if rng_below(r, 3) == 0 {
            for _ in 0 ..< 1 + rng_below(r, 12) do append(&stream, fuzz_byte(r))
            continue
        }
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(random_frame(r), &buf)
        append(&stream, ..buf[:n])
    }
    return stream
}

// Appends each frame the device has received, encoded, to `log`.
@(private = "file")
drain_into :: proc(d: ^can.Device, log: ^[dynamic]u8) {
    for {
        f, ok := can.receive(d)
        if !ok do break
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(f, &buf)
        append(log, ..buf[:n])
    }
}

// Feeds `stream` to `d` in one call if `max_piece` is 0, or in pieces of 1 to `max_piece` bytes otherwise.
@(private = "file")
feed_pieces :: proc(d: ^can.Device, stream: []u8, r: ^Rng, max_piece: int) {
    if max_piece == 0 {
        can.feed_bytes(d, stream)
        return
    }
    pos := 0
    for pos < len(stream) {
        n := min(1 + rng_below(r, max_piece), len(stream) - pos)
        can.feed_bytes(d, stream[pos:pos + n])
        pos += n
    }
}

// The reader's result on a byte stream must not depend on how the bytes arrive. Feeds one mixed stream in a single call
// and again in random pieces, and compares the frames received and the malformed lines reported.
@(test)
test_fuzz_reader_ignores_read_boundaries :: proc(t: ^testing.T) {
    rng := Rng{state = 0x5EED_0F_5F00D}
    stream := mixed_stream(&rng, 12_000)
    defer delete(stream)

    whole_log, pieces_log: [dynamic]u8
    defer delete(whole_log)
    defer delete(pieces_log)

    reset_seen()
    whole := new_fake_device()
    feed_pieces(whole, stream[:], &rng, 0)
    drain_into(whole, &whole_log)
    whole_malformed := seen_errors[.Malformed_Reply]
    free_fake_device(whole)

    reset_seen()
    pieces := new_fake_device()
    feed_pieces(pieces, stream[:], &rng, 300)
    drain_into(pieces, &pieces_log)
    pieces_malformed := seen_errors[.Malformed_Reply]
    free_fake_device(pieces)

    testing.expect(t, whole_malformed > 0, "the stream should contain malformed lines")
    testing.expect_value(t, pieces_malformed, whole_malformed)
    testing.expect(t, len(whole_log) > 0, "the stream should contain frames")
    testing.expect(t, string(whole_log[:]) == string(pieces_log[:]), "the frames received should not depend on read sizes")
}

// Regression: a single feed larger than RX_LIMIT used to be treated as one overlong line, so valid frames in it were lost.
@(test)
test_fuzz_large_feed_keeps_its_frames :: proc(t: ^testing.T) {
    reset_seen()
    defer free_seen_drops()
    d := new_fake_device()
    defer free_fake_device(d)

    stream: [dynamic]u8
    defer delete(stream)
    sent := can.RX_CAPACITY + 2000
    for i in 0 ..< sent {
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(can.Classic_Standard{id = u32(i % 0x800)}, &buf)
        append(&stream, ..buf[:n])
    }
    can.feed_bytes(d, stream[:])

    // The queue holds RX_CAPACITY frames, so the rest are dropped and counted. Together they must account for every frame.
    received := 0
    for {
        if _, ok := can.receive(d); !ok do break
        received += 1
    }
    testing.expect_value(t, seen_errors[.Malformed_Reply], 0)
    testing.expect_value(t, u64(received) + can.dropped_frames(d), u64(sent))
}

// Regression: every CR after an overlong run used to recurse once, so a long run of them overflowed the stack.
@(test)
test_fuzz_terminator_flood_does_not_recurse :: proc(t: ^testing.T) {
    reset_seen()
    d := new_fake_device()
    defer free_fake_device(d)

    flood := make([]u8, 1 << 20)
    defer delete(flood)
    for i in 0 ..< len(flood) do flood[i] = '\r'
    can.feed_bytes(d, flood)

    // Each stray CR is one reply that no command waits for, so each is reported once.
    testing.expect_value(t, seen_errors[.Malformed_Reply], len(flood))
    testing.expect_value(t, d._failure, can.Error.None)
}

// The receive queue against a plain reference list, through a random mix of pushes and pops. Pushes outnumber pops, so
// the queue fills and drops often.
@(test)
test_fuzz_rx_queue_matches_model :: proc(t: ^testing.T) {
    rng := Rng{state = 0xA11_0C_A7E_0001}
    q := new(can.Rx_Queue)
    defer free(q)
    model: [dynamic]u32
    defer delete(model)

    drops := 0
    mismatches := 0
    for step in 0 ..< 200_000 {
        if rng_below(&rng, 3) != 0 {
            id := u32(step % 0x800)
            want_drop := len(model) == can.RX_CAPACITY
            want_id: u32
            if want_drop {
                want_id = model[0]
                ordered_remove(&model, 0)
            }
            append(&model, id)

            dropped, full := can.rx_push(q, can.Classic_Standard{id = id})
            if full != want_drop || (full && frame_id(dropped) != want_id) do mismatches += 1
            if full do drops += 1
        } else {
            f, ok := can.rx_pop(q)
            if ok != (len(model) > 0) {
                mismatches += 1
                continue
            }
            if ok {
                if frame_id(f) != model[0] do mismatches += 1
                ordered_remove(&model, 0)
            }
        }
    }
    testing.expect_value(t, mismatches, 0)
    testing.expect(t, drops > 1000, "the queue should fill and drop many frames")
}
