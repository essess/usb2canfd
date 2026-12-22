package loopback_stress

// Pushes every frame kind at its largest payload over a loopback pair, at each bitrate that kind can use, as fast as the
// API allows. Each run checks that every frame arrived once, in order, and intact. Bus load is worked out from the bit
// count of each frame on the wire, so the measured rate can be compared with 100% bus load for the same frames.
//
// Bit counts follow the ISO 11898-1 frame layout. Classic frames use exact bit stuffing. CAN FD uses normal stuffing for
// the arbitration field, ESI, DLC and data, and fixed stuffing for the stuff count and CRC. These are modelled, not
// measured on the wire.
//
// Usage: loopback_stress [<sender port> <receiver port> [seconds per run] [serial|batch]]
// With no ports, the first two adapters found by `find_all` are used, and the defaults apply. `serial` sends one frame at a time and waits for each acknowledgement. `batch` (the default) sends bursts with
// transmit_batch. Both adapters are set to each run's bitrates, and restored to 125 kbit/s nominal and 2 Mbit/s data on
// exit.

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:thread"
import "core:time"
import can "../.."

STD_ID :: 0x123
EXT_ID :: 0x1ABC_DEF0
DEFAULT_DATA_BPS :: 2_000_000
DRAIN_IDLE :: 300 * time.Millisecond
BURST :: 64 // frames per transmit_batch call

Send_Mode :: enum {
    Serial,
    Batch,
}

Kind :: enum {
    Classic_Std,
    Classic_Ext,
    Remote_Std,
    Remote_Ext,
    FD_Std,
    FD_Std_BRS,
    FD_Ext,
    FD_Ext_BRS,
}

Run :: struct {
    kind:    Kind,
    nominal: u32,
    data:    u32, // 0 unless the frame uses BRS
}

Result :: struct {
    run:          Run,
    sent:         int,
    acked:        int,
    rejected:     int,
    timeouts:     int,
    other_errors: int,
    received:     int,
    missing:      int,
    out_of_order: int,
    corrupt:      int,
    overflows:    int,
    echoes:       int,
    elapsed:      f64,
    bus_time:     f64,
    nominal_bits: f64, // average per acknowledged frame
    data_bits:    f64,
}

Rx_Stats :: struct {
    dev:          ^can.Device,
    kind:         Kind,
    received:     int,
    missing:      int, // frames missing from the sequence
    out_of_order: int, // frames whose sequence number was already passed
    corrupt:      int, // wrong kind, id, length or payload
    expected:     u32,
    stop:         bool, // atomic
}

on_error :: proc(err: can.Error, user: rawptr) {
    if err == .Drop do return
    fmt.eprintln("error:", err)
}

// Clears a failure so the run can go on. A lost reply costs its wait and is cleared without touching the port. Returns
// false if the device can't be recovered, which ends the run.
recover_after :: proc(d: ^can.Device, err: can.Error) -> bool {
    if err == .None || err == .Device_Rejected do return true
    rerr := can.recover_device(d)
    if rerr != .None do fmt.eprintfln("recover failed: %v", rerr)
    return rerr == .None
}

kind_name :: proc(k: Kind) -> string {
    switch k {
    case .Classic_Std: return "Classic std"
    case .Classic_Ext: return "Classic ext"
    case .Remote_Std: return "Remote std"
    case .Remote_Ext: return "Remote ext"
    case .FD_Std: return "FD std"
    case .FD_Std_BRS: return "FD std BRS"
    case .FD_Ext: return "FD ext"
    case .FD_Ext_BRS: return "FD ext BRS"
    }
    return ""
}

is_remote :: proc(k: Kind) -> bool {
    return k == .Remote_Std || k == .Remote_Ext
}

is_fd :: proc(k: Kind) -> bool {
    return k == .FD_Std || k == .FD_Std_BRS || k == .FD_Ext || k == .FD_Ext_BRS
}

has_brs :: proc(k: Kind) -> bool {
    return k == .FD_Std_BRS || k == .FD_Ext_BRS
}

