package usb2canfd

// Channel mode. A silent (listen-only) node doesn't transmit or acknowledge frames. A frame nobody acknowledges is normally discarded by every receiver, silent ones included.
Mode :: enum {
    Normal,
    Silent,
}

@(private)
NOMINAL_CODES := [?]struct {
    bps:  u32,
    code: u8,
}{
    {5_000, 'D'},
    {10_000, '0'},
    {20_000, '1'},
    {33_333, 'C'},
    {50_000, '2'},
    {62_500, 'B'},
    {75_000, 'A'},
    {83_333, '9'},
    {100_000, '3'},
    {125_000, '4'},
    {250_000, '5'},
    {500_000, '6'},
    {800_000, '7'},
    {1_000_000, '8'},
}

@(private)
DATA_CODES := [?]struct {
    bps:  u32,
    code: u8,
}{
    {1_000_000, '1'},
    {2_000_000, '2'},
    {3_000_000, '3'},
    {4_000_000, '4'},
    {5_000_000, '5'},
}

// The set_* procedures below all follow the same pattern. They validate their arguments first, returning
// `.Invalid_Parameter` without touching the adapter if a value is out of range. Otherwise they close the channel, send
// the change, and reopen it, so they can also return any error of a command, see `Error`. They allocate nothing.

// Sets the nominal (arbitration) bitrate. `bps` must be an adapter preset: 5k, 10k, 20k, 33.3k, 50k, 62.5k, 75k, 83.3k,
// 100k, 125k, 250k, 500k, 800k or 1M bit/s. Any other value returns `.Invalid_Parameter` without touching the adapter.
// The channel is closed and reopened around the change.
set_nominal_bitrate :: proc(d: ^Device, bps: u32) -> Error {
    for entry in NOMINAL_CODES {
        if entry.bps == bps {
            cmd := [3]u8{'S', entry.code, '\r'}
            return configure(d, cmd[:])
        }
    }
    return .Invalid_Parameter
}

// Sets the CAN FD data-phase bitrate. `bps` must be 1M, 2M, 3M, 4M or 5M bit/s. Any other value returns
// `.Invalid_Parameter` without touching the adapter. The channel is closed and reopened around the change.
set_data_bitrate :: proc(d: ^Device, bps: u32) -> Error {
    for entry in DATA_CODES {
        if entry.bps == bps {
            cmd := [3]u8{'Y', entry.code, '\r'}
            return configure(d, cmd[:])
        }
    }
    return .Invalid_Parameter
}

// Sets custom nominal timing. The CAN clock is 60 MHz divided by `div`, and `seg1` and `seg2` are in time quanta.
// Ranges: `div` 1 to 255, `seg1` 2 to 255, `seg2` 2 to 128. Out-of-range values return `.Invalid_Parameter`. The channel
// is closed and reopened around the change.
set_nominal_timing :: proc(d: ^Device, div, seg1, seg2: u8) -> Error {
    if div < 1 || seg1 < 2 || seg2 < 2 || seg2 > 0x80 do return .Invalid_Parameter
    cmd := timing_command('S', div, seg1, seg2)
    return configure(d, cmd[:])
}

// Sets custom CAN FD data-phase timing. The CAN clock is 60 MHz divided by `div`, and `seg1` and `seg2` are in time
// quanta. Ranges: `div` 1 to 32, `seg1` 1 to 32, `seg2` 1 to 16. Out-of-range values return `.Invalid_Parameter`. The
// channel is closed and reopened around the change.
set_data_timing :: proc(d: ^Device, div, seg1, seg2: u8) -> Error {
    if div < 1 || div > 0x20 || seg1 < 1 || seg1 > 0x20 || seg2 < 1 || seg2 > 0x10 do return .Invalid_Parameter
    cmd := timing_command('Y', div, seg1, seg2)
    return configure(d, cmd[:])
}

// Sets normal or silent mode. A silent node doesn't transmit or acknowledge frames. The channel is
// closed and reopened around the change.
set_mode :: proc(d: ^Device, mode: Mode) -> Error {
    flag: u8 = '0' if mode == .Normal else '1'
    cmd := [3]u8{'M', flag, '\r'}
    return configure(d, cmd[:])
}

// Turns automatic retransmission on or off. Off is the adapter's default. The vendor notes that enabling it is not
// recommended and may crash the adapter. The channel is closed and reopened around the change.
set_auto_retransmit :: proc(d: ^Device, enabled: bool) -> Error {
    flag: u8 = '1' if enabled else '0'
    cmd := [3]u8{'A', flag, '\r'}
    return configure(d, cmd[:])
}

// Sets the 11-bit acceptance filter. A frame is received when its id matches `id` under `mask`. A mask of 0 accepts
// everything. Values wider than 11 bits return `.Invalid_Parameter`. The channel is closed and reopened around the change.
set_standard_filter :: proc(d: ^Device, id, mask: u32) -> Error {
    if id > 0x7FF || mask > 0x7FF do return .Invalid_Parameter
    cmd: [8]u8
    cmd[0] = 'f'
    put_hex(cmd[1:4], id, 3)
    put_hex(cmd[4:7], mask, 3)
    cmd[7] = '\r'
    return configure(d, cmd[:])
}

// Sets the 29-bit acceptance filter, with the same rule as the standard filter. Values wider than 29 bits return
// `.Invalid_Parameter`. The channel is closed and reopened around the change.
set_extended_filter :: proc(d: ^Device, id, mask: u32) -> Error {
    if id > 0x1FFF_FFFF || mask > 0x1FFF_FFFF do return .Invalid_Parameter
    cmd: [18]u8
    cmd[0] = 'F'
    put_hex(cmd[1:9], id, 8)
    put_hex(cmd[9:17], mask, 8)
    cmd[17] = '\r'
    return configure(d, cmd[:])
}

// Closes the channel, sends each command, and reopens the channel. Every command is sent even if an earlier one
// fails. The first error is returned.
@(private)
configure :: proc(d: ^Device, cmds: ..[]u8) -> Error {
    close_cmd := [2]u8{'C', '\r'}
    open_cmd := [2]u8{'O', '\r'}
    if _, err := _command(d, close_cmd[:], .Ack, DEFAULT_TIMEOUT); err != .None do return err

    result := Error.None
    for cmd in cmds {
        if _, err := _command(d, cmd, .Ack, DEFAULT_TIMEOUT); err != .None && result == .None do result = err
    }
    if _, err := _command(d, open_cmd[:], .Ack, DEFAULT_TIMEOUT); err != .None && result == .None do result = err
    return result
}

// Builds `<c>ddxxyy<CR>`: divider, segment 1 and segment 2 as two hex digits each.
@(private)
timing_command :: proc(c: u8, div, seg1, seg2: u8) -> [8]u8 {
    cmd: [8]u8
    cmd[0] = c
    put_hex(cmd[1:3], u32(div), 2)
    put_hex(cmd[3:5], u32(seg1), 2)
    put_hex(cmd[5:7], u32(seg2), 2)
    cmd[7] = '\r'
    return cmd
}

// Writes `v` into `out` as `digits` uppercase hex digits.
@(private)
put_hex :: proc(out: []u8, v: u32, digits: int) {
    hex := "0123456789ABCDEF"
    for i in 0 ..< digits {
        out[digits - 1 - i] = hex[(v >> uint(4 * i)) & 0xF]
    }
}
