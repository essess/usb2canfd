package usb2canfd

import "core:relative"

// Largest data length, in bytes, of any frame.
MAX_DATA :: 64

// Upper bound on one encoded frame: command, 8 id digits, length code, 128 data digits, CR.
MAX_ENCODED :: 1 + 8 + 1 + 2 * MAX_DATA + 1

// The data slice is stored as an offset from its own address, so it still points into the frame's `_buf` after the
// frame is copied. Use `payload` to read it and `set_payload` or `set_length` to change it.
Payload :: relative.Slice([]u8, i32)

// Classic CAN data frame with an 11-bit identifier. Data is 0 to 8 bytes.
Classic_Standard :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// Classic CAN data frame with a 29-bit identifier. Data is 0 to 8 bytes.
Classic_Extended :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// Classic CAN remote frame with an 11-bit identifier. It carries no data: the slice length is the DLC, 0 to 8.
Remote_Standard :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// Classic CAN remote frame with a 29-bit identifier. It carries no data: the slice length is the DLC, 0 to 8.
Remote_Extended :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// CAN FD data frame with an 11-bit identifier and the bitrate switch off, so the whole frame runs at the nominal
// bitrate. Data is 0 to 64 bytes, in the CAN FD lengths 0 to 8, 12, 16, 20, 24, 32, 48 and 64.
FD_Standard :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// CAN FD data frame with an 11-bit identifier and the bitrate switch on, so the data phase runs at the data bitrate.
// Data is 0 to 64 bytes, in the CAN FD lengths 0 to 8, 12, 16, 20, 24, 32, 48 and 64.
FD_Standard_BRS :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// CAN FD data frame with a 29-bit identifier and the bitrate switch off, so the whole frame runs at the nominal
// bitrate. Data is 0 to 64 bytes, in the CAN FD lengths 0 to 8, 12, 16, 20, 24, 32, 48 and 64.
FD_Extended :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// CAN FD data frame with a 29-bit identifier and the bitrate switch on, so the data phase runs at the data bitrate.
// Data is 0 to 64 bytes, in the CAN FD lengths 0 to 8, 12, 16, 20, 24, 32, 48 and 64.
FD_Extended_BRS :: struct {
    id:   u32,
    _buf:  [MAX_DATA]u8,
    data: Payload,
}

// A CAN frame of one of eight kinds. Every variant has the same 64-byte buffer, and its length is the length of its
// `data` slice (the DLC for remote frames). Read a received frame with `switch &v in frame`, or `#partial switch` if
// you handle only some kinds.
//
// Memory: a frame is a plain value with its buffer inline. No variant allocates, so copying, returning, queueing or
// transmitting a frame never touches the heap, and there's nothing to free. The `data` slice is relative, so it stays
// valid after a copy.
Frame :: union {
    Classic_Standard,
    Classic_Extended,
    Remote_Standard,
    Remote_Extended,
    FD_Standard,
    FD_Standard_BRS,
    FD_Extended,
    FD_Extended_BRS,
}

// Errors returned by the API, and passed to the error handler (see `set_error_handler`).
Error :: enum {
    // success
    None,
    // the frame can't be encoded: id too wide, data too long for its kind, or not a CAN FD length. Nothing is sent.
    Invalid_Frame,
    // the serial port couldn't be opened
    Open_Failed,
    // the serial port couldn't be configured
    Configure_Failed,
    // writing to the serial port failed or stalled. A partial command may have reached the adapter. The device stops
    // accepting commands until `recover_device` succeeds.
    Write_Failed,
    // reading from the serial port failed. The reader has stopped, and the error handler is called with this. The
    // device stops accepting commands until `recover_device` succeeds.
    Read_Failed,
    // no reply arrived in time. The outcome of the command is unknown. If the reply is still owed after the next command
    // waits, the device stops accepting commands until `recover_device` is called.
    Timeout,
    // the adapter replied BEL, so it rejected the frame or command
    Device_Rejected,
    // a reply didn't match the command waiting for it, or a line that isn't a reply or a valid frame arrived. A command
    // that gets one fails with this, and the device stops accepting commands until `recover_device` succeeds. A malformed
    // frame line is dropped and reported to the error handler, and the device keeps working.
    Malformed_Reply,
    // a received frame was dropped because the receive queue was full. The error handler gets the dropped frame.
    Drop,
    // a setting is outside the values the adapter supports. Nothing is sent.
    Invalid_Parameter,
}

