package slcan_text

// Encodes frames to SLCAN text, decodes the text back, and shows what the codec rejects. It needs no adapter.

import "core:fmt"
import can "../.."

// Encodes `f`, decodes the text without its trailing CR, and checks that re-encoding gives the same text.
round_trip :: proc(label: string, f: can.Frame) {
    buf: [can.MAX_ENCODED]u8
    n, err := can.encode_frame(f, &buf)
    if err != .None {
        fmt.printfln("%-24s encode failed: %v", label, err)
        return
    }
    text := string(buf[:n])
    fmt.printfln("%-24s encode  %q", label, text)

    back, derr := can.decode_frame(buf[:n - 1])
    if derr != .None {
        fmt.printfln("%-24s decode failed: %v", label, derr)
        return
    }
    again: [can.MAX_ENCODED]u8
    m, _ := can.encode_frame(back, &again)
    fmt.printfln("%-24s round trip %s", label, "ok" if string(again[:m]) == text else "MISMATCH")
}

main :: proc() {
    classic := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&classic, {0xDE, 0xAD})
    round_trip("classic standard", classic)

    ext := can.Classic_Extended{id = 0x1ABC_DEF0}
    _ = can.set_payload(&ext, {0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08})
    round_trip("classic extended", ext)

    remote := can.Remote_Standard{id = 0x123}
    _ = can.set_length(&remote, 4)
    round_trip("remote standard, DLC 4", remote)

    fd := can.FD_Extended_BRS{id = 0x1FFF_FFFF}
    fd_bytes: [12]u8
    for i in 0 ..< len(fd_bytes) do fd_bytes[i] = u8(i)
    _ = can.set_payload(&fd, fd_bytes[:])
    round_trip("FD extended BRS, 12 B", fd)

    fd_full := can.FD_Standard{id = 0x42}
    full_bytes: [64]u8
    for i in 0 ..< len(full_bytes) do full_bytes[i] = u8(0xA0 + i % 16)
    _ = can.set_payload(&fd_full, full_bytes[:])
    round_trip("FD standard, 64 B", fd_full)

    fmt.println()
    fmt.println("rejected on encode:")

    too_big_id := can.Classic_Standard{id = 0x800}
    _ = can.set_payload(&too_big_id, {0x00})
    show_encode_error("standard id 0x800", too_big_id)

    nine := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&nine, {1, 2, 3, 4, 5, 6, 7, 8, 9})
    show_encode_error("classic with 9 bytes", nine)

    ten := can.FD_Standard{id = 0x123}
    _ = can.set_payload(&ten, {1, 2, 3, 4, 5, 6, 7, 8, 9, 10})
    show_encode_error("FD with 10 bytes", ten)

    var_nil: can.Frame
    show_encode_error("nil frame", var_nil)

    fmt.println()
    fmt.println("rejected on decode:")
    show_decode_error("too short", "t12")
    show_decode_error("trailing CR", "t1231DEAD\r")
    show_decode_error("unknown command", "x1231")
    show_decode_error("bad hex in id", "t12G1")
    show_decode_error("FD data cut short", "d1230A")
}

show_encode_error :: proc(label: string, f: can.Frame) {
    buf: [can.MAX_ENCODED]u8
    _, err := can.encode_frame(f, &buf)
    fmt.printfln("  %-24s %v", label, err)
}

show_decode_error :: proc(label: string, line: string) {
    _, err := can.decode_frame(transmute([]u8)line)
    fmt.printfln("  %-24s %v", label, err)
}
