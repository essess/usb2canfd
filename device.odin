package usb2canfd

import "base:intrinsics"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Default wait for `transmit`, and for the single commands in `close`, `version` and the configuration. A single frame
// takes about 2 ms to acknowledge. `open` uses OPEN_TIMEOUT instead.
DEFAULT_TIMEOUT :: 10 * time.Millisecond

// Wait for each reply to `open`'s `C` and `O`, and to the same pair when `recover_device` reopens the channel. Opening takes
// about 2 ms on Linux and 6 ms on Windows, so the default would leave little margin on a slow machine.
OPEN_TIMEOUT :: 50 * time.Millisecond

// Default wait for each burst in `transmit_batch`. A burst of 64 frames at the slowest rate, FD without BRS at 125 kbit/s, takes about 360 ms on the wire.
BATCH_TIMEOUT :: 500 * time.Millisecond

// How long a command waits for replies still owed by earlier timed-out commands before it fails. A late reply comes
// within the time it takes to send the burst, so this is the batch timeout.
@(private)
OWED_WAIT :: BATCH_TIMEOUT

// Bytes read from the device but not yet split into lines. Bounded so a device that never sends a terminator can't grow it forever.
@(private)
RX_LIMIT :: 64 * 1024

// Called on the reader thread for each error the library reports, and for each dropped frame. For `.Drop`, `user` is a
// `^Frame` holding the dropped frame, and is valid only during the call. For every other error it's the pointer given to
// `set_error_handler`. Don't call `transmit`, `transmit_batch`, `version`, `close`, `recover_device` or any `set_*`
// procedure from it: they wait for replies that only the reader thread can deliver, so they would deadlock.
Error_Handler :: proc(err: Error, user: rawptr)

// What a device uses in place of a serial port, for the package's own tests. Each procedure gets `user`. `read` blocks
// until bytes arrive, and returns 0 with no error once `wake` has been called. It's not part of the supported API.
Transport :: struct {
    user:  rawptr,
    open:  proc(user: rawptr) -> Error,
    close: proc(user: rawptr),
    wake:  proc(user: rawptr),
    read:  proc(user: rawptr, buf: []u8) -> (int, Error),
    write: proc(user: rawptr, data: []u8) -> Error,
}

// An open adapter, returned by `open` and freed by `close`. Each open device has its own reader thread.
Device :: struct {
    _port:      string, // as given to `open`. `recover_device` opens it again.
    _handle:    _Handle,
    _transport: ^Transport, // set instead of a port by `open_with_transport`, otherwise nil
    _port_open: bool, // the port is held. False after a failed reopen, or once it's released.
    _reader:    ^thread.Thread,
    _stop:      bool, // atomic
    _bytes_in:  [dynamic]u8, // reader thread only
    _skipping:  bool, // reader thread only: discarding the rest of a line that was too long
    _frames:    ^Rx_Queue, // guarded by mutex
    _dropped:   u64, // frames dropped from _frames, guarded by mutex
    _on_error:  Error_Handler, // guarded by mutex
    _user:      rawptr, // guarded by mutex
    _cmd_mutex: sync.Mutex, // one command at a time, held from write until its reply or timeout
    _mutex:     sync.Mutex, // guards the reply state, _failure, _frames, _dropped, _on_error and _user
    _cond:      sync.Cond,
    _waiting:   _Wait_Kind,
    _done:      bool,
    _owed:      int, // replies still due for commands that timed out. They come first, so they're discarded.
    _expect:    int, // replies still due for the current batch
    _rejects:   int, // BEL replies in the current batch
    _result:    Error,
    _text:      string,
    _failure:   Error, // the error every command returns until `recover_device` clears it. Guarded by mutex.
}

_Wait_Kind :: enum {
    None,
    Ack,
    Text,
    Batch,
}