is_extended :: proc(k: Kind) -> bool {
    return k == .Classic_Ext || k == .Remote_Ext || k == .FD_Ext || k == .FD_Ext_BRS
}

// Largest payload for the kind: 8 bytes for classic, 64 for FD, and DLC 8 for remote frames, which carry no data.
width :: proc(k: Kind) -> int {
    if is_fd(k) do return 64
    return 8
}

expected_id :: proc(k: Kind) -> u32 {
    return EXT_ID if is_extended(k) else STD_ID
}

// Fills `buf` from a sequence number. The first four bytes are the sequence number, big-endian, and the rest are a
// pattern that depends on the sequence number and position, so every byte is checked on receive.
fill_payload :: proc(seq: u32, buf: []u8) {
    for i in 0 ..< len(buf) {
        if i < 4 {
            buf[i] = u8(seq >> uint(8 * (3 - i)))
        } else {
            buf[i] = u8(i) ~ u8(seq >> uint(8 * (i % 4)))
        }
    }
}

same_bytes :: proc(a, b: []u8) -> bool {
    if len(a) != len(b) do return false
    for i in 0 ..< len(a) {
        if a[i] != b[i] do return false
    }
    return true
}

make_frame :: proc(kind: Kind, seq: u32) -> can.Frame {
    payload: [64]u8
    fill_payload(seq, payload[:width(kind)])
    switch kind {
    case .Classic_Std:
        f := can.Classic_Standard{id = STD_ID}
        _ = can.set_payload(&f, payload[:8])
        return f
    case .Classic_Ext:
        f := can.Classic_Extended{id = EXT_ID}
        _ = can.set_payload(&f, payload[:8])
        return f
    case .Remote_Std:
        f := can.Remote_Standard{id = STD_ID}
        _ = can.set_length(&f, 8)
        return f
    case .Remote_Ext:
        f := can.Remote_Extended{id = EXT_ID}
        _ = can.set_length(&f, 8)
        return f
    case .FD_Std:
        f := can.FD_Standard{id = STD_ID}
        _ = can.set_payload(&f, payload[:64])
        return f
    case .FD_Std_BRS:
        f := can.FD_Standard_BRS{id = STD_ID}
        _ = can.set_payload(&f, payload[:64])
        return f
    case .FD_Ext:
        f := can.FD_Extended{id = EXT_ID}
        _ = can.set_payload(&f, payload[:64])
        return f
    case .FD_Ext_BRS:
        f := can.FD_Extended_BRS{id = EXT_ID}
        _ = can.set_payload(&f, payload[:64])
        return f
    }
    return can.Classic_Standard{}
}

describe :: proc(f: ^can.Frame) -> (kind: Kind, id: u32, data: []u8) {
    switch &v in f^ {
    case can.Classic_Standard:
        return .Classic_Std, v.id, can.payload(&v)
    case can.Classic_Extended:
        return .Classic_Ext, v.id, can.payload(&v)
    case can.Remote_Standard:
        return .Remote_Std, v.id, can.payload(&v)
    case can.Remote_Extended:
        return .Remote_Ext, v.id, can.payload(&v)
    case can.FD_Standard:
        return .FD_Std, v.id, can.payload(&v)
    case can.FD_Standard_BRS:
        return .FD_Std_BRS, v.id, can.payload(&v)
    case can.FD_Extended:
        return .FD_Ext, v.id, can.payload(&v)
    case can.FD_Extended_BRS:
        return .FD_Ext_BRS, v.id, can.payload(&v)
    }
    return
}

Bit_Buf :: struct {
    v: [1024]u8,
    n: int,
}

push_bits :: proc(b: ^Bit_Buf, value: u32, count: int) {
    for i := count - 1; i >= 0; i -= 1 {
        b.v[b.n] = u8((value >> uint(i)) & 1)
        b.n += 1
    }
}