// Returns the frame's data. Pass the address of a variant from `switch &v in frame`, so the slice refers to the frame's
// own buffer. For remote frames the length is the DLC, and no data is carried. The slice is valid while the frame is.
payload :: proc(f: ^$T) -> []u8 {
    return relative.get(&f.data)
}

// Copies `bytes` into the frame's buffer and sets the data length to `len(bytes)`. Returns false, and changes nothing,
// if `bytes` is longer than 64. The length rules for each kind are checked by `transmit`, not here.
set_payload :: proc(f: ^$T, bytes: []u8) -> bool {
    if len(bytes) > MAX_DATA do return false
    n := copy(f._buf[:], bytes)
    relative.set(&f.data, f._buf[:n])
    return true
}

// Sets the data length to `n` without changing the bytes. For remote frames this is the DLC. Returns false, and changes
// nothing, if `n` is outside 0 to 64.
set_length :: proc(f: ^$T, n: int) -> bool {
    if n < 0 || n > MAX_DATA do return false
    relative.set(&f.data, f._buf[:n])
    return true
}

@(private)
HEX_UPPER := "0123456789ABCDEF"

@(private)
fd_length_code :: proc(n: int) -> (u8, bool) {
    switch n {
    case 0 ..= 8:
        return u8('0') + u8(n), true
    case 12:
        return '9', true
    case 16:
        return 'A', true
    case 20:
        return 'B', true
    case 24:
        return 'C', true
    case 32:
        return 'D', true
    case 48:
        return 'E', true
    case 64:
        return 'F', true
    }
    return 0, false
}

@(private)
fd_length_from_code :: proc(c: u8) -> (int, bool) {
    switch c {
    case '0' ..= '8':
        return int(c - '0'), true
    case '9':
        return 12, true
    case 'A':
        return 16, true
    case 'B':
        return 20, true
    case 'C':
        return 24, true
    case 'D':
        return 32, true
    case 'E':
        return 48, true
    case 'F':
        return 64, true
    }
    return 0, false
}

@(private)
hex_value :: proc(c: u8) -> (u8, bool) {
    switch c {
    case '0' ..= '9':
        return c - '0', true
    case 'a' ..= 'f':
        return c - 'a' + 10, true
    case 'A' ..= 'F':
        return c - 'A' + 10, true
    }
    return 0, false
}

@(private)
id_fits :: proc(id: u32, extended: bool) -> bool {
    return id <= 0x1FFF_FFFF if extended else id <= 0x7FF
}

// Writes one SLCAN frame command, including the trailing CR, into `out`, which the caller owns and must be MAX_ENCODED
// bytes. Allocates nothing, and reads the frame only. Returns `.Invalid_Frame` if the frame can't be represented. Not
// part of the supported API.
encode_frame :: proc(f: Frame, out: ^[MAX_ENCODED]u8) -> (n: int, err: Error) {
    if f == nil do return 0, .Invalid_Frame
    frame := f
    switch &v in frame {
    case Classic_Standard:
        return encode_classic(out, false, v.id, payload(&v))
    case Classic_Extended:
        return encode_classic(out, true, v.id, payload(&v))
    case Remote_Standard:
        return encode_remote(out, false, v.id, len(payload(&v)))
    case Remote_Extended:
        return encode_remote(out, true, v.id, len(payload(&v)))
    case FD_Standard:
        return encode_fd(out, false, false, v.id, payload(&v))
    case FD_Standard_BRS:
        return encode_fd(out, false, true, v.id, payload(&v))
    case FD_Extended:
        return encode_fd(out, true, false, v.id, payload(&v))
    case FD_Extended_BRS:
        return encode_fd(out, true, true, v.id, payload(&v))
    }
    return 0, .Invalid_Frame
}

@(private)
encode_classic :: proc(out: ^[MAX_ENCODED]u8, extended: bool, id: u32, data: []u8) -> (int, Error) {
    if !id_fits(id, extended) || len(data) > 8 do return 0, .Invalid_Frame
    cmd: u8 = 'T' if extended else 't'
    return write_frame(out, cmd, id, extended, u8('0') + u8(len(data)), data)
}

@(private)
encode_remote :: proc(out: ^[MAX_ENCODED]u8, extended: bool, id: u32, dlc: int) -> (int, Error) {
    if !id_fits(id, extended) || dlc < 0 || dlc > 8 do return 0, .Invalid_Frame
    cmd: u8 = 'R' if extended else 'r'
    return write_frame(out, cmd, id, extended, u8('0') + u8(dlc), nil)
}

