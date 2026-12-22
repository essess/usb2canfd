package usb2canfd

// Text that an adapter's USB product string must contain for `find_all` to return its port. The adapters report
// "USB2CANV2 ComPort".
DISCOVERY_MATCH :: "USB2CANV"

// Returns the serial ports of the adapters attached to this machine, ready to pass to `open`. Every serial port is
// checked, and only those whose USB product string contains DISCOVERY_MATCH are kept. On Linux the ports are the
// /dev/serial/by-id paths, sorted by name. On Windows they're COM names, sorted by instance ID. Both sort by serial
// number. It's implemented on Linux and Windows only, like the rest of the package.
//
// Ownership: everything returned is allocated with `allocator`, which defaults to `context.allocator`. The caller owns
// it, and frees each string, then the slice, with the same allocator. The search's intermediate data uses a temporary
// allocator and is gone on return.
//
// Returns none if no adapter is found, or if the search fails.
find_all :: proc(allocator := context.allocator) -> Maybe([]string) {
    found := _find_adapter_ports(allocator)
    if len(found) == 0 {
        delete(found)
        return nil
    }
    return found[:]
}