crc15 :: proc(bits: []u8) -> u16 {
    crc: u16
    for b in bits {
        next := b ~ u8((crc >> 14) & 1)
        crc = (crc << 1) & 0x7FFF
        if next == 1 do crc ~= 0x4599
    }
    return crc
}

// Length of `bits` after bit stuffing: a bit of the opposite value follows every run of five equal bits.
stuffed_len :: proc(bits: []u8) -> int {
    total := 0
    last := u8(2)
    run := 0
    for b in bits {
        total += 1
        if b == last {
            run += 1
        } else {
            last = b
            run = 1
        }
        if run == 5 {
            total += 1
            last = 1 - b
            run = 1
        }
    }
    return total
}

// Classic frame: SOF to the end of intermission. The tail is the CRC delimiter, ACK slot, ACK delimiter, 7-bit EOF and
// 3-bit intermission, 13 bits in all.
classic_bits :: proc(extended, remote: bool, id: u32, dlc: int, data: []u8) -> (nominal, data_bits: int) {
    b: Bit_Buf
    push_bits(&b, 0, 1) // SOF
    if extended {
        push_bits(&b, id >> 18, 11)
        push_bits(&b, 1, 1) // SRR
        push_bits(&b, 1, 1) // IDE
        push_bits(&b, id, 18)
        push_bits(&b, u32(remote), 1) // RTR
        push_bits(&b, 0, 2) // r1, r0
    } else {
        push_bits(&b, id, 11)
        push_bits(&b, u32(remote), 1) // RTR
        push_bits(&b, 0, 1) // IDE
        push_bits(&b, 0, 1) // r0
    }
    push_bits(&b, u32(dlc), 4)
    if !remote {
        for x in data do push_bits(&b, u32(x), 8)
    }
    push_bits(&b, u32(crc15(b.v[:b.n])), 15)
    return stuffed_len(b.v[:b.n]) + 13, 0
}

// CAN FD frame. The arbitration part, SOF to BRS, runs at the nominal rate with normal stuffing. With BRS, the data
// phase (ESI, DLC, data, stuff count, CRC and fixed stuff bits) runs at the data rate. Without BRS, everything runs at
// the nominal rate. The CRC is 17 bits up to 16 data bytes and 21 bits above that.
fd_bits :: proc(extended, brs: bool, data: []u8) -> (nominal, data_bits: int) {
    b: Bit_Buf
    push_bits(&b, 0, 1) // SOF
    if extended {
        push_bits(&b, EXT_ID >> 18, 11)
        push_bits(&b, 1, 1) // SRR
        push_bits(&b, 1, 1) // IDE
        push_bits(&b, EXT_ID, 18)
        push_bits(&b, 0, 1) // RRS
    } else {
        push_bits(&b, STD_ID, 11)
        push_bits(&b, 0, 1) // RRS
        push_bits(&b, 0, 1) // IDE
    }
    push_bits(&b, 1, 1) // FDF
    push_bits(&b, 0, 1) // res
    push_bits(&b, u32(brs), 1) // BRS
    arbitration := stuffed_len(b.v[:b.n])

    n := len(data)
    crc_len := 17 if n <= 16 else 21

    // Data phase: ESI, DLC and the data field use normal bit stuffing.
    d: Bit_Buf
    push_bits(&d, 0, 1) // ESI
    push_bits(&d, u32(fd_dlc(n)), 4)
    for x in data do push_bits(&d, u32(x), 8)
    phase := stuffed_len(d.v[:d.n])

    // The stuff count and CRC use fixed stuffing, one fixed stuff bit after every four bits.
    fixed := 4 + crc_len
    phase += fixed + fixed / 4

    if brs do return arbitration + 13, phase
    return arbitration + phase + 13, 0
}

fd_dlc :: proc(n: int) -> int {
    switch {
    case n <= 8: return n
    case n <= 12: return 9
    case n <= 16: return 10
    case n <= 20: return 11
    case n <= 24: return 12
    case n <= 32: return 13
    case n <= 48: return 14
    }
    return 15
}

