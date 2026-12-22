package tests

import "core:testing"
import can ".."

@(test)
test_rx_queue_fifo :: proc(t: ^testing.T) {
    q := new(can.Rx_Queue)
    defer free(q)

    _, empty := can.rx_pop(q)
    testing.expect(t, !empty, "empty queue should return no frame")

    for i in 0 ..< 3 do _, _ = can.rx_push(q, can.Classic_Standard{id = u32(i)})
    for i in 0 ..< 3 {
        f, ok := can.rx_pop(q)
        testing.expect(t, ok, "queued frame should pop")
        c, _ := f.(can.Classic_Standard)
        testing.expect_value(t, c.id, u32(i))
    }
}

@(test)
test_rx_queue_drops_oldest_when_full :: proc(t: ^testing.T) {
    q := new(can.Rx_Queue)
    defer free(q)

    for i in 0 ..< can.RX_CAPACITY {
        _, full := can.rx_push(q, can.Classic_Standard{id = u32(i)})
        testing.expect(t, !full, "no drop until the queue is full")
    }
    dropped, full := can.rx_push(q, can.Classic_Standard{id = u32(can.RX_CAPACITY)})
    testing.expect(t, full, "push into a full queue should drop")
    dropped_c, _ := dropped.(can.Classic_Standard)
    testing.expect_value(t, dropped_c.id, u32(0))

    first, ok := can.rx_pop(q)
    testing.expect(t, ok, "queue should not be empty")
    first_c, _ := first.(can.Classic_Standard)
    testing.expect_value(t, first_c.id, u32(1))

    popped := 1
    last: u32
    for {
        f, more := can.rx_pop(q)
        if !more do break
        c, _ := f.(can.Classic_Standard)
        last = c.id
        popped += 1
    }
    testing.expect_value(t, popped, can.RX_CAPACITY)
    testing.expect_value(t, last, u32(can.RX_CAPACITY))
}
