package usb2canfd

// Frames received but not yet taken by `receive`. When the queue is full, the oldest frame is dropped.
//
// Memory: the queue is a fixed ring buffer with no allocator of its own. `open` allocates one on the heap for each
// device (about 1.3 MB: 16384 frames of 80 bytes) and `close` frees it. Pushing and popping never allocate, and each
// queued frame is a value with its data inline, so the queue owns its frames.
RX_CAPACITY :: 16384

// The ring buffer. `_buf` holds the frames, `_head` is the oldest one, and `_count` is how many are queued. Guarded by
// the device's mutex, not by the queue itself.
Rx_Queue :: struct {
    _buf:   [RX_CAPACITY]Frame,
    _head:  int,
    _count: int,
}

// Appends `f`. If the queue was full, the oldest frame is dropped to make room, and returned with `was_full` true.
rx_push :: proc(q: ^Rx_Queue, f: Frame) -> (dropped: Frame, was_full: bool) {
    if q._count == RX_CAPACITY {
        dropped = q._buf[q._head]
        q._head = (q._head + 1) % RX_CAPACITY
        q._count -= 1
        was_full = true
    }
    q._buf[(q._head + q._count) % RX_CAPACITY] = f
    q._count += 1
    return dropped, was_full
}

// Removes and returns the oldest frame, or false if the queue is empty.
rx_pop :: proc(q: ^Rx_Queue) -> (Frame, bool) {
    if q._count == 0 do return {}, false
    f := q._buf[q._head]
    q._head = (q._head + 1) % RX_CAPACITY
    q._count -= 1
    return f, true
}