frame_bits :: proc(kind: Kind, id: u32, data: []u8) -> (nominal, data_bits: int) {
    switch kind {
    case .Classic_Std:
        return classic_bits(false, false, id, len(data), data)
    case .Classic_Ext:
        return classic_bits(true, false, id, len(data), data)
    case .Remote_Std:
        return classic_bits(false, true, id, len(data), nil)
    case .Remote_Ext:
        return classic_bits(true, true, id, len(data), nil)
    case .FD_Std:
        return fd_bits(false, false, data)
    case .FD_Std_BRS:
        return fd_bits(false, true, data)
    case .FD_Ext:
        return fd_bits(true, false, data)
    case .FD_Ext_BRS:
        return fd_bits(true, true, data)
    }
    return 0, 0
}

check :: proc(s: ^Rx_Stats, f: can.Frame) {
    frame := f
    kind, id, data := describe(&frame)
    if kind != s.kind || id != expected_id(kind) || len(data) != width(kind) {
        s.corrupt += 1
        return
    }
    if is_remote(kind) do return

    seq := u32(data[0]) << 24 | u32(data[1]) << 16 | u32(data[2]) << 8 | u32(data[3])
    expected: [64]u8
    fill_payload(seq, expected[:len(data)])
    if !same_bytes(data, expected[:len(data)]) {
        s.corrupt += 1
        return
    }
    switch {
    case seq == s.expected:
        s.expected += 1
    case seq > s.expected:
        s.missing += int(seq - s.expected)
        s.expected = seq + 1
    case:
        s.out_of_order += 1
    }
}

receiver_main :: proc(s: ^Rx_Stats) {
    last := time.tick_now()
    for {
        f, ok := can.receive(s.dev)
        if ok {
            s.received += 1
            check(s, f)
            last = time.tick_now()
            continue
        }
        if !intrinsics.atomic_load(&s.stop) {
            last = time.tick_now()
        } else if time.tick_since(last) > DRAIN_IDLE {
            break
        }
    }
}

run_test :: proc(tx, rx: ^can.Device, run: Run, seconds: f64, mode: Send_Mode) -> (r: Result, ok: bool) {
    r.run = run
    data_bps := run.data if run.data != 0 else DEFAULT_DATA_BPS
    if e := can.set_nominal_bitrate(tx, run.nominal); e != .None {
        fmt.eprintfln("set nominal bitrate failed: %v", e)
        return r, false
    }
    if e := can.set_nominal_bitrate(rx, run.nominal); e != .None {
        fmt.eprintfln("set nominal bitrate failed: %v", e)
        return r, false
    }
    if e := can.set_data_bitrate(tx, u32(data_bps)); e != .None {
        fmt.eprintfln("set data bitrate failed: %v", e)
        return r, false
    }
    if e := can.set_data_bitrate(rx, u32(data_bps)); e != .None {
        fmt.eprintfln("set data bitrate failed: %v", e)
        return r, false
    }

    tx_drops := can.dropped_frames(tx)
    rx_drops := can.dropped_frames(rx)

    rx_stats := Rx_Stats{dev = rx, kind = run.kind}
    rx_thread := thread.create_and_start_with_poly_data(&rx_stats, receiver_main)

    nominal_sum, data_sum := 0, 0
    seq: u32
    start := time.tick_now()
    for time.duration_seconds(time.tick_since(start)) < seconds {
        switch mode {
        case .Serial:
            frame := make_frame(run.kind, seq)
            seq += 1
            r.sent += 1
            terr := can.transmit(tx, frame)
            #partial switch terr {
            case .None:
                r.acked += 1
                kind, id, data := describe(&frame)
                nom, dat := frame_bits(kind, id, data)
                nominal_sum += nom
                data_sum += dat
                r.bus_time += f64(nom) / f64(run.nominal) + f64(dat) / f64(data_bps)
            case .Device_Rejected:
                r.rejected += 1
            case .Timeout:
                r.timeouts += 1
            case:
                r.other_errors += 1
            }
            if !recover_after(tx, terr) do return r, false
        case .Batch:
            frames: [BURST]can.Frame
            for i in 0 ..< BURST {
                frames[i] = make_frame(run.kind, seq + u32(i))
            }
            seq += BURST
            r.sent += BURST
            acked, err := can.transmit_batch(tx, frames[:])
            r.acked += acked
            missed := BURST - acked
            #partial switch err {
            case .None:
            case .Device_Rejected:
                r.rejected += missed
            case .Timeout:
                r.timeouts += missed
            case:
                r.other_errors += missed
            }
            if !recover_after(tx, err) do return r, false
            for i in 0 ..< acked {
                kind, id, data := describe(&frames[i])
                nom, dat := frame_bits(kind, id, data)
                nominal_sum += nom
                data_sum += dat
                r.bus_time += f64(nom) / f64(run.nominal) + f64(dat) / f64(data_bps)
            }
        }
    }
    r.elapsed = time.duration_seconds(time.tick_since(start))

    intrinsics.atomic_store(&rx_stats.stop, true)
    thread.join(rx_thread)
    thread.destroy(rx_thread)

    for {
        _, got := can.receive(tx)
        if !got do break
        r.echoes += 1
    }

    r.received = rx_stats.received
    r.missing = rx_stats.missing
    r.out_of_order = rx_stats.out_of_order
    r.corrupt = rx_stats.corrupt
    r.overflows = int(can.dropped_frames(tx) - tx_drops + can.dropped_frames(rx) - rx_drops)
    if r.acked > 0 {
        r.nominal_bits = f64(nominal_sum) / f64(r.acked)
        r.data_bits = f64(data_sum) / f64(r.acked)
    }
    return r, true
}

