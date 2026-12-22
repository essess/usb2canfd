package tests

import "core:testing"
import can ".."

encode_to_string :: proc(f: can.Frame, buf: ^[can.MAX_ENCODED]u8) -> (string, can.Error) {
    n, err := can.encode_frame(f, buf)
    return string(buf[:n]), err
}

check_invalid :: proc(t: ^testing.T, f: can.Frame) {
    buf: [can.MAX_ENCODED]u8
    _, err := can.encode_frame(f, &buf)
    testing.expect_value(t, err, can.Error.Invalid_Frame)
}

@(test)
test_encode_standard_data :: proc(t: ^testing.T) {
    f := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&f, {0xAA, 0xBB})
    buf: [can.MAX_ENCODED]u8
    s, err := encode_to_string(f, &buf)
    testing.expect_value(t, err, can.Error.None)
    testing.expect_value(t, s, "t1232AABB\r")
}

@(test)
test_encode_extended_remote :: proc(t: ^testing.T) {
    f := can.Remote_Extended{id = 0x1ABCDEF0}
    _ = can.set_length(&f, 4)
    buf: [can.MAX_ENCODED]u8
    s, err := encode_to_string(f, &buf)
    testing.expect_value(t, err, can.Error.None)
    testing.expect_value(t, s, "R1ABCDEF04\r")
}

@(test)
test_encode_fd_brs_max_length :: proc(t: ^testing.T) {
    bytes: [64]u8
    for i in 0 ..< 64 do bytes[i] = 0xAA if i % 2 == 0 else 0xBB
    f := can.FD_Standard_BRS{id = 0}
    testing.expect(t, can.set_payload(&f, bytes[:]), "64 bytes should fit")
    buf: [can.MAX_ENCODED]u8
    s, err := encode_to_string(f, &buf)
    testing.expect_value(t, err, can.Error.None)
    testing.expect_value(t, s[:5], "b000F")
    testing.expect_value(t, len(s), 5 + 128 + 1)
    testing.expect_value(t, s[len(s) - 1], '\r')
}

@(test)
test_fd_length_codes :: proc(t: ^testing.T) {
    cases := [?]struct {
        len:  int,
        code: u8,
    }{{0, '0'}, {8, '8'}, {12, '9'}, {16, 'A'}, {20, 'B'}, {24, 'C'}, {32, 'D'}, {48, 'E'}, {64, 'F'}}
    for c in cases {
        f := can.FD_Standard{id = 1}
        testing.expect(t, can.set_length(&f, c.len), "length should be valid")
        buf: [can.MAX_ENCODED]u8
        n, err := can.encode_frame(f, &buf)
        testing.expect_value(t, err, can.Error.None)
        testing.expect_value(t, buf[4], c.code)
        testing.expect_value(t, buf[n - 1], '\r')
    }
}

// Encoding, decoding and encoding again must give the same text. That checks the variant, the id, the length and the
// bytes, without comparing buffer bytes past the end of the data.
@(test)
test_round_trip :: proc(t: ^testing.T) {
    bytes: [64]u8
    for i in 0 ..< 64 do bytes[i] = u8(i * 3)

    c_std := can.Classic_Standard{id = 0x7FF}
    _ = can.set_payload(&c_std, bytes[:8])
    c_ext := can.Classic_Extended{id = 0x1FFF_FFFF}
    _ = can.set_payload(&c_ext, bytes[:8])
    r_std := can.Remote_Standard{id = 0x123}
    _ = can.set_length(&r_std, 3)
    r_ext := can.Remote_Extended{id = 0x1234_5678}
    _ = can.set_length(&r_ext, 0)
    fd_std := can.FD_Standard{id = 0x42}
    _ = can.set_payload(&fd_std, bytes[:])
    fd_brs := can.FD_Standard_BRS{id = 0x42}
    _ = can.set_payload(&fd_brs, bytes[:12])
    fd_ext := can.FD_Extended{id = 0x1ABC_DEF0}
    _ = can.set_payload(&fd_ext, bytes[:16])
    fd_ext_brs := can.FD_Extended_BRS{id = 0x1FFF_FFFF}
    _ = can.set_payload(&fd_ext_brs, bytes[:20])

    frames := [?]can.Frame{c_std, c_ext, r_std, r_ext, fd_std, fd_brs, fd_ext, fd_ext_brs}
    for original in frames {
        buf1: [can.MAX_ENCODED]u8
        n1, err1 := can.encode_frame(original, &buf1)
        testing.expect_value(t, err1, can.Error.None)
        decoded, derr := can.decode_frame(buf1[:n1 - 1])
        testing.expect_value(t, derr, can.Error.None)
        buf2: [can.MAX_ENCODED]u8
        n2, err2 := can.encode_frame(decoded, &buf2)
        testing.expect_value(t, err2, can.Error.None)
        testing.expect_value(t, string(buf2[:n2]), string(buf1[:n1]))
    }
}

@(test)
test_copied_frame_keeps_its_payload :: proc(t: ^testing.T) {
    f := can.Classic_Standard{id = 0x10}
    _ = can.set_payload(&f, {1, 2, 3})
    dup := f
    testing.expect_value(t, len(can.payload(&dup)), 3)
    testing.expect_value(t, can.payload(&dup)[2], u8(3))
    testing.expect_value(t, len(can.payload(&f)), 3)
}

@(test)
test_set_length_rejects_out_of_range :: proc(t: ^testing.T) {
    f := can.FD_Extended{id = 1}
    testing.expect(t, !can.set_length(&f, 65), "65 is longer than the buffer")
    testing.expect(t, !can.set_length(&f, -1), "negative length")
    testing.expect(t, can.set_length(&f, 64), "64 is the largest length")
}

@(test)
test_encode_rejects_invalid_frames :: proc(t: ^testing.T) {
    check_invalid(t, can.Classic_Standard{id = 0x800})
    check_invalid(t, can.Classic_Extended{id = 0x2000_0000})

    long := can.Classic_Standard{id = 0}
    _ = can.set_length(&long, 9)
    check_invalid(t, long)

    fd := can.FD_Standard{id = 0}
    _ = can.set_length(&fd, 13)
    check_invalid(t, fd)

    remote := can.Remote_Standard{id = 0}
    _ = can.set_length(&remote, 9)
    check_invalid(t, remote)

    remote_id := can.Remote_Standard{id = 0x800}
    check_invalid(t, remote_id)
}

@(test)
test_encode_rejects_nil_frame :: proc(t: ^testing.T) {
    buf: [can.MAX_ENCODED]u8
    _, err := can.encode_frame(nil, &buf)
    testing.expect_value(t, err, can.Error.Invalid_Frame)
}

@(test)
test_decode_rejects_malformed_lines :: proc(t: ^testing.T) {
    cases := [?]string{"", "x123", "t12", "t1234", "t1239", "t123AB", "t1232AA", "t8000", "T1FFFFFFFF", "b000F", "t1230A"}
    for line in cases {
        _, err := can.decode_frame(transmute([]u8)line)
        testing.expect_value(t, err, can.Error.Malformed_Reply)
    }
}

@(test)
test_decode_accepts_lowercase_hex :: proc(t: ^testing.T) {
    f, err := can.decode_frame(transmute([]u8)string("t40115a"))
    testing.expect_value(t, err, can.Error.None)
    c, ok := f.(can.Classic_Standard)
    testing.expect(t, ok && c.id == 0x401, "lowercase id should decode")
    testing.expect(t, ok && len(can.payload(&c)) == 1 && can.payload(&c)[0] == 0x5A, "lowercase data should decode")
}
