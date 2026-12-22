package tests

import "core:os"
import "core:strings"
import can ".."

// Returns the ports for the hardware tests: `port` for the first adapter and `peer` for the second. USB2CANFD_PORT and
// USB2CANFD_PEER win when they're set. Otherwise the adapters found by `can.find_all` are used, in order, with `peer`
// the first one that isn't `port`. An empty string means that adapter isn't available.
adapter_ports :: proc() -> (port, peer: string) {
    detected, _ := can.find_all(context.temp_allocator).?
    port = env_port("USB2CANFD_PORT")
    if port == "" && len(detected) > 0 do port = detected[0]
    peer = env_port("USB2CANFD_PEER")
    if peer == "" {
        for p in detected do if p != port {
            peer = p
            break
        }
    }
    return port, peer
}

// The value of an environment variable, or "" when it's unset or blank.
env_port :: proc(name: string) -> string {
    value, _ := os.lookup_env(name, context.temp_allocator)
    return strings.trim_space(value)
}
