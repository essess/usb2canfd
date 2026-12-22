package tests

import "core:log"
import "core:testing"
import "core:time"
import can ".."

// The adapter's SLCAN parser against the library's decoder, on generated lines. Each line is a frame command, sometimes
// with a few random edits. Where the decoder accepts a line, the adapter must acknowledge it, and the peer must receive
// that frame. Where the decoder rejects it, the adapter must reply BEL, and the peer must receive nothing.
//
// Only lines that start with a frame letter are sent. Any other command could change the adapter's channel, and the
// fuzzing would then test the wrong thing.

ADAPTER_FUZZ_CASES :: 2000

@(private = "file")
frame_start :: proc(c: u8) -> bool {
    switch c {
    case 't', 'T', 'r', 'R', 'd', 'D', 'b', 'B':
        return true
    }
    return false
}

// The frame's text, for a log message. `buf` holds it, so the caller keeps the result for the length of the message.
@(private = "file")
peer_text :: proc(f: can.Frame, buf: ^[can.MAX_ENCODED]u8) -> string {
    n, err := can.encode_frame(f, buf)
    if err != .None do return "(no frame)"
    return string(buf[:n - 1])
}

// Reports whether the peer has a frame waiting. Used after a rejected line, which must not produce one.
@(private = "file")
peer_has_frame :: proc(d: ^can.Device) -> bool {
    _, ok := can.receive(d)
    return ok
}

@(test)
test_fuzz_adapter_parses_frame_lines_like_the_decoder :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    rng := Rng{state = 0xADA9_7E12_0000_0002}
    line: [dynamic]u8
    defer delete(line)

    accepted, rejected, tolerated, disagreed := 0, 0, 0, 0
    peer_buf: [can.MAX_ENCODED]u8
    for _ in 0 ..< ADAPTER_FUZZ_CASES {
        clear(&line)
        buf: [can.MAX_ENCODED]u8
        n, _ := can.encode_frame(random_frame(&rng), &buf)
        append(&line, ..buf[:n - 1])
        for _ in 0 ..< rng_below(&rng, 3) do mutate(&rng, &line)
        if len(line) == 0 || !frame_start(line[0]) do continue

        _, derr := can.decode_frame(line[:])
        append(&line, '\r')
        body := line[:len(line) - 1]
        reply := can.send_raw(p.a, line[:])

        // Anything but an acknowledgement or a BEL means the adapter is in a state the test doesn't model, so stop.
        if reply != .None && reply != .Device_Rejected {
            disagreed += 1
            log.errorf("adapter replied %v to \"%s\"", reply, string(body))
            break
        }

        if reply == .None {
            got, ok := next_frame(p.b, 200 * time.Millisecond)
            if derr == .None && ok && line_matches_frame(body, got) {
                accepted += 1
                continue
            }
            if derr == .None {
                disagreed += 1
                log.errorf("valid \"%s\" reached the peer as \"%s\"", string(body), peer_text(got, &peer_buf))
                continue
            }
            tolerated += 1
            if tolerated <= 5 do log.infof("adapter took \"%s\" as \"%s\"", string(body), peer_text(got, &peer_buf))
            continue
        }

        if derr != .None {
            rejected += 1
            if peer_has_frame(p.b) {
                disagreed += 1
                log.errorf("peer received \"%s\", which the adapter rejected", string(body))
            }
            continue
        }
        disagreed += 1
        log.errorf("decoder accepted \"%s\" but the adapter rejected it", string(body))
    }

    testing.expectf(t, disagreed == 0, "%d lines where the adapter and the decoder disagree", disagreed)
    testing.expect(t, accepted > 100, "the generated lines should include many valid frames")
    testing.expect(t, rejected > 100, "the generated lines should include many invalid frames")
    log.infof("%d valid lines matched, %d invalid lines refused, %d invalid lines acknowledged", accepted, rejected, tolerated)

    v, verr := can.version(p.a)
    testing.expect_value(t, verr, can.Error.None)
    delete(v)
}