clean :: proc(r: Result) -> bool {
    return r.rejected == 0 &&
        r.timeouts == 0 &&
        r.other_errors == 0 &&
        r.acked == r.sent &&
        r.received == r.acked &&
        r.missing == 0 &&
        r.out_of_order == 0 &&
        r.corrupt == 0 &&
        r.overflows == 0 &&
        r.echoes == 0
}

bitrate_label :: proc(bps: u32) -> string {
    if bps % 1_000_000 == 0 do return fmt.tprintf("%dM", bps / 1_000_000)
    return fmt.tprintf("%dk", bps / 1000)
}

payload_label :: proc(k: Kind) -> string {
    if is_remote(k) do return "DLC 8"
    return fmt.tprintf("%d B", width(k))
}

print_table :: proc(results: []Result) {
    fmt.println()
    fmt.printfln(
        "%-12s %-8s %-8s %-8s %-11s %12s %14s %9s %8s %9s %8s %8s %9s %6s",
        "Frame",
        "Nominal",
        "Data",
        "Payload",
        "Bits n/d",
        "Ideal fps",
        "Measured fps",
        "Busload",
        "Acked",
        "Received",
        "Missing",
        "Corrupt",
        "Overflow",
        "Clean",
    )
    for r in results {
        data_label := "-"
        if r.run.data != 0 do data_label = bitrate_label(r.run.data)
        ideal := 0.0
        measured := 0.0
        load := 0.0
        if r.acked > 0 && r.bus_time > 0 {
            ideal = f64(r.acked) / r.bus_time
            measured = f64(r.acked) / r.elapsed
            load = r.bus_time / r.elapsed * 100
        }
        fmt.printfln(
            "%-12s %-8s %-8s %-8s %-11s %12.1f %14.1f %8.2f%% %8d %9d %8d %8d %9d %6s",
            kind_name(r.run.kind),
            bitrate_label(r.run.nominal),
            data_label,
            payload_label(r.run.kind),
            fmt.tprintf("%.0f/%.0f", r.nominal_bits, r.data_bits),
            ideal,
            measured,
            load,
            r.acked,
            r.received,
            r.missing,
            r.corrupt,
            r.overflows,
            "yes" if clean(r) else "NO",
        )
    }
}

