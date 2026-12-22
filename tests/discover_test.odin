package tests

import "core:log"
import "core:testing"
import can ".."

// `find_all` returns a port for each adapter, and each port opens. Without an adapter it logs a skip.
@(test)
test_find_all_returns_openable_ports :: proc(t: ^testing.T) {
    found, ok := can.find_all().?
    if !ok {
        log.info("SKIP find_all test: no adapter found")
        return
    }
    defer {
        for p in found do delete(p)
        delete(found)
    }

    testing.expect(t, len(found) >= 1, "find_all returned no ports")
    for p in found {
        dev, err := can.open(p)
        testing.expectf(t, err == .None, "open %s: %v", p, err)
        if err == .None do testing.expect_value(t, can.close(dev), can.Error.None)
    }
}
