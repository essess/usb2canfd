package tests

import "core:log"
import "core:strings"
import "core:testing"
import can ".."

// Hardware tests run only when an adapter is found. Without one they log a skip message and pass, so check the log
// for SKIP.
@(private = "file")
hardware_port :: proc() -> (string, bool) {
    port, _ := adapter_ports()
    if port == "" {
        log.info("SKIP hardware tests: no adapter found, set USB2CANFD_PORT to run them")
        return "", false
    }
    return port, true
}

@(test)
test_hardware_open_close :: proc(t: ^testing.T) {
    port, found := hardware_port()
    if !found do return

    dev, err := can.open(port)
    testing.expect_value(t, err, can.Error.None)
    if err != .None do return
    testing.expect_value(t, can.close(dev), can.Error.None)
}

@(test)
test_transmit_batch_validates_before_sending :: proc(t: ^testing.T) {
    // Validation runs before the device is touched, so a nil device is safe here.
    none: []can.Frame
    sent, err := can.transmit_batch(nil, none)
    testing.expect_value(t, sent, 0)
    testing.expect_value(t, err, can.Error.None)

    good := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&good, {0x00})
    bad := can.Classic_Standard{id = 0x800}
    _ = can.set_payload(&bad, {0x00})
    mixed := [?]can.Frame{good, bad}
    sent, err = can.transmit_batch(nil, mixed[:])
    testing.expect_value(t, sent, 0)
    testing.expect_value(t, err, can.Error.Invalid_Frame)
}

@(test)
test_hardware_version :: proc(t: ^testing.T) {
    port, found := hardware_port()
    if !found do return

    dev, err := can.open(port)
    testing.expect_value(t, err, can.Error.None)
    if err != .None do return
    defer _ = can.close(dev)

    version, verr := can.version(dev)
    defer delete(version)
    testing.expect_value(t, verr, can.Error.None)
    testing.expect(t, strings.has_prefix(version, "WeAct"), "unexpected version string")
}

@(test)
test_hardware_transmit :: proc(t: ^testing.T) {
    port, found := hardware_port()
    if !found do return

    dev, err := can.open(port)
    testing.expect_value(t, err, can.Error.None)
    if err != .None do return
    defer _ = can.close(dev)

    frame := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&frame, {0xDE, 0xAD})
    // With no other node on the bus the adapter rejects the frame, since nothing acknowledges it. This test only checks
    // that the adapter answers. The loopback tests cover delivery.
    testing.expect(t, can.transmit(dev, frame) != .Timeout, "adapter should answer the transmit")
}

@(test)
test_hardware_command_after_timeout :: proc(t: ^testing.T) {
    port, found := hardware_port()
    if !found do return

    dev, err := can.open(port)
    testing.expect_value(t, err, can.Error.None)
    if err != .None do return
    defer _ = can.close(dev)

    frame := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&frame, {0x01})
    // A zero timeout gives up before the reply, so the reply is owed. The next command waits for it, so it must still
    // get its own reply.
    _ = can.transmit(dev, frame, 0)
    version, verr := can.version(dev)
    defer delete(version)
    testing.expect_value(t, verr, can.Error.None)
    testing.expect(t, strings.has_prefix(version, "WeAct"), "version after a timed-out transmit")
}

@(test)
test_hardware_recover_reopens_port :: proc(t: ^testing.T) {
    port, found := hardware_port()
    if !found do return

    dev, err := can.open(port)
    testing.expect_value(t, err, can.Error.None)
    if err != .None do return
    defer _ = can.close(dev)

    // Stands in for a failed write. Commands must refuse until the device is recovered.
    dev._failure = .Write_Failed
    frame := can.Classic_Standard{id = 0x123}
    testing.expect_value(t, can.transmit(dev, frame), can.Error.Write_Failed)
    testing.expect_value(t, can.recover_device(dev), can.Error.None)

    version, verr := can.version(dev)
    defer delete(version)
    testing.expect_value(t, verr, can.Error.None)
    testing.expect(t, strings.has_prefix(version, "WeAct"), "version after recovery")
}
