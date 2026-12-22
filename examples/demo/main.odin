package demo

import "core:fmt"
import "core:os"
import "core:time"
import can "../.."

on_error :: proc(err: can.Error, user: rawptr) {
    fmt.eprintln("error:", err)
}

print_frame :: proc(f: ^can.Frame) {
    switch &v in f^ {
    case can.Classic_Standard:
        fmt.printfln("rx classic std id=0x%X data=%X", v.id, can.payload(&v))
    case can.Classic_Extended:
        fmt.printfln("rx classic ext id=0x%X data=%X", v.id, can.payload(&v))
    case can.Remote_Standard:
        fmt.printfln("rx remote std id=0x%X dlc=%d", v.id, len(can.payload(&v)))
    case can.Remote_Extended:
        fmt.printfln("rx remote ext id=0x%X dlc=%d", v.id, len(can.payload(&v)))
    case can.FD_Standard:
        fmt.printfln("rx fd std id=0x%X data=%X", v.id, can.payload(&v))
    case can.FD_Standard_BRS:
        fmt.printfln("rx fd std brs id=0x%X data=%X", v.id, can.payload(&v))
    case can.FD_Extended:
        fmt.printfln("rx fd ext id=0x%X data=%X", v.id, can.payload(&v))
    case can.FD_Extended_BRS:
        fmt.printfln("rx fd ext brs id=0x%X data=%X", v.id, can.payload(&v))
    }
}

main :: proc() {
    port := ""
    if len(os.args) >= 2 {
        port = os.args[1]
    } else if ports, ok := can.find_all(context.temp_allocator).?; ok {
        port = ports[0]
    }
    if port == "" {
        fmt.eprintln("no adapter found. usage: demo [port]   e.g. /dev/ttyACM0 or COM7")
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

    frame := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&frame, {0xDE, 0xAD})
    if terr := can.transmit(dev, frame); terr != .None {
        fmt.eprintfln("transmit failed: %v", terr)
        os.exit(1)
    }
    fmt.println("sent id=0x123 data=DE AD")

    deadline := time.tick_now()
    for time.tick_since(deadline) < 2 * time.Second {
        for {
            f, ok := can.receive(dev)
            if !ok do break
            print_frame(&f)
        }
        time.sleep(10 * time.Millisecond)
    }
}