// Opens the adapter on `port` ("/dev/ttyACM0" on Linux, "COM7" on Windows) and returns the device. Starts the device's
// reader thread, closes any CAN channel an earlier session left open (a `C` whose reply is ignored),
// then opens the CAN channel (`O`) and waits for its reply. Frames queued before the `C` reply are discarded. The
// adapter's current bitrates apply.
//
// Ownership: the device, its receive queue (about 1.3 MB), the reader's line buffer and a copy of `port` are allocated
// with `context.allocator` at the time of the call. The reader thread is given that context, so the allocator must stay
// valid until `close`, which frees everything with the allocator in effect at its own call.
//
// On failure it returns nil and the error, and the port is closed again. `.Open_Failed` and `.Configure_Failed` mean
// the port couldn't be opened or set up. Otherwise the error is from the `C` or `O` command.
open :: proc(port: string) -> (^Device, Error) {
    handle, open_err := _serial_open(port)
    if open_err != .None do return nil, open_err
    d := new(Device)
    d._port = strings.clone(port)
    d._handle = handle
    d._port_open = true
    return start_device(d)
}

// Opens a device on `t` instead of a serial port, and sets up its channel as `open` does. For the package's own tests,
// which fake the adapter. It's not part of the supported API.
open_with_transport :: proc(t: ^Transport) -> (^Device, Error) {
    d := new(Device)
    d._port = strings.clone("transport")
    d._transport = t
    d._port_open = true
    return start_device(d)
}

// Starts the reader on `d` and sets up its channel. Closes and returns nothing if the channel can't be set up.
@(private)
start_device :: proc(d: ^Device) -> (^Device, Error) {
    d._bytes_in = make([dynamic]u8)
    d._frames = new(Rx_Queue)
    start_reader(d)

    sync.mutex_lock(&d._cmd_mutex)
    err := channel_on(d, true)
    sync.mutex_unlock(&d._cmd_mutex)
    if err != .None {
        _ = close(d)
        return nil, err
    }
    return d, .None
}

// Closes the CAN channel (`C`) and waits for its reply. Then stops the reader thread, releases the port and frees `d`,
// its port name, its line buffer and its receive queue. The port is released even if the reply fails, and the returned
// error is the channel close result. If the reader has already failed with `.Read_Failed`, no `C` is sent and the
// failure is returned. Call it with the same `context.allocator` that `open` used, because everything is freed with the
// allocator in effect at the call. `d` must not be used afterwards.
close :: proc(d: ^Device) -> Error {
    sync.mutex_lock(&d._cmd_mutex)
    err: Error
    if d._port_open && failure(d) != .Read_Failed {
        close_cmd := [2]u8{'C', '\r'}
        _ = drain_owed(d)
        _, err = exchange(d, close_cmd[:], .Ack, DEFAULT_TIMEOUT)
    } else {
        err = failure(d)
    }
    sync.mutex_unlock(&d._cmd_mutex)

    stop_reader(d)
    delete(d._port)
    delete(d._bytes_in)
    free(d._frames)
    free(d)
    return err
}

// Returns the oldest received frame, or false if none is waiting. Never blocks. The frame is a copy owned by the caller,
// with no heap allocation and nothing to free. Later reception on the reader thread can't change it. Frames already
// received are still returned after a failure.
receive :: proc(d: ^Device) -> (Frame, bool) {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    return rx_pop(d._frames)
}

// Sets the handler that receives the library's errors, and the pointer it gets as `user`. Returns the previous handler,
// which is nil if none was set. The handler runs on the reader thread; see `Error_Handler`. `user` isn't owned or
// freed by the library. It must stay valid while the handler is set, and it's passed to the handler as it is, except
// for `.Drop`, which passes a `^Frame` to the dropped frame instead, valid only during the call.
set_error_handler :: proc(d: ^Device, handler: Error_Handler, user: rawptr = nil) -> Error_Handler {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    previous := d._on_error
    d._on_error = handler
    d._user = user
    return previous
}

// Returns how many received frames have been dropped because the receive queue was full, since `open`.
dropped_frames :: proc(d: ^Device) -> u64 {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    return d._dropped
}

