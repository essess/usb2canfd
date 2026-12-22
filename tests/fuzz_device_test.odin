package tests

import "core:testing"
import can ".."

// Random command sequences against the fake adapter in fake_port_test.odin, which fails in the ways the device has to
// handle. After each step the device must match the model: the result of the step, the failure it holds, the
// malformed-line reports, the frames it has returned, and no write while it's failing.

FUZZ_DEVICE_STEPS :: 300

// What the device should be doing, worked out from the faults applied so far.
Device_Model :: struct {
    failure:   can.Error, // the failure the device holds, or .None
    dead:      bool, // a reply was lost for good, so the next command times out
    malformed: int, // malformed-line reports expected so far
    received:  int, // frames the device should have returned so far
}

Device_Op :: enum {
    Transmit,
    Version,
    Set_Mode,
    Receive,
    Recover,
}

// Faults for each kind of command. Junk and stray CRs are left out of `version`: its reply is text, and a line after an
// unexpected reply is reported later, which the model can't place.
TRANSMIT_FAULTS := [?]Fault {
    .None, .None, .None, .None, .None, .None, .None, .None,
    .Bel, .Bel, .Junk, .Late, .Late, .Dead, .Write_Fail, .Read_Fail,
    .Frame, .Frame, .Frame, .Stray, .Malformed,
}

VERSION_FAULTS := [?]Fault {
    .None, .None, .None, .None, .None, .None, .None, .None,
    .Bel, .Late, .Late, .Dead, .Write_Fail, .Read_Fail, .Frame, .Frame, .Frame, .Malformed,
}

@(test)
test_fuzz_device_follows_the_model :: proc(t: ^testing.T) {
    reset_seen()

    fake := new(Fake_Port)
    defer free_fake_port(fake)
    fake.rng = Rng{state = 0xFA6E_0000_0000_0004}
    transport := can.Transport {
        user  = fake,
        open  = fake_open,
        close = fake_close,
        wake  = fake_wake,
        read  = fake_read,
        write = fake_write,
    }
    d, err := can.open_with_transport(&transport)
    if err != .None {
        testing.expectf(t, false, "open on the fake port: %v", err)
        return
    }
    _ = can.set_error_handler(d, record_error)

    m: Device_Model
    rng := Rng{state = 0x5EED_FA11_0001}
    for _ in 0 ..< FUZZ_DEVICE_STEPS {
        switch pick_op(&rng, &m) {
        case .Transmit:
            command_step(t, d, fake, &m, &rng, .Transmit)
        case .Version:
            command_step(t, d, fake, &m, &rng, .Version)
        case .Set_Mode:
            command_step(t, d, fake, &m, &rng, .Set_Mode)
        case .Receive:
            receive_step(t, d, fake, &m)
        case .Recover:
            recover_step(t, d, fake, &m, &rng)
        }
    }

    if m.failure != .None do recover_step(t, d, fake, &m, &rng)
    receive_step(t, d, fake, &m)
    testing.expect_value(t, m.received, len(fake.frames))
    testing.expect_value(t, seen_errors[.Malformed_Reply], m.malformed)
    testing.expect_value(t, can.close(d), can.Error.None)
}

@(private = "file")
pick_op :: proc(rng: ^Rng, m: ^Device_Model) -> Device_Op {
    r := rng_below(rng, 100)
    if m.failure != .None && r < 50 do return .Recover
    switch {
    case r < 40:
        return .Transmit
    case r < 55:
        return .Version
    case r < 65:
        return .Set_Mode
    case r < 90:
        return .Receive
    case m.failure != .None:
        return .Recover
    }
    return .Transmit
}

// Runs one command, with a fault when the device will write it, and checks the outcome against the model.
@(private = "file")
command_step :: proc(t: ^testing.T, d: ^can.Device, fake: ^Fake_Port, m: ^Device_Model, rng: ^Rng, op: Device_Op) {
    before := fake.commands
    expected: can.Error
    writes := false
    if m.failure != .None {
        expected = m.failure
    } else if m.dead {
        expected = .Timeout
        m.failure = .Timeout
        m.dead = false
    } else {
        pool := TRANSMIT_FAULTS[:] if op != .Version else VERSION_FAULTS[:]
        fault := pool[rng_below(rng, len(pool))]
        fake.armed = fault
        writes = true
        expected = apply_fault(m, fault)
    }

    got := run_op(d, rng, op)
    settle(fake)
    testing.expectf(t, got == expected, "%v: expected %v, got %v", op, expected, got)
    testing.expectf(t, d._failure == m.failure, "%v: expected the device to hold %v, got %v", op, m.failure, d._failure)
    testing.expectf(
        t,
        seen_errors[.Malformed_Reply] == m.malformed,
        "%v: expected %d malformed-line reports, got %d",
        op,
        m.malformed,
        seen_errors[.Malformed_Reply],
    )
    if !writes do testing.expectf(t, fake.commands == before, "%v wrote a command while the device was failing", op)
}

// The result of a command that gets `fault`, and the change it makes to the model.
@(private = "file")
apply_fault :: proc(m: ^Device_Model, fault: Fault) -> can.Error {
    switch fault {
    case .None, .Frame:
        return .None
    case .Bel:
        return .Device_Rejected
    case .Junk:
        m.failure = .Malformed_Reply
        return .Malformed_Reply
    case .Late:
        return .Timeout
    case .Dead:
        m.dead = true
        return .Timeout
    case .Write_Fail:
        m.failure = .Write_Failed
        return .Write_Failed
    case .Read_Fail:
        m.failure = .Read_Failed
        return .Read_Failed
    case .Stray, .Malformed:
        m.malformed += 1
        return .None
    }
    return .None
}

@(private = "file")
run_op :: proc(d: ^can.Device, rng: ^Rng, op: Device_Op) -> can.Error {
    switch op {
    case .Transmit:
        return can.transmit(d, random_frame(rng))
    case .Version:
        v, err := can.version(d)
        delete(v)
        return err
    case .Set_Mode:
        return can.set_mode(d, .Normal)
    case .Receive, .Recover:
    }
    return .None
}

// Takes every frame the device has, and checks each against the frames the fake sent, in order.
@(private = "file")
receive_step :: proc(t: ^testing.T, d: ^can.Device, fake: ^Fake_Port, m: ^Device_Model) {
    settle(fake)
    for {
        f, ok := can.receive(d)
        if !ok do break
        if m.received >= len(fake.frames) || !same_frame(f, fake.frames[m.received]) {
            testing.expectf(t, false, "frame %d is not the one the fake sent", m.received)
        }
        m.received += 1
    }
    testing.expectf(t, m.received <= len(fake.frames), "the device returned more frames than were sent")
}

// Recovers from the failure the device holds. A timeout clears without touching the port. Any other failure reopens it,
// and the reopen can fail too, when the fake is told to.
@(private = "file")
recover_step :: proc(t: ^testing.T, d: ^can.Device, fake: ^Fake_Port, m: ^Device_Model, rng: ^Rng) {
    expected := can.Error.None
    if m.failure == .Timeout {
        m.failure = .None
    } else if rng_below(rng, 4) == 0 {
        fake.open_fail = true
        expected = .Open_Failed
        m.failure = .Open_Failed
    } else {
        m.failure = .None
    }

    got := can.recover_device(d)
    settle(fake)
    testing.expectf(t, got == expected, "recover: expected %v, got %v", expected, got)
    testing.expectf(t, d._failure == m.failure, "recover: expected the device to hold %v, got %v", m.failure, d._failure)
}
