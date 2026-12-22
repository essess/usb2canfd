package tests

import "core:testing"
import "core:time"
import can ".."

// The adapter checks that a frame's DLC, or FD length code, matches its number of data bytes. Each line in the matrix is
// either a control, where they match, or a mismatch. A control must be acknowledged, and the peer must receive exactly
// that frame. A mismatch must be refused with BEL, and nothing may reach the peer.
//
// The remote controls with a DLC above 0 need firmware that accepts them. V1.0.0.0 does, and V1.0.0.3 rejects them.

@(private = "file")
hex_upper := "0123456789ABCDEF"

// The number of data bytes each FD length code means. Codes 0 to 8 mean their own value.
@(private = "file")
fd_lengths := [16]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64}

// Data lengths tried for each FD code. Some match the code and some don't, including lengths the FD table doesn't have.
@(private = "file")
fd_trial_lengths := [?]int{0, 1, 3, 8, 9, 12, 16, 24, 64}

@(private = "file")
fd_prefixes := [?]string{"d123", "b123", "D12345678", "B12345678"}

// Writes `prefix`, then the hex digit `digit`, then `n` data bytes, then CR, into `line`.
@(private = "file")
build_line :: proc(line: ^[dynamic]u8, prefix: string, digit: int, n: int) {
    clear(line)
    append(line, ..transmute([]u8)prefix)
    append(line, hex_upper[digit])
    for i in 0 ..< n {
        append(line, hex_upper[(i * 7 + 10) % 16])
        append(line, hex_upper[(i * 3 + 5) % 16])
    }
    append(line, '\r')
}

// Sends one line from `p.a`. A control must be acknowledged, and `p.b` must receive it. A mismatch must be refused.
@(private = "file")
check_line :: proc(t: ^testing.T, p: ^Pair, line: []u8, control: bool) {
    text := string(line[:len(line) - 1])
    reply := can.send_raw(p.a, line)
    if control {
        testing.expectf(t, reply == .None, "%s: adapter replied %v, expected acknowledgement", text, reply)
        if reply != .None do return
        got, ok := next_frame(p.b, 200 * time.Millisecond)
        testing.expectf(t, ok && line_matches_frame(line[:len(line) - 1], got), "%s: peer didn't receive it", text)
        return
    }
    testing.expectf(t, reply == .Device_Rejected, "%s: adapter replied %v, expected BEL", text, reply)
    // Any other reply leaves the device failed. Clear it, so the rest of the matrix still runs.
    if reply != .Device_Rejected && reply != .None do _ = can.recover_device(p.a)
}

@(test)
test_parser_refuses_every_length_mismatch :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    line: [dynamic]u8
    defer delete(line)

    // Classic frames: DLC 0 to 8 against 0 to 8 data bytes, with standard and extended ids.
    for dlc in 0 ..= 8 {
        for n in 0 ..= 8 {
            build_line(&line, "t123", dlc, n)
            check_line(t, &p, line[:], dlc == n)
            build_line(&line, "T12345678", dlc, n)
            check_line(t, &p, line[:], dlc == n)
        }
    }

    // Remote frames carry no data, so the controls are the ones with no data after the DLC.
    for dlc in 0 ..= 8 {
        for n in 0 ..= 3 {
            build_line(&line, "r123", dlc, n)
            check_line(t, &p, line[:], n == 0)
            build_line(&line, "R12345678", dlc, n)
            check_line(t, &p, line[:], n == 0)
        }
    }

    // CAN FD, with and without BRS, standard and extended ids: each length code against each trial length.
    for prefix in fd_prefixes {
        for code in 0 ..< 16 {
            for n in fd_trial_lengths {
                build_line(&line, prefix, code, n)
                check_line(t, &p, line[:], fd_lengths[code] == n)
            }
        }
    }

    // Nothing refused may arrive late, after the last control.
    _, extra := next_frame(p.b, 100 * time.Millisecond)
    testing.expect(t, !extra, "a refused line reached the peer")
}