// Clears a failure, so commands work again, and returns the result. Call it when you've dealt with the error. Each
// failure is cleared the least it needs:
// - `.Timeout`: a reply is still owed after the wait. Its count is cleared without touching the port. A late reply that
//   still arrives is taken for the next command's reply, so only call this if you accept that.
// - `.Read_Failed`, `.Write_Failed`, `.Malformed_Reply`: the port is released and opened again, the reader restarted, and
//   the channel is set up again (`C`, then `O`). Frames already received are kept. If the port can't be opened, the
//   device stays failed, and the error is returned.
// Returns `.None` when there's no failure. Don't call it from the error handler.
recover_device :: proc(d: ^Device) -> Error {
    sync.mutex_lock(&d._cmd_mutex)
    defer sync.mutex_unlock(&d._cmd_mutex)
    #partial switch failure(d) {
    case .None:
        return .None
    case .Timeout:
        sync.mutex_lock(&d._mutex)
        d._owed = 0
        d._failure = .None
        sync.mutex_unlock(&d._mutex)
        return .None
    }

    stop_reader(d)
    sync.mutex_lock(&d._mutex)
    d._owed = 0
    d._waiting = .None
    d._done = false
    d._failure = .None
    sync.mutex_unlock(&d._mutex)

    handle, err := port_open(d)
    if err != .None {
        set_failure(d, err)
        return err
    }
    d._handle = handle
    d._port_open = true
    start_reader(d)
    err = channel_on(d, false)
    set_failure(d, err)
    return err
}

// Returns the firmware's version line, for example "WeAct Studio V1.0.0.0".
// Ownership: the string is allocated by the reader thread with the allocator that `open` captured. The caller owns it,
// and frees it with that allocator, normally `context.allocator` from the `open` call.
version :: proc(d: ^Device) -> (string, Error) {
    cmd := [2]u8{'V', '\r'}
    return _command(d, cmd[:], .Text, DEFAULT_TIMEOUT)
}

// Sends one frame and waits up to `timeout` for the adapter's reply. The reply comes from the adapter, not the bus: with
// no other node on the bus the adapter rejects the frame, and this returns `.Device_Rejected`. `.Timeout` means no reply
// arrived, and the frame's outcome is unknown, so don't retry without checking. `.Invalid_Frame` means the frame can't be
// encoded, and nothing is sent. The frame is passed by value and encoded into a stack buffer, so the caller keeps
// ownership, and nothing is allocated or retained.
transmit :: proc(d: ^Device, f: Frame, timeout := DEFAULT_TIMEOUT) -> Error {
    buf: [MAX_ENCODED]u8
    n, err := encode_frame(f, &buf)
    if err != .None do return err
    _, cerr := _command(d, buf[:n], .Ack, timeout)
    return cerr
}

// Sends `line` as it is, and waits for the reply as `transmit` does. `line` must end with CR. The package's own tests use
// it to send lines that aren't valid frames, to compare the adapter's parser with the decoder. It's not part of the
// supported API.
send_raw :: proc(d: ^Device, line: []u8) -> Error {
    _, err := _command(d, line, .Ack, DEFAULT_TIMEOUT)
    return err
}

// Sends `frames` in order, in bursts of up to BATCH_CHUNK frames. Each burst is written in one go, and the call waits up
// to `timeout` for its replies before it writes the next burst. Returns how many frames were acknowledged, and the first
// error. It stops after the first burst with an error, so later frames aren't sent. After a timeout, the count includes
// only the replies that arrived before it, because later replies are discarded. Every frame is checked before anything
// is written: an invalid frame sends nothing and returns `.Invalid_Frame` with 0 acknowledged. The slice is only read.
transmit_batch :: proc(d: ^Device, frames: []Frame, timeout := BATCH_TIMEOUT) -> (acked: int, err: Error) {
    tmp: [MAX_ENCODED]u8
    for f in frames {
        if _, e := encode_frame(f, &tmp); e != .None do return 0, e
    }

    stage: [BATCH_CHUNK * MAX_ENCODED]u8
    for start := 0; start < len(frames); start += BATCH_CHUNK {
        end := min(start + BATCH_CHUNK, len(frames))
        n := 0
        for f in frames[start:end] {
            m, _ := encode_frame(f, &tmp)
            copy(stage[n:], tmp[:m])
            n += m
        }
        got, berr := batch_command(d, stage[:n], end - start, timeout)
        acked += got
        if berr != .None do return acked, berr
    }
    return acked, .None
}

// Frames per burst. The adapter lost frames at the peer in a burst of 300 FD frames at 5 Mbit/s, but received bursts of
// 50 and 100 cleanly, so 64 leaves some margin.
@(private)
BATCH_CHUNK :: 64

// Runs one command: waits for the reply, or the timeout. Takes the command lock.
@(private)
_command :: proc(d: ^Device, bytes: []u8, kind: _Wait_Kind, timeout: time.Duration) -> (text: string, err: Error) {
    sync.mutex_lock(&d._cmd_mutex)
    defer sync.mutex_unlock(&d._cmd_mutex)
    return command_locked(d, bytes, kind, timeout)
}

