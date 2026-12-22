package speed_tx_one

// Port of CDC_SpeedTest_Tx_One.py. Sends one burst of 100 CAN FD frames with BRS at 1 Mbit/s nominal and 5 Mbit/s data,
// then reports how many the adapter acknowledged.

import "core:fmt"
import "core:os"
import "core:time"
import can "../.."

FRAME_COUNT :: 100

on_error :: proc(err: can.Error, user: rawptr) {
    fmt.eprintln("error:", err)
}

main :: proc() {
    port := ""
    if len(os.args) >= 2 {
        port = os.args[1]
    } else if ports, ok := can.find_all(context.temp_allocator).?; ok {
        port = ports[0]
    }
    if port == "" {
        fmt.eprintln("no adapter found. usage: speed_tx_one [port]   e.g. /dev/ttyACM0 or COM43")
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

    acked := 0
    start := time.tick_now()
    for _ in 0 ..< FRAME_COUNT {
        if can.transmit(dev, tx) == .None do acked += 1
    }
    elapsed := time.tick_since(start)

    fmt.printfln("sent %d frames, %d acknowledged in %v", FRAME_COUNT, acked, elapsed)
}
