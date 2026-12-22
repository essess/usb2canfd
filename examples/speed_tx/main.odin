package speed_tx

// Port of CDC_SpeedTest_Tx.py. Sends batches of 100 CAN FD frames with BRS at 1 Mbit/s nominal and 5 Mbit/s data,
// once a second reports how many were sent and acknowledged, until you type q and press Enter.

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:thread"
import "core:time"
import can "../.."

BATCH :: 100

quit: bool // atomic

on_error :: proc(err: can.Error, user: rawptr) {
    fmt.eprintln("error:", err)
}

// Sets `quit` when a line containing only "q" is read, or when stdin closes.
check_key :: proc() {
    line: [8]u8
    n := 0
    b: [1]u8
    loop: for {
        got, err := os.read(os.stdin, b[:])
        if err != nil || got == 0 do break
        switch b[0] {
        case '\r':
        case '\n':
            if n == 1 && line[0] == 'q' do break loop
            n = 0
        case:
            if n < len(line) {
                line[n] = b[0]
                n += 1
            }
        }
    }
    intrinsics.atomic_store(&quit, true)
}

main :: proc() {
    port := ""
    if len(os.args) >= 2 {
        port = os.args[1]
    } else if ports, ok := can.find_all(context.temp_allocator).?; ok {
        port = ports[0]
    }
    if port == "" {
        fmt.eprintln("no adapter found. usage: speed_tx [port]   with no port, the first adapter found is the sender")
        os.exit(2)
    }

    dev, err := can.open(port)
    if err != .None {
        fmt.eprintfln("open %s failed: %v", port, err)
        os.exit(1)
    }
    defer _ = can.close(dev)
    _ = can.set_error_handler(dev, on_error)

    version, verr := can.version(dev)
    if verr != .None {
        fmt.eprintfln("version failed: %v", verr)
        os.exit(1)
    }
    defer delete(version)
    fmt.println("firmware:", version)

    if nerr := can.set_nominal_bitrate(dev, 1_000_000); nerr != .None {
        fmt.eprintfln("set nominal bitrate failed: %v", nerr)
        os.exit(1)
    }
    if derr := can.set_data_bitrate(dev, 5_000_000); derr != .None {
        fmt.eprintfln("set data bitrate failed: %v", derr)
        os.exit(1)
    }

    frame := can.FD_Standard_BRS{id = 0x000}
    bytes: [64]u8
    for i in 0 ..< len(bytes) {
        bytes[i] = 0xAA if i % 2 == 0 else 0xBB
    }
    _ = can.set_payload(&frame, bytes[:])
    tx: can.Frame = frame

    _ = thread.create_and_start(check_key, self_cleanup = true)

    tick := time.tick_now()
    sent_total, acked_total := 0, 0
    sent_second, acked_second := 0, 0
    for !intrinsics.atomic_load(&quit) {
        for _ in 0 ..< BATCH {
            if can.transmit(dev, tx) == .None do acked_second += 1
            sent_second += 1
        }
        if time.tick_since(tick) >= time.Second {
            sent_total += sent_second
            acked_total += acked_second
            fmt.printfln(
                "tx %d frames/s, %d acknowledged this second, %d of %d acknowledged in total",
                sent_second,
                acked_second,
                acked_total,
                sent_total,
            )
            sent_second = 0
            acked_second = 0
            tick = time.tick_now()
        }
    }
    fmt.println("quit now")
}