// Runs one command. The caller holds _cmd_mutex.
@(private)
command_locked :: proc(d: ^Device, bytes: []u8, kind: _Wait_Kind, timeout: time.Duration) -> (text: string, err: Error) {
    if f := failure(d); f != .None do return "", f
    if drain_owed(d) do return "", .Timeout
    return exchange(d, bytes, kind, timeout)
}

// Writes `bytes` and waits for one reply per frame. A timeout leaves the remaining replies owed.
@(private)
batch_command :: proc(d: ^Device, bytes: []u8, replies: int, timeout: time.Duration) -> (acked: int, err: Error) {
    sync.mutex_lock(&d._cmd_mutex)
    defer sync.mutex_unlock(&d._cmd_mutex)
    if f := failure(d); f != .None do return 0, f
    if drain_owed(d) do return 0, .Timeout
    return batch_exchange(d, bytes, replies, timeout)
}

// Writes `bytes` and waits for the reply the reader delivers: an acknowledgement, or a text line for `.Text`.
// If the wait times out, the reply is still owed. Its later arrival is discarded, so it can't be taken for this command's successor.
// The caller holds _cmd_mutex.
@(private)
exchange :: proc(d: ^Device, bytes: []u8, kind: _Wait_Kind, timeout: time.Duration) -> (text: string, err: Error) {
    sync.mutex_lock(&d._mutex)
    // The reader can fail at any moment. A command that starts after that must not wait for replies it can't get.
    if d._failure == .Read_Failed {
        sync.mutex_unlock(&d._mutex)
        return "", .Read_Failed
    }
    d._waiting = kind
    d._done = false
    d._result = .None
    d._text = ""
    sync.mutex_unlock(&d._mutex)

    if werr := port_write(d, bytes); werr != .None {
        fail_write(d, werr)
        return "", werr
    }

    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    start := time.tick_now()
    for !d._done {
        remaining := timeout - time.tick_since(start)
        if remaining <= 0 {
            d._waiting = .None
            d._owed += 1
            return "", .Timeout
        }
        sync.cond_wait_with_timeout(&d._cond, &d._mutex, remaining)
    }
    d._waiting = .None
    return d._text, d._result
}

// Writes `bytes` and waits for one reply per frame. The caller holds _cmd_mutex.
@(private)
batch_exchange :: proc(d: ^Device, bytes: []u8, replies: int, timeout: time.Duration) -> (acked: int, err: Error) {
    sync.mutex_lock(&d._mutex)
    if d._failure == .Read_Failed {
        sync.mutex_unlock(&d._mutex)
        return 0, .Read_Failed
    }
    d._waiting = .Batch
    d._done = false
    d._expect = replies
    d._rejects = 0
    d._result = .None
    sync.mutex_unlock(&d._mutex)

    if werr := port_write(d, bytes); werr != .None {
        fail_write(d, werr)
        return 0, werr
    }

    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    start := time.tick_now()
    for !d._done {
        remaining := timeout - time.tick_since(start)
        if remaining <= 0 {
            d._waiting = .None
            d._owed += d._expect
            return (replies - d._expect) - d._rejects, .Timeout
        }
        sync.cond_wait_with_timeout(&d._cond, &d._mutex, remaining)
    }
    d._waiting = .None
    acked = (replies - d._expect) - d._rejects
    err = d._result
    if err == .None && d._rejects > 0 do err = .Device_Rejected
    return acked, err
}

// Waits for the replies still owed by earlier timed-out commands, so they can't be taken for this command's reply. Caller
// holds _cmd_mutex. If they still haven't come after OWED_WAIT, the device fails with `.Timeout` until `recover_device`,
// and this returns true. Returns early without failing if the reader fails meanwhile.
@(private)
drain_owed :: proc(d: ^Device) -> (expired: bool) {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    start := time.tick_now()
    for d._owed > 0 {
        if d._failure != .None do return false
        remaining := OWED_WAIT - time.tick_since(start)
        if remaining <= 0 {
            d._owed = 0
            d._failure = .Timeout
            return true
        }
        sync.cond_wait_with_timeout(&d._cond, &d._mutex, remaining)
    }
    return false
}

@(private)
failure :: proc(d: ^Device) -> Error {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    return d._failure
}

@(private)
set_failure :: proc(d: ^Device, err: Error) {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    d._failure = err
}