main :: proc() {
    ports: []string
    if len(os.args) == 1 {
        if found, ok := can.find_all(context.temp_allocator).?; ok && len(found) >= 2 {
            ports = found[:2]
        }
    } else if len(os.args) >= 3 {
        ports = os.args[1:3]
    }
    if len(ports) < 2 {
        fmt.eprintln("usage: loopback_stress [<sender port> <receiver port> [seconds per run] [serial|batch]]")
        fmt.eprintln("with no ports, two adapters must be attached: the first two found are used, with the defaults")
        os.exit(2)
    }
    seconds := 3.0
    if len(os.args) >= 4 {
        v, ok := strconv.parse_f64(os.args[3])
        if !ok || v <= 0 {
            fmt.eprintln("seconds must be a positive number")
            os.exit(2)
        }
        seconds = v
    }
    mode := Send_Mode.Batch
    if len(os.args) >= 5 {
        switch os.args[4] {
        case "serial":
            mode = .Serial
        case "batch":
            mode = .Batch
        case:
            fmt.eprintln("mode must be serial or batch")
            os.exit(2)
        }
    }

    tx_dev, terr := can.open(ports[0])
    if terr != .None {
        fmt.eprintfln("open %s failed: %v", ports[0], terr)
        os.exit(1)
    }
    defer _ = can.close(tx_dev)

    rx_dev, rerr := can.open(ports[1])
    if rerr != .None {
        fmt.eprintfln("open %s failed: %v", ports[1], rerr)
        os.exit(1)
    }
    defer _ = can.close(rx_dev)

    defer {
        _ = can.set_nominal_bitrate(tx_dev, 125_000)
        _ = can.set_nominal_bitrate(rx_dev, 125_000)
        _ = can.set_data_bitrate(tx_dev, DEFAULT_DATA_BPS)
        _ = can.set_data_bitrate(rx_dev, DEFAULT_DATA_BPS)
    }

    _ = can.set_error_handler(tx_dev, on_error)
    _ = can.set_error_handler(rx_dev, on_error)

    runs: [dynamic]Run
    defer delete(runs)
    for kind in ([]Kind{.Classic_Std, .Classic_Ext, .Remote_Std, .Remote_Ext}) {
        for nominal in ([]u32{125_000, 250_000, 500_000, 1_000_000}) {
            append(&runs, Run{kind, nominal, 0})
        }
    }
    for kind in ([]Kind{.FD_Std, .FD_Ext}) {
        for nominal in ([]u32{500_000, 1_000_000}) {
            append(&runs, Run{kind, nominal, 0})
        }
    }
    for kind in ([]Kind{.FD_Std_BRS, .FD_Ext_BRS}) {
        for nominal in ([]u32{500_000, 1_000_000}) {
            for data in ([]u32{1_000_000, 2_000_000, 4_000_000, 5_000_000}) {
                append(&runs, Run{kind, nominal, data})
            }
        }
    }

    results: [dynamic]Result
    defer delete(results)
    for run, i in runs {
        label := fmt.tprintf("%s, %s nominal", kind_name(run.kind), bitrate_label(run.nominal))
        if run.data != 0 do label = fmt.tprintf("%s, %s data", label, bitrate_label(run.data))
        fmt.printfln("[%d/%d] %s", i + 1, len(runs), label)
        r, ok := run_test(tx_dev, rx_dev, run, seconds, mode)
        if !ok do os.exit(1)
        append(&results, r)
        fmt.printfln("    sent %d, acked %d, received %d, %.1f frames/s, busload %.2f%%, clean: %s",
            r.sent,
            r.acked,
            r.received,
            f64(r.acked) / r.elapsed,
            r.bus_time / r.elapsed * 100,
            "yes" if clean(r) else "NO",
        )
    }

    fmt.println()
    fmt.printfln("sender mode: %s", "serial" if mode == .Serial else "batch")
    print_table(results[:])

    clean_runs := 0
    for r in results {
        if clean(r) do clean_runs += 1
    }
    fmt.println()
    fmt.printfln("%d of %d runs clean", clean_runs, len(results))
}