@(private)
encode_fd :: proc(out: ^[MAX_ENCODED]u8, extended: bool, brs: bool, id: u32, data: []u8) -> (int, Error) {
    if !id_fits(id, extended) || len(data) > MAX_DATA do return 0, .Invalid_Frame
    len_code, ok := fd_length_code(len(data))
    if !ok do return 0, .Invalid_Frame
    cmd: u8
    switch {
    case brs && extended:
        cmd = 'B'
    case brs:
        cmd = 'b'
    case extended:
        cmd = 'D'
    case:
        cmd = 'd'
    }
    return write_frame(out, cmd, id, extended, len_code, data)
}

@(private)
write_frame :: proc(out: ^[MAX_ENCODED]u8, cmd: u8, id: u32, extended: bool, len_code: u8, data: []u8) -> (n: int, err: Error) {
    out[n] = cmd
    n += 1
    id_digits := 8 if extended else 3
    for i := id_digits - 1; i >= 0; i -= 1 {
        out[n] = HEX_UPPER[(id >> uint(i * 4)) & 0xF]
        n += 1
    }
    out[n] = len_code
    n += 1
    for b in data {
        out[n] = HEX_UPPER[b >> 4]
        out[n + 1] = HEX_UPPER[b & 0xF]
        n += 2
    }
    out[n] = '\r'
    n += 1
    return n, .None
}

// Parses one SLCAN frame line. `line` must not include the trailing CR. Allocates nothing: the returned frame owns its
// data, copied into its own buffer, and `line` is only read. Returns `.Malformed_Reply` for a line that isn't a valid
// frame. Not part of the supported API.
decode_frame :: proc(line: []u8) -> (f: Frame, err: Error) {
    if len(line) < 1 do return nil, .Malformed_Reply

    ext, remote, fd, brs := false, false, false, false
    switch line[0] {
    case 't':
    case 'T':
        ext = true
    case 'r':
        remote = true
    case 'R':
        ext, remote = true, true
    case 'd':
        fd = true
    case 'D':
        fd, ext = true, true
    case 'b':
        fd, brs = true, true
    case 'B':
        fd, brs, ext = true, true, true
    case:
        return nil, .Malformed_Reply
    }

    id_digits := 8 if ext else 3
    if len(line) < 1 + id_digits + 1 do return nil, .Malformed_Reply

    id: u32
    for i in 0 ..< id_digits {
        v, ok := hex_value(line[1 + i])
        if !ok do return nil, .Malformed_Reply
        id = id << 4 | u32(v)
    }
    if !id_fits(id, ext) do return nil, .Malformed_Reply

    pos := 1 + id_digits
    n: int
    ok: bool
    if fd {
        n, ok = fd_length_from_code(line[pos])
    } else {
        if line[pos] < '0' || line[pos] > '8' do return nil, .Malformed_Reply
        n, ok = int(line[pos] - '0'), true
    }
    if !ok do return nil, .Malformed_Reply
    pos += 1

    if remote {
        if len(line) != pos do return nil, .Malformed_Reply
        if ext {
            r := Remote_Extended{id = id}
            _ = set_length(&r, n)
            return r, .None
        }
        r := Remote_Standard{id = id}
        _ = set_length(&r, n)
        return r, .None
    }
    if len(line) != pos + 2 * n do return nil, .Malformed_Reply

    data: [MAX_DATA]u8
    if !decode_hex(line[pos:], data[:n]) do return nil, .Malformed_Reply
    if fd {
        switch {
        case ext && brs:
            v := FD_Extended_BRS{id = id}
            _ = set_payload(&v, data[:n])
            return v, .None
        case ext:
            v := FD_Extended{id = id}
            _ = set_payload(&v, data[:n])
            return v, .None
        case brs:
            v := FD_Standard_BRS{id = id}
            _ = set_payload(&v, data[:n])
            return v, .None
        case:
            v := FD_Standard{id = id}
            _ = set_payload(&v, data[:n])
            return v, .None
        }
    }
    if ext {
        v := Classic_Extended{id = id}
        _ = set_payload(&v, data[:n])
        return v, .None
    }
    v := Classic_Standard{id = id}
    _ = set_payload(&v, data[:n])
    return v, .None
}

@(private)
decode_hex :: proc(src: []u8, dst: []u8) -> bool {
    for i in 0 ..< len(dst) {
        hi, ok_hi := hex_value(src[2 * i])
        lo, ok_lo := hex_value(src[2 * i + 1])
        if !ok_hi || !ok_lo do return false
        dst[i] = hi << 4 | lo
    }
    return true
}