@(private)
fail_write :: proc(d: ^Device, err: Error) {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    d._waiting = .None
    d._failure = err
}

// Sets up the adapter's CAN channel: `C`, whose reply is ignored, then `O`, which must be acknowledged. The caller holds
// _cmd_mutex. Drops the queued frames first if `discard_queued` is set.
@(private)
channel_on :: proc(d: ^Device, discard_queued: bool) -> Error {
    close_cmd := [2]u8{'C', '\r'}
    _, _ = command_locked(d, close_cmd[:], .Ack, OPEN_TIMEOUT)

    if discard_queued {
        sync.mutex_lock(&d._mutex)
        for {
            if _, ok := rx_pop(d._frames); !ok do break
        }
        sync.mutex_unlock(&d._mutex)
    }

    open_cmd := [2]u8{'O', '\r'}
    _, err := command_locked(d, open_cmd[:], .Ack, OPEN_TIMEOUT)
    return err
}

// The port procedures. A device with a transport uses the transport's, and any other uses the serial port.
@(private)
port_open :: proc(d: ^Device) -> (_Handle, Error) {
    if d._transport != nil do return {}, d._transport.open(d._transport.user)
    return _serial_open(d._port)
}

@(private)
port_close :: proc(d: ^Device) {
    if d._transport != nil {
        d._transport.close(d._transport.user)
        return
    }
    _serial_close(d._handle)
}

@(private)
port_wake :: proc(d: ^Device) {
    if d._transport != nil {
        d._transport.wake(d._transport.user)
        return
    }
    _serial_wake(d._handle)
}

@(private)
port_read :: proc(d: ^Device, buf: []u8) -> (int, Error) {
    if d._transport != nil do return d._transport.read(d._transport.user, buf)
    return _serial_read(d._handle, buf)
}

@(private)
port_write :: proc(d: ^Device, data: []u8) -> Error {
    if d._transport != nil do return d._transport.write(d._transport.user, data)
    return _serial_write(d._handle, data)
}

// Starts the reader thread on the device's port. The caller holds _cmd_mutex.
@(private)
start_reader :: proc(d: ^Device) {
    intrinsics.atomic_store(&d._stop, false)
    clear(&d._bytes_in)
    d._skipping = false
    d._reader = thread.create_and_start_with_poly_data(d, reader_main, context)
}

// Stops the reader thread and releases the port. Keeps the device's other state. The caller holds _cmd_mutex.
@(private)
stop_reader :: proc(d: ^Device) {
    intrinsics.atomic_store(&d._stop, true)
    if d._port_open do port_wake(d)
    if d._reader != nil {
        thread.join(d._reader)
        thread.destroy(d._reader)
        d._reader = nil
    }
    if d._port_open {
        port_close(d)
        d._port_open = false
    }
}

@(private)
reader_main :: proc(d: ^Device) {
    buf: [READ_CHUNK]u8
    for !intrinsics.atomic_load(&d._stop) {
        n, err := port_read(d, buf[:])
        if err != .None {
            fail_reader(d, err)
            return
        }
        if n == 0 do continue
        feed_bytes(d, buf[:n])
    }
}

// The reader has stopped. Fails the command that's waiting, and every command after it, until `recover_device`. The
// port stays held until `recover_device` or `close` releases it, so it isn't closed while a write may use it.
@(private)
fail_reader :: proc(d: ^Device, err: Error) {
    sync.mutex_lock(&d._mutex)
    d._failure = err
    if d._waiting != .None {
        d._result = err
        d._done = true
    }
    sync.cond_broadcast(&d._cond)
    sync.mutex_unlock(&d._mutex)
    report(d, err)
}

// Bytes the reader takes per read. `feed_bytes` splits larger input into pieces this size, so the result doesn't depend on
// how the caller splits its bytes.
@(private)
READ_CHUNK :: 256

// Feeds bytes as if the reader had read them from the port. The reader thread calls it for each read. It's exported so
// the package's own tests can drive it without a port; it's not part of the supported API.
feed_bytes :: proc(d: ^Device, data: []u8) {
    rest := data
    for len(rest) > 0 {
        n := min(len(rest), READ_CHUNK)
        feed_chunk(d, rest[:n])
        rest = rest[n:]
    }
}

