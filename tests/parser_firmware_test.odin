package tests

import "core:testing"
import "core:time"
import can ".."

// Behaviour of the adapter's parser that is wrong, pinned so the tests notice when it changes. Each case was observed on
// firmware V1.0.0.0, with the frame the peer received. These tests don't say the behaviour is right. If the firmware
// changes, they fail: update the table to the new behaviour, or change the test to expect a refusal.
//
// Out-of-range ids are refused by `encode_frame`, so `transmit` never sends them. Only raw lines can produce them.

@(private = "file")
Garbled :: struct {
    sent:     string, // the line sent, without its CR
    received: string, // the frame the peer received, in SLCAN text
}

// Standard ids of 0x800 and above, and extended ids of 0x20000000 and above. The adapter acknowledges them, and the peer
// receives a remote frame, or a data frame with a bit dropped.
@(private = "file")
ID_RANGE_CASES := [?]Garbled {
    {"t8000", "r0000"},
    {"t8001AA", "r0001"},
    {"tFFF1AA", "r7FF1"},
    {"d8000", "r0000"},
    {"b8001AA", "r0001"},
    {"d8101AA", "r0101"},
    {"T200000000", "R000000000"},
    {"TFFFFFFFF0", "R1FFFFFFF0"},
    {"T400000000", "T000000000"},
}

// Ids in range, for comparison with the cases above. These arrive unchanged.
@(private = "file")
IN_RANGE_CASES := [?]Garbled {
    {"t7FF0", "t7FF0"},
    {"t3FF0", "t3FF0"},
    {"T1FFFFFFF0", "T1FFFFFFF0"},
}

// Data with characters that aren't hex digits. The adapter acknowledges the line and sends different data.
@(private = "file")
HEX_CASES := [?]Garbled {
    {"T1CBB56F63A0CB+E", "T1CBB56F63A0CBBE"},
    {"R041D,14B3", "R041FC14B3"},
    {"T092F77EB4A-B08942", "T092F77EB49DB08942"},
}

// Sends `c.sent` from `p.a`, and checks that the adapter acknowledges it and `p.b` receives exactly `c.received`.
@(private = "file")
check_garbled :: proc(t: ^testing.T, p: ^Pair, c: Garbled) {
    line: [dynamic]u8
    defer delete(line)
    append(&line, ..transmute([]u8)c.sent)
    append(&line, '\r')

    reply := can.send_raw(p.a, line[:])
    testing.expectf(t, reply == .None, "%s: adapter replied %v, expected acknowledgement", c.sent, reply)
    if reply != .None do return

    got, ok := next_frame(p.b, 200 * time.Millisecond)
    if !ok {
        testing.expectf(t, false, "%s: no frame reached the peer", c.sent)
        return
    }
    buf: [can.MAX_ENCODED]u8
    n, err := can.encode_frame(got, &buf)
    testing.expect_value(t, err, can.Error.None)
    testing.expectf(t, string(buf[:n - 1]) == c.received, "%s: peer received %s, expected %s", c.sent, string(buf[:n - 1]), c.received)
}

@(test)
test_firmware_maps_out_of_range_ids :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    for c in ID_RANGE_CASES do check_garbled(t, &p, c)
    for c in IN_RANGE_CASES do check_garbled(t, &p, c)
}

@(test)
test_firmware_garbles_non_hex_data :: proc(t: ^testing.T) {
    p: Pair
    if !open_pair(t, &p) do return
    defer close_pair(&p)
    defer reset_pair(&p)

    for c in HEX_CASES do check_garbled(t, &p, c)
}
