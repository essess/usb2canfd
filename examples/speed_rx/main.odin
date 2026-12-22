package speed_rx

// Port of CDC_SpeedTest_Rx.py. Opens the adapter at 1 Mbit/s nominal and 5 Mbit/s data and counts the frames it
// receives, once a second, until you type q and press Enter.

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:thread"
import "core:time"
import can "../.."

quit: bool // atomic

on_error :: proc(err: can.Error, user: rawptr) {
    if err == .Drop do return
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
    } else if ports, ok := can.find_all(context.temp_allocator).?; ok && len(ports) >= 2 {
        port = ports[1]
    }
    if port == "" {
        fmt.eprintln("usage: speed_rx [port]   with no port, the second adapter found is the receiver, so two adapters are needed")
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

    _ = thread.create_and_start(check_key, self_cleanup = true)

    tick := time.tick_now()
    total := 0
    per_second := 0
    for !intrinsics.atomic_load(&quit) {
        for {
            _, ok := can.receive(dev)
            if !ok do break
            total += 1
            per_second += 1
        }
        if time.tick_since(tick) >= time.Second {
            fmt.printfln(
                "rx %d frames/s, total %d, dropped %d",
                per_second,
                total,
                can.dropped_frames(dev),
            )
            per_second = 0
            tick = time.tick_now()
        }
        time.sleep(time.Millisecond)
    }
    fmt.println("quit now")
}