// Handles one read of at most READ_CHUNK bytes.
@(private)
feed_chunk :: proc(d: ^Device, data: []u8) {
    rest := data
    if d._skipping {
        _, _, used, found := next_line(rest)
        if !found do return
        rest = rest[used:]
        d._skipping = false
    }
    if len(d._bytes_in) + len(rest) > RX_LIMIT {
        // No terminator in RX_LIMIT bytes, so this isn't a line the adapter sends. Drop it through the next terminator,
        // so its tail isn't taken for a reply.
        clear(&d._bytes_in)
        d._skipping = true
        report(d, .Malformed_Reply)
        feed_chunk(d, rest)
        return
    }
    append(&d._bytes_in, ..rest)
    dispatch(d)
}

// Splits every complete line in the read buffer. Frame lines go to the receive queue. Everything else is a reply.
@(private)
dispatch :: proc(d: ^Device) {
    pos := 0
    for pos < len(d._bytes_in) {
        line, term, n, found := next_line(d._bytes_in[pos:])
        if !found do break
        pos += n
        if len(line) > 0 && is_frame_start(line[0]) {
            if frame, err := decode_frame(line); err == .None {
                push_frame(d, frame)
            } else {
                report(d, .Malformed_Reply)
            }
            continue
        }
        if deliver_reply(d, line, term) do report(d, .Malformed_Reply)
    }
    remove_range(&d._bytes_in, 0, pos)
}

@(private)
push_frame :: proc(d: ^Device, f: Frame) {
    sync.mutex_lock(&d._mutex)
    dropped, was_full := rx_push(d._frames, f)
    if was_full do d._dropped += 1
    sync.mutex_unlock(&d._mutex)
    if was_full do report_drop(d, dropped)
}

// Gives the reply to the command waiting for it. Returns true if no command was waiting for it, so the caller can report it.
@(private)
deliver_reply :: proc(d: ^Device, line: []u8, term: u8) -> (stray: bool) {
    sync.mutex_lock(&d._mutex)
    defer sync.mutex_unlock(&d._mutex)
    if d._owed > 0 {
        d._owed -= 1
        if d._owed == 0 do sync.cond_signal(&d._cond)
        return false
    }
    if d._waiting == .None || d._done do return true
    if d._waiting == .Batch {
        if term == BEL {
            d._rejects += 1
        } else if len(line) > 0 {
            fail_waiter(d, .Malformed_Reply)
            return false
        }
        d._expect -= 1
        if d._expect > 0 do return false
        d._done = true
        sync.cond_signal(&d._cond)
        return false
    }
    switch {
    case term == BEL:
        d._result = .Device_Rejected
    case len(line) == 0 && d._waiting == .Ack:
        d._result = .None
    case len(line) > 0 && d._waiting == .Text:
        d._text = strings.clone(string(line))
        d._result = .None
    case:
        fail_waiter(d, .Malformed_Reply)
        return false
    }
    d._done = true
    sync.cond_signal(&d._cond)
    return false
}

// Ends the waiting command with `err`, and fails the device until `recover_device`. The caller holds _mutex.
@(private)
fail_waiter :: proc(d: ^Device, err: Error) {
    d._failure = err
    d._result = err
    d._done = true
    sync.cond_signal(&d._cond)
}

@(private)
report :: proc(d: ^Device, err: Error) {
    sync.mutex_lock(&d._mutex)
    handler := d._on_error
    user := d._user
    sync.mutex_unlock(&d._mutex)
    if handler != nil do handler(err, user)
}

@(private)
report_drop :: proc(d: ^Device, dropped: Frame) {
    sync.mutex_lock(&d._mutex)
    handler := d._on_error
    sync.mutex_unlock(&d._mutex)
    if handler == nil do return
    frame := dropped
    handler(.Drop, rawptr(&frame))
}

// Returns the bytes before the next CR or BEL, the terminator, and how many bytes to consume including it.
@(private)
next_line :: proc(buf: []u8) -> (line: []u8, term: u8, n: int, found: bool) {
    for c, i in buf {
        if c == '\r' || c == BEL do return buf[:i], c, i + 1, true
    }
    return nil, 0, 0, false
}

@(private)
is_frame_start :: proc(c: u8) -> bool {
    switch c {
    case 't', 'T', 'r', 'R', 'd', 'D', 'b', 'B':
        return true
    }
    return false
}

@(private)
BEL :: 0x07
