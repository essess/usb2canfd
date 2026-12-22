package tests

import "core:sync"
import "core:thread"
import "core:time"
import can ".."

// A fake adapter behind a device's transport. The library writes commands to it, and it answers each one with the fault
// armed for it. Its replies go into a buffer the reader reads, so the reader sees them as it would from a port.

// How a command is answered.
Fault :: enum {
    None,
    Bel,        // BEL, which rejects the command
    Junk,       // a line that is neither a reply nor a frame
    Late,       // the reply, LATE_DELAY later than usual
    Dead,       // no reply at all
    Write_Fail, // the write fails, and the command isn't seen
    Read_Fail,  // the reader's read fails
    Frame,      // a valid frame line, then the reply
    Stray,      // the reply, then an extra CR that no command waits for
    Malformed,  // a malformed frame line, then the reply
}

// How long a late reply takes. Longer than the default command timeout, so a late reply always times the command out.
LATE_DELAY :: 30 * time.Millisecond

VERSION_LINE :: "WeAct Studio V1.0.0.0\r"

Fake_Port :: struct {
    mutex:       sync.Mutex,
    cond:        sync.Cond,
    inbox:       [dynamic]u8, // bytes ready for the reader
    delayed:     [dynamic]u8, // a late reply, moved to inbox at delayed_at
    delayed_at:  time.Tick,
    waiting:     bool, // the reader is blocked in read
    closed:      bool, // the port has been released
    wake:        bool,
    read_fail:   bool, // the next read fails
    read_failed: bool, // a read has failed, so the reader has stopped
    open_fail:   bool, // the next open fails
    armed:       Fault, // applies to the next command written
    commands:    int, // commands written
    frames:      [dynamic]can.Frame, // frames sent to the reader, in order
    rng:         Rng,
}

fake_open :: proc(user: rawptr) -> can.Error {
    p := (^Fake_Port)(user)
    sync.mutex_lock(&p.mutex)
    defer sync.mutex_unlock(&p.mutex)
    if p.open_fail {
        p.open_fail = false
        return .Open_Failed
    }
    clear(&p.inbox)
    clear(&p.delayed)
    p.wake = false
    p.read_fail = false
    p.read_failed = false
    p.closed = false
    return .None
}

fake_close :: proc(user: rawptr) {
    p := (^Fake_Port)(user)
    sync.mutex_lock(&p.mutex)
    defer sync.mutex_unlock(&p.mutex)
    p.closed = true
    sync.cond_broadcast(&p.cond)
}

fake_wake :: proc(user: rawptr) {
    p := (^Fake_Port)(user)
    sync.mutex_lock(&p.mutex)
    defer sync.mutex_unlock(&p.mutex)
    p.wake = true
    sync.cond_broadcast(&p.cond)
}

fake_read :: proc(user: rawptr, buf: []u8) -> (int, can.Error) {
    p := (^Fake_Port)(user)
    sync.mutex_lock(&p.mutex)
    defer sync.mutex_unlock(&p.mutex)
    for {
        if p.read_fail {
            p.read_fail = false
            p.read_failed = true
            return 0, .Read_Failed
        }
        if p.wake {
            p.wake = false
            return 0, .None
        }
        if len(p.delayed) > 0 && time.tick_diff(time.tick_now(), p.delayed_at) <= 0 {
            append(&p.inbox, ..p.delayed[:])
            clear(&p.delayed)
        }
        if len(p.inbox) > 0 {
            n := min(len(buf), len(p.inbox))
            copy(buf[:n], p.inbox[:n])
            remove_range(&p.inbox, 0, n)
            return n, .None
        }
        p.waiting = true
        if len(p.delayed) > 0 {
            sync.cond_wait_with_timeout(&p.cond, &p.mutex, time.tick_diff(time.tick_now(), p.delayed_at))
        } else {
            sync.cond_wait(&p.cond, &p.mutex)
        }
        p.waiting = false
    }
}

fake_write :: proc(user: rawptr, data: []u8) -> can.Error {
    p := (^Fake_Port)(user)
    sync.mutex_lock(&p.mutex)
    defer sync.mutex_unlock(&p.mutex)
    fault := p.armed
    p.armed = .None
    if fault == .Write_Fail do return .Write_Failed

    start := 0
    for c, i in data {
        if c != '\r' do continue
        p.commands += 1
        answer(p, data[start:i], fault)
        fault = .None
        start = i + 1
    }
    sync.cond_broadcast(&p.cond)
    return .None
}

// Waits until the reader has handled every byte the library wrote, so the test's checks see a settled state. Once the
// reader has stopped, or the port is released, there's nothing more to wait for.
settle :: proc(p: ^Fake_Port) {
    for {
        sync.mutex_lock(&p.mutex)
        done := p.read_failed || p.closed || (p.waiting && len(p.inbox) == 0 && len(p.delayed) == 0)
        sync.mutex_unlock(&p.mutex)
        if done do return
        thread.yield()
    }
}

free_fake_port :: proc(p: ^Fake_Port) {
    delete(p.inbox)
    delete(p.delayed)
    delete(p.frames)
    free(p)
}

// Answers one command, with `fault` applied. The caller holds the mutex.
@(private = "file")
answer :: proc(p: ^Fake_Port, cmd: []u8, fault: Fault) {
    reply := "\r"
    if len(cmd) > 0 && cmd[0] == 'V' do reply = VERSION_LINE

    switch fault {
    case .None:
        push_text(&p.inbox, reply)
    case .Bel:
        append(&p.inbox, 0x07)
    case .Junk:
        push_text(&p.inbox, "?\r")
    case .Late:
        push_text(&p.delayed, reply)
        p.delayed_at = time.tick_add(time.tick_now(), LATE_DELAY)
    case .Dead, .Write_Fail:
    case .Read_Fail:
        p.read_fail = true
    case .Frame:
        frame_line(p)
        push_text(&p.inbox, reply)
    case .Stray:
        push_text(&p.inbox, reply)
        push_text(&p.inbox, "\r")
    case .Malformed:
        push_text(&p.inbox, "t12\r")
        push_text(&p.inbox, reply)
    }
}

@(private = "file")
push_text :: proc(buf: ^[dynamic]u8, s: string) {
    append(buf, ..transmute([]u8)s)
}

// Sends a random classic frame to the reader, and records it.
@(private = "file")
frame_line :: proc(p: ^Fake_Port) {
    f := can.Classic_Standard{id = u32(rng_below(&p.rng, 0x800))}
    random_payload(&p.rng, &f, rng_below(&p.rng, 9))
    buf: [can.MAX_ENCODED]u8
    n, _ := can.encode_frame(f, &buf)
    append(&p.inbox, ..buf[:n])
    frame: can.Frame = f
    append(&p.frames, frame)
}
