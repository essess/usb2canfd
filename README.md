# usb2canfd

An [Odin](https://odin-lang.org/) package for the [WeAct Studio USB2CANFDV2 adapter](https://github.com/WeActStudio/WeActStudio.USB2CANFDV2), using its SLCAN firmware over USB serial. It runs on Linux and Windows.

This repository is a source library. There is nothing to build here and no binary to link. Consumers compile the Odin source as part of their own build.

## Requirements

- Odin `dev-2026-12-nightly:709b1cf`. Other versions are untested.
- The adapter running SLCAN firmware. Tested with `V1.0.0.0`.
- Linux: read/write access to the serial device, usually by being in the `dialout` group.
- Windows: the adapter's COM port. No driver install is needed beyond what Windows provides for USB CDC devices.

## Getting the source

Clone with the vendor documentation, which is a git submodule in `doc/WeActStudio.USB2CANFDV2/`:

```
git clone --recurse-submodules <this repo URL>
```

If you cloned without it, run `git submodule update --init` inside the repository. The library builds and its tests run without the documentation. It's only needed for the SLCAN command reference and the vendor's example scripts.

When this repository is itself a submodule of your project, `git submodule update --init` fetches it without the vendor documentation. Nested submodules are only fetched with `--recursive`, for example `git submodule update --init --recursive`, which you only need for the documentation.

## Using the library

Add this repository to your project as a git submodule. Its root is the package. The examples below put it at `usb2canfd/`, next to your `main.odin`:

```
git submodule add <this repo URL> usb2canfd
odin build .
```

Import it by its path relative to the file that contains the import:

```odin
import can "./usb2canfd"
```

If your code is in a subdirectory, adjust the path to match, for example `"../usb2canfd"` from `my_app/main.odin`. No build flags are needed.

`open` starts a background reader thread that drains the adapter continuously. Received frames wait in a queue until you take them with `receive`, which never blocks:

```odin
package my_app

import "core:fmt"
import can "./usb2canfd"

main :: proc() {
    ports, found := can.find_all(context.temp_allocator).?
    if !found {
        fmt.println("no adapter found")
        return
    }
    dev, err := can.open(ports[0]) // the first adapter found
    if err != .None do return
    defer _ = can.close(dev)

    frame := can.Classic_Standard{id = 0x123}
    _ = can.set_payload(&frame, {0xDE, 0xAD})
    if terr := can.transmit(dev, frame); terr != .None do fmt.println("transmit failed:", terr)

    for {
        f, ok := can.receive(dev)
        if !ok do break
        #partial switch &v in f {
        case can.Classic_Standard:
            fmt.println("classic std", v.id, can.payload(&v))
        case can.Remote_Extended:
            fmt.println("remote ext", v.id, len(can.payload(&v)))
        }
    }
}
```

### Finding the adapters

`find_all` returns the serial ports of the adapters attached to this machine, ready for `open`. It checks every serial port and keeps those whose USB product string contains `USB2CANV`. It returns none if no adapter is found, or if the search fails:

```odin
if ports, ok := can.find_all().?; ok {
    defer {
        for p in ports do delete(p)
        delete(ports)
    }
    dev, err := can.open(ports[0])
    if err != .None do return
    defer _ = can.close(dev)
}
```

## Examples

Each example is a separate program in `examples/`. Build one from the repository root with `odin build`, then run the binary. Most examples find the adapters with `find_all`, so they need no port. A port given as an argument overrides the search. `demo`, `speed_tx_one` and `speed_tx` use the first adapter found, and `speed_rx` uses the second, so the speed test runs with no arguments. `loopback_stress` uses the first two adapters, and its options need both ports given.

| Example | What it does | Adapters |
|---|---|---|
| `examples/demo` | Prints the firmware version, sends one frame, and prints what it receives for two seconds. The frame needs another node to acknowledge it, so run `speed_rx` on the other adapter first. | 1, plus a second node to acknowledge |
| `examples/speed_tx_one` | Sends one burst of 100 CAN FD frames with BRS at 1 Mbit/s nominal and 5 Mbit/s data, and reports how many were acknowledged. | 1 sender, with a receiver on the other adapter for acknowledgements |
| `examples/speed_rx` | Opens at 1 Mbit/s nominal and 5 Mbit/s data. Counts received frames once a second, with the number dropped. Type `q` and Enter to stop. | 1 receiver |
| `examples/speed_tx` | Sends CAN FD frames with BRS at 1 Mbit/s nominal and 5 Mbit/s data, in groups of 100 with one `transmit` each, and reports the rate once a second. Type `q` and Enter to stop. | 1 sender, with `speed_rx` on the other adapter |
| `examples/loopback_stress` | Runs each frame kind at its largest payload, at the bitrates in [Throughput](#throughput), and reports throughput against 100% bus load. | 2, wired together |
| `examples/slcan_text` | Encodes each frame kind to SLCAN text, decodes it back, and shows what the encoder and decoder reject. Uses functions that aren't public API. | 0, no adapter needed |

Build and run the demo. It uses the first adapter found:

```
odin build examples/demo -out:demo
./demo
```

To pick the port yourself, give it as an argument, for example `./demo /dev/serial/by-id/usb-WeAct_Studio_USB2CANV2_ComPort_<serial>-if00`.

Run the speed test with two adapters. Start the receiver first, then the sender. With no arguments, `speed_rx` uses the second adapter found and `speed_tx` the first:

```
odin build examples/speed_rx -out:speed_rx
odin build examples/speed_tx -out:speed_tx
./speed_rx
./speed_tx
```

To choose the ports, give them as arguments: `./speed_rx <receiver port>` and `./speed_tx <sender port>`.

This example needs no adapter. It encodes each frame kind to the SLCAN text the adapter receives, decodes it back, and prints the errors for invalid input. It calls functions that aren't public API, see [Functions not intended for public use](#functions-not-intended-for-public-use):

```
odin build examples/slcan_text -out:slcan_text
./slcan_text
```

Run the loopback stress test. With no ports, it uses the first two adapters found, with 3 seconds per run and batch mode. It runs 36 configurations, so the default takes about two minutes. To change the settings, give the sender and receiver ports, then optionally the seconds per run (default 3) and the sender mode, `batch` (the default) or `serial`:

```
odin build examples/loopback_stress -out:loopback_stress
./loopback_stress
./loopback_stress <sender port> <receiver port> [seconds per run] [serial|batch]
```

It prints a line per run and a final table. The adapters are restored to 125 kbit/s nominal and 2 Mbit/s data when it exits. If a run hits a failure, it calls `recover_device` and carries on, unless recovery fails.

## API

| Procedure | Purpose |
|---|---|
| `open(port) -> (^Device, Error)` | Opens the serial port, starts the reader thread, closes any channel left open by an earlier session (`C`, whose reply is ignored), then opens the CAN channel (`O`). Returns after the `O` reply. Each of the two replies waits up to 50 ms. Frames queued before the `C` reply are discarded. It doesn't set bitrates, so the adapter's current ones apply. The device, its receive queue and the reader's buffers are allocated with `context.allocator` at the time of the call. The reader thread keeps that allocator, so it must stay valid until `close`. |
| `find_all(allocator := context.allocator) -> Maybe([]string)` | Returns the serial ports of the adapters attached to this machine, for `open`. A port is kept when its USB product string contains `USB2CANV`. Linux returns `/dev/serial/by-id` paths, sorted by name. Windows returns COM names, sorted by instance ID. Both sort by serial number. Returns none if no adapter is found, or if the search fails. The caller owns the result: delete each string, then the slice, with the same allocator. |
| `close(dev) -> Error` | Closes the CAN channel (`C`) and waits for the reply. Then stops the reader thread, releases the port, and frees the device. The port is released even if the reply fails. If the reader has already failed with `.Read_Failed`, no `C` is sent. Call it with the same `context.allocator` that `open` used, because it frees the device with the allocator in effect at the call. |
| `receive(dev) -> (Frame, bool)` | Returns the oldest received frame, or `false` if none is waiting. Never blocks. The frame is a copy owned by the caller, with no heap allocation and nothing to free. Later reception on the reader thread can't change it. A slice from `payload(&f)` refers to the caller's `f`, so it's valid while `f` is alive. |
| `transmit(dev, frame, timeout = 10ms) -> Error` | Sends a frame and waits for the adapter's reply. A single frame is acknowledged in about 2 ms. If the wait times out, the frame's outcome is unknown, so don't retry without checking. The frame is passed by value and copied into the call, so the caller keeps ownership and the frame can be reused or changed after the call returns. The encoded bytes are in a stack buffer and nothing is retained. No heap allocation, and nothing to free. |
| `transmit_batch(dev, frames, timeout = 500ms) -> (acked: int, Error)` | Sends a slice of frames in order, in bursts of 64. Each burst is written in one go and its acknowledgements are awaited before the next. The timeout applies to each burst, not the whole call. Returns how many frames were acknowledged, and the first error. It stops after the first burst with an error, so later frames aren't sent. After a timeout, the count includes only the replies that arrived before it, because later replies are discarded. Every frame is encoded before anything is written, so an invalid frame sends nothing. The slice is only read, and the caller keeps ownership of the frames. No heap allocation. Use it for bursts; a single frame is simpler with `transmit`. |
| `version(dev) -> (string, Error)` | Returns the firmware version line. The string is allocated with the allocator that `open` used, so free it with that allocator. |
| `payload(&v) -> []u8` | Returns a frame variant's data. Pass the address of a variant from `switch &v in f`. |
| `set_payload(&v, bytes) -> bool` | Copies `bytes` into the variant's buffer and sets its data. Returns `false` if `bytes` is longer than 64. |
| `set_length(&v, n) -> bool` | Sets the data length to `n` without changing the bytes. For remote frames this is the DLC. Returns `false` if `n` is outside 0 to 64. |
| `set_nominal_bitrate(dev, bps) -> Error` | Sets a preset nominal bitrate: 5k, 10k, 20k, 33.3k, 50k, 62.5k, 75k, 83.3k, 100k, 125k, 250k, 500k, 800k or 1M. Any other value returns `.Invalid_Parameter`. |
| `set_data_bitrate(dev, bps) -> Error` | Sets a preset CAN FD data bitrate: 1M, 2M, 3M, 4M or 5M. Any other value returns `.Invalid_Parameter`. |
| `set_nominal_timing(dev, div, seg1, seg2) -> Error` | Sets custom nominal timing. The CAN clock is 60 MHz / `div`. Ranges: `div` 1 to 255, `seg1` 2 to 255, `seg2` 2 to 128. |
| `set_data_timing(dev, div, seg1, seg2) -> Error` | Sets custom CAN FD data timing. The CAN clock is 60 MHz / `div`. Ranges: `div` 1 to 32, `seg1` 1 to 32, `seg2` 1 to 16. |
| `set_mode(dev, mode) -> Error` | Sets `.Normal` or `.Silent` mode. A silent node doesn't acknowledge. A frame that no node acknowledges is normally discarded by every receiver, the silent node included. But see Error reporting under Notes and limits for a sender that has failed many times. |
| `set_auto_retransmit(dev, enabled) -> Error` | Turns automatic retransmission on or off. The vendor notes that enabling it is not recommended and may crash the adapter. |
| `set_standard_filter(dev, id, mask) -> Error` | Sets the 11-bit acceptance filter, as `[ID, mask]` in the vendor's reference. The vendor's default is 0, 0. Only the argument checks are tested here, not the acceptance rule. |
| `set_extended_filter(dev, id, mask) -> Error` | Sets the 29-bit acceptance filter, in the same `[ID, mask]` format. |
| `set_error_handler(dev, handler, user = nil) -> Error_Handler` | Sets the function that receives errors, and the pointer it gets as `user`. Returns the previous handler, or nil if none was set. See the error handler notes below the table. |
| `dropped_frames(dev) -> u64` | Returns how many received frames have been dropped since `open`, because the receive queue was full. |
| `recover_device(dev) -> Error` | Clears a failure, so commands work again. See [Failures and recovery](#failures-and-recovery). |

The `set_*` procedures for bitrate, timing, mode, retransmission and filters take effect only while the channel is closed, so each one closes the channel, sends the change, and reopens it. Calls that fail validation return `.Invalid_Parameter` before the adapter is touched. After a failure, every command returns the failure without sending anything, until `recover_device` clears it.

`set_error_handler` sets the function that receives errors. It runs on the reader thread, so keep it short. It's called for:

- `.Read_Failed`, when the serial port can't be read. The reader stops. See [Failures and recovery](#failures-and-recovery).
- `.Malformed_Reply`, for a frame line that doesn't decode, which is dropped, and for a reply that no command was waiting for. A command that gets a bad reply fails with this error and the device stops; see [Failures and recovery](#failures-and-recovery).
- `.Drop`, for each received frame dropped because the queue is full. The `user` pointer is the dropped frame, a `^can.Frame` that's valid only during the call. Every other error gets the `user` pointer you passed to `set_error_handler`.

Without a handler the errors are silent, but commands still return their own errors, and `dropped_frames` still counts drops.

`Frame` is a tagged union with one variant per kind of frame and per identifier width. A value of any variant can be passed to `transmit` directly. There are no flag fields: the variant says whether the frame is standard or extended, and whether FD frames use BRS.

| Variant | Fields | Notes |
|---|---|---|
| `Classic_Standard` | `id`, `_buf`, `data` | Classic data frame, 11-bit id, 0 to 8 bytes. |
| `Classic_Extended` | `id`, `_buf`, `data` | Classic data frame, 29-bit id, 0 to 8 bytes. |
| `Remote_Standard` | `id`, `_buf`, `data` | Classic remote request, 11-bit id. `len(data)` is the DLC, 0 to 8. No data is sent. |
| `Remote_Extended` | `id`, `_buf`, `data` | Classic remote request, 29-bit id. `len(data)` is the DLC, 0 to 8. No data is sent. |
| `FD_Standard` | `id`, `_buf`, `data` | CAN FD data frame, 11-bit id, no BRS, 0 to 64 bytes, in CAN FD steps. |
| `FD_Standard_BRS` | `id`, `_buf`, `data` | CAN FD data frame, 11-bit id, with BRS, 0 to 64 bytes, in CAN FD steps. |
| `FD_Extended` | `id`, `_buf`, `data` | CAN FD data frame, 29-bit id, no BRS, 0 to 64 bytes, in CAN FD steps. |
| `FD_Extended_BRS` | `id`, `_buf`, `data` | CAN FD data frame, 29-bit id, with BRS, 0 to 64 bytes, in CAN FD steps. |

Every variant has a 64-byte `_buf`, which is `MAX_DATA` (64) bytes. `data` is a slice that refers into `_buf`, and its length is the frame's length, or the DLC for remote frames. Don't use `_buf` directly. Read the bytes with `can.payload(&v)`, and set them with `can.set_payload(&v, bytes)`, which copies them into `_buf`. `can.set_length(&v, n)` sets the length without changing the bytes, which is how a remote frame's DLC is set. Both return `false` if the length is outside 0 to 64. CAN FD frames carry 0 to 8, 12, 16, 20, 24, 32, 48 or 64 bytes, and `transmit` returns `.Invalid_Frame` for any other length.

Internally `data` is a `core:relative` slice, which stores an offset from its own address. A copied frame still points at its own buffer, so frames can be copied, returned and queued freely.

`receive` returns a `Frame`, so read it with a type switch such as `#partial switch &v in f`, or a type assertion such as `c, ok := f.(can.Classic_Standard)`. Pass a pointer to the variant to `payload`, so the slice refers to the frame's own buffer. Remote FD frames and BRS without FD can't be represented.

### Memory and ownership

Only three calls allocate, and each says which allocator owns the result:

- **`open`** allocates the device, its receive queue (about 1.3 MB), the reader thread and its line buffer, and a copy of the port name, all with `context.allocator` as it is at the call. The reader thread is given that context, so the allocator must stay valid until `close`. **`close`** frees all of it with the allocator in effect at its call, so call it under the same allocator as `open`.
- **`version`** returns a string allocated with the allocator that `open` captured. Free it with that allocator.
- **`find_all(allocator)`** allocates the slice and each port string with `allocator`. Free each string, then the slice, with it.

Everything else is allocation-free:

- `receive` returns a `Frame` by value. Each variant has its 64-byte buffer inline, and `data` is a relative slice into it, so the caller owns a complete copy. A slice from `payload(&v)` points into that copy, and is valid while the frame is.
- `transmit` and `transmit_batch` encode into stack buffers and retain nothing. The frames you pass are only read.
- The `set_*` procedures, `set_error_handler` and `dropped_frames` don't allocate.

The error handler's `user` pointer is the one you passed to `set_error_handler`. For `.Drop` it's a `^Frame` holding the dropped frame, valid only during the call, so copy it if you keep it.

Errors are `can.Error` values. The third column lists the public calls that can return each one:

| Error | Meaning | Returned by |
|---|---|---|
| `.None` | Success. | Every call that returns `Error`. |
| `.Invalid_Frame` | The frame can't be encoded: an identifier too wide, data too long for its kind, or a length CAN FD doesn't allow. Nothing is sent. | `transmit`, `transmit_batch` |
| `.Open_Failed` | The serial port couldn't be opened. | `open`, `recover_device` |
| `.Configure_Failed` | The serial port couldn't be configured. | `open`, `recover_device` |
| `.Write_Failed` | Writing to the serial port failed or stalled for 1 s. Part of a command may have reached the adapter. The device stops accepting commands until `recover_device` succeeds. | Any call that sends a command: `open`, `close`, `transmit`, `transmit_batch`, `version`, `recover_device` and the `set_*` procedures. |
| `.Read_Failed` | Reading from the serial port failed. The reader stops, and the error handler is called with this. The device stops accepting commands until `recover_device` succeeds. | The same calls: `open`, `close`, `transmit`, `transmit_batch`, `version`, `recover_device` and the `set_*` procedures. |
| `.Timeout` | No reply arrived in time, and the outcome is unknown. If a reply still owed from an earlier timeout hasn't come after 500 ms, the command fails with this and the device stops accepting commands until `recover_device` is called. | The same calls: `open`, `close`, `transmit`, `transmit_batch`, `version`, `recover_device` and the `set_*` procedures. |
| `.Device_Rejected` | The adapter answered with BEL, so it rejected the frame or command. | The same calls: `open`, `close`, `transmit`, `transmit_batch`, `version`, `recover_device` and the `set_*` procedures. |
| `.Malformed_Reply` | A reply didn't match the command waiting for it, so the device stops accepting commands until `recover_device` succeeds. A frame line that doesn't decode is dropped and reported to the error handler, and the device keeps working. | The same calls: `open`, `close`, `transmit`, `transmit_batch`, `version`, `recover_device` and the `set_*` procedures. |
| `.Drop` | A received frame was dropped because the receive queue was full. It's passed to the error handler. | Only the error handler. No call returns it. |
| `.Invalid_Parameter` | A setting is outside the values the adapter supports. Nothing is sent. | `set_nominal_bitrate`, `set_data_bitrate`, `set_nominal_timing`, `set_data_timing`, `set_standard_filter`, `set_extended_filter`. `set_mode` and `set_auto_retransmit` accept every value. |

The non-public helpers return a subset. `decode_frame` returns only `.Malformed_Reply`, `encode_frame` only `.Invalid_Frame`, and `send_raw` the same as `transmit` without `.Invalid_Frame`.

`open` doesn't set bitrates, so the channel uses the adapter's current settings. The adapter's defaults are 125 kbit/s nominal and 2 Mbit/s CAN FD data phase, and `loopback_stress` restores those values when it exits. The `set_*` procedures change them.

The vendor's `H` and `X` commands aren't in the API. `H` switches the adapter to a binary enhance format, which the line-based reader can't parse. `X` puts the adapter into its firmware upgrade mode.

## Receive queue

The reader thread splits everything the adapter sends into lines. Frame lines go into a queue that holds 16384 frames. Your code takes them with `receive`, and it can drain the queue as fast as it likes, or slower.

If the queue is full, the oldest frame is dropped to make room. Each drop calls the error handler with `.Drop`, and the dropped frame is passed to it. `dropped_frames` returns the total.

The queue holds 16384 frames, about 1.3 MB per open device. The highest arrival rate we measured from one sender was 12,800 frames/s, with classic 0-byte frames at 1 Mbit/s. At that rate the queue fills after about 1.3 s, so your code can stall for about a second before anything is dropped. A busier bus would fill it sooner. With the earlier 4096-frame queue, the same test filled at the predicted 320 ms and dropped exactly what the arithmetic said it would. The 16384-frame boundary was checked directly, at 16384 and 16385 frames. A stall of a full second at this rate hasn't been run.

## Functions not intended for public use

`encode_frame`, `decode_frame`, `feed_bytes`, `send_raw`, `open_with_transport`, `Transport`, `rx_push`, `rx_pop`, `Rx_Queue`, `RX_CAPACITY` and `MAX_ENCODED` are exported only so the package's own tests in `tests/` can call them. `feed_bytes` hands bytes to the reader, so the tests can drive it without a port. `send_raw` sends a line that isn't a valid frame, and `open_with_transport` opens a device on a fake adapter in place of a serial port. They are not part of the supported API. Use `transmit` and `receive`, which call the encoder and the queue internally.

These names aren't covered by the API. Their names, signatures and behavior can change, and they may be made private later, with the tests moved into the package. Don't build on them.

The `examples/slcan_text` example calls `encode_frame` and `decode_frame` directly, to show the SLCAN text format. It's a demonstration of the codec, not a pattern to copy.

## Notes and limits

- **Handler rules.** Don't call `transmit`, `transmit_batch`, `version`, `close`, `recover_device`, or any `set_*` procedure from the error handler. Those wait for replies that only the reader thread can deliver, so they would deadlock.
- **One command at a time.** `transmit`, `transmit_batch`, `version`, and the commands inside `open`, `close` and `recover_device` run one at a time. A command holds a lock from the moment it's written until its reply arrives or it times out.
- **Timeouts.** A timed-out command still has its reply owed. The next command waits for owed replies before it's sent, for up to 500 ms. If one still hasn't come, that command fails with `.Timeout`, and the device stops accepting commands until `recover_device` is called. The outcome of a timed-out command is unknown, and the adapter may have acted on it.
- **Late replies.** A late reply that arrives within 500 ms is discarded, not credited to the next command.
- **Error reporting.** The adapter doesn't report bus errors to the host, and its error register (`E`) reads 0 even while frames fail. The only signal for a transmit is its reply: `.None` for an acknowledged frame and `.Device_Rejected` for BEL. That's reliable while the sender is error active. After many failed transmits the sender can become error passive, which is inferred from the behaviour below, since the error count can't be read. An error-passive sender's error flags are recessive, so a receiver can accept a frame that was rejected. In our tests, 20 rejected transmits at a rate mismatch made a silent receiver accept a frame that nothing acknowledged. Sending 100 acknowledged frames afterwards didn't always stop it. So `.Device_Rejected` doesn't always mean the peer didn't get the frame. Where that matters, check the data itself, for example with a sequence number or a checksum in the payload.
- **The adapter's parser accepts some malformed frame lines, and the peer receives a wrong frame.** It checks that the DLC or FD length code matches the number of data bytes, and rejects every mismatch we tried. It doesn't check the hex digits or the spaces, and it accepts a missing DLC. Fuzzing found corrupted frames from bad hex: `T1CBB56F63A0CB+E` went out as `T1CBB56F63A0CBBE`, and `R041D,14B3` as `R041FC14B3`. It also accepts IDs above the width: `t8000` reached the peer as `r0000`, `T200000000` as `R000000000`, and `T400000000` as `T000000000`. `transmit` never sends such a line, because it encodes every frame itself, so this only matters to code that sends raw SLCAN lines. The fuzz run is in the Tests section.
- `transmit` waits for the adapter's reply, not for a bus ACK. Without another node on the bus, the adapter rejects the frame with BEL, so `transmit` returns `.Device_Rejected`.
- Remote frames with a non-zero DLC were rejected by firmware `V1.0.0.3`, and accepted by `V1.0.0.0`. Check the adapter's version if you depend on this.
- FD frames work in loopback between two adapters. Without a second node on the bus, the firmware rejects most FD transmits.
- The OS serial line speed is fixed at 9600 baud. The adapter is USB CDC, so the line speed has no effect on the CAN bus.

## Failures and recovery

When the library can't trust the command stream, the device stops accepting commands. Each command then returns the failure at once, without sending anything, until you call `recover_device`. Frames already received can still be read with `receive`.

| Failure | Cause | What `recover_device` does |
|---|---|---|
| `.Read_Failed` | The serial port couldn't be read. The reader stops, the error handler is called, and a command that's waiting gets this error. | Releases the port, opens it again, restarts the reader, and sets the channel up again (`C`, then `O`). |
| `.Write_Failed` | A write failed or stalled. Part of a command may have reached the adapter. | The same as for `.Read_Failed`. |
| `.Malformed_Reply` | A reply didn't match the command waiting for it. | The same as for `.Read_Failed`. |
| `.Timeout` | A reply owed by an earlier timed-out command still hasn't come after 500 ms. | Clears the owed count without touching the port. A late reply that arrives afterwards is taken for the next command's reply, so only call it if you accept that. |

Call `recover_device` once you've dealt with the error, for example after logging it. It returns `.None` when there's nothing to recover. If the port can't be opened again, it returns that error and the device stays failed, so you can call it again later. `close` releases the device at any point.

After a read failure the port stays held until `recover_device` or `close` releases it. The reader doesn't close it, because a write might still be using it.

Don't call `recover_device` from the error handler. Like the other commands, it waits for replies that only the reader can deliver.

## Latency

These are how long single calls take, measured on the loopback pair at 1 Mbit/s nominal. Each row is 500 calls, or 200 for batches. Windows figures come from the VM (see [Windows numbers come from a VM](#windows-numbers-come-from-a-vm)).

| Call | Linux median | Linux slowest | Windows median | Windows slowest | Timeout |
|---|---|---|---|---|---|
| `version` | 1.0 ms | 1.2 ms | 1.0 ms | 1.1 ms | 10 ms |
| `transmit`, one 8-byte frame, acknowledged | 2.0 ms | 2.0 ms | 2.0 ms | 2.2 ms | 10 ms |
| Time until the peer's receive queue has the frame | 1.3 ms | 1.3 ms | 1.6 ms | 1.9 ms | none |
| `transmit_batch`, 64 classic frames | 9.0 ms | 9.0 ms | 9.0 ms | 9.2 ms | 500 ms per burst |
| `open` | 1.7 ms | 2.7 ms | 5.8 ms | 5.8 ms | 50 ms per reply |
| `close` | 2.3 ms | 2.3 ms | 2.2 ms | 2.2 ms | 10 ms |

- **Single frames.** An acknowledged frame takes about 2 ms from `transmit` to return. The peer's queue has it about 1.3 ms in on Linux and 1.6 ms on Windows, before the acknowledgement arrives.
- **Batches.** A 64-frame burst takes about 9 ms at 1 Mbit/s. About 7.7 ms of that is bus time, so the acknowledgement wait is about 1.3 ms per burst.
- **Tightest margins: `close` and `transmit`, both about 4×.** `close` takes up to 2.3 ms against 10 ms, and an acknowledged frame up to 2.2 ms against 10 ms. `open` has 50 ms per reply, so on Windows its 5.8 ms is about 9×. The slowest batch takes 9.2 ms against 500 ms.
- **Not in the table.** The bitrate setters close and reopen the channel, so they take longer than a frame.
- **No sleeps.** Every wait is an event or a timeout, so these are the library's own times. Windows' 15.6 ms timer tick doesn't affect them.

## Throughput

Measured with `examples/loopback_stress` at 3 seconds per run, on two adapters with firmware `V1.0.0.0`, looped together. Linux ran natively. Windows ran in a VirtualBox guest with the adapters passed through, so its figures come from a VM (see [Windows numbers come from a VM](#windows-numbers-come-from-a-vm)). Each configuration sends from one adapter to the other, and checks that every frame arrived once, in order, and intact.

The sender runs in one of two modes:

- **Serial:** one `transmit` at a time, waiting for each acknowledgement.
- **Batch:** `transmit_batch` in bursts of 64 frames.

Clean means no rejections, timeouts, missing, out-of-order or corrupt frames, queue overflows, or echoes. Each column in the table is one run of the 36 configurations, and every configuration in those runs was clean. The Windows batch column is a clean run. Other Windows batch runs with the same settings had losses, described below.

The library doesn't retry transmits, and that's deliberate. A frame that is rejected, times out, or is dropped by a receiver isn't sent again, so on a busy bus some frames will be lost. These runs are clean because the two adapters are the only nodes on the bus. Every frame is acknowledged and nothing competes for the bus. The numbers show how far the adapters can be pushed under those conditions, not what to expect on a shared bus, where losses are normal.

"Ideal fps" is the rate at 100% bus load, the reciprocal of the average bus time per frame. Bus time is the nominal-phase bits at the nominal rate plus the data-phase bits at the data rate. "Busload" is the measured bus time divided by the elapsed time. Classic bit counts include exact bit stuffing. CAN FD counts follow the ISO 11898-1 frame layout: normal stuffing on the arbitration field, ESI, DLC and data, and fixed stuffing on the stuff count and CRC. They are modelled, not measured on the wire. For a standard FD frame with BRS, 64 bytes, at 500 kbit/s nominal and 2 Mbit/s data, the model gives 347 µs per frame. In batch mode the same frame took 388 µs on both platforms.

Each cell is frames per second, with the busload in brackets.

| Frame | Nominal | Data | Ideal fps (100% load) | Linux serial | Linux batch | Windows serial | Windows batch |
|---|---|---|---|---|---|---|---|
| Classic std | 125k | - | 1042.8 | 499.2 (47.9%) | 1023.2 (97.7%) | 499.8 (47.9%) | 1022.2 (97.6%) |
| Classic std | 250k | - | 2085.6 | 500.1 (24.0%) | 1999.7 (95.2%) | 500.0 (24.0%) | 1999.3 (95.1%) |
| Classic std | 500k | - | 4171.3 | 500.1 (12.0%) | 3765.2 (89.4%) | 500.1 (12.0%) | 3764.5 (89.4%) |
| Classic std | 1M | - | 8342.6 | 500.1 (6.0%) | 7112.3 (84.4%) | 500.1 (6.0%) | 7101.3 (84.2%) |
| Classic ext | 125k | - | 879.5 | 333.4 (37.9%) | 865.6 (98.0%) | 333.4 (37.9%) | 865.4 (98.0%) |
| Classic ext | 250k | - | 1762.1 | 500.1 (28.4%) | 1702.4 (96.1%) | 500.0 (28.4%) | 1697.5 (95.8%) |
| Classic ext | 500k | - | 3524.3 | 500.1 (14.2%) | 3314.0 (93.3%) | 500.1 (14.2%) | 3278.7 (92.3%) |
| Classic ext | 1M | - | 7048.6 | 500.1 (7.1%) | 6204.3 (87.3%) | 500.1 (7.1%) | 6122.2 (86.1%) |
| Remote std | 125k | - | 2604.2 | 500.1 (19.2%) | 2462.0 (94.5%) | 500.0 (19.2%) | 2461.5 (94.5%) |
| Remote std | 250k | - | 5208.3 | 500.1 (9.6%) | 4572.3 (87.8%) | 500.2 (9.6%) | 4569.8 (87.7%) |
| Remote std | 500k | - | 10416.7 | 500.1 (4.8%) | 8001.5 (76.8%) | 500.1 (4.8%) | 8412.0 (80.8%) |
| Remote std | 1M | - | 20833.3 | 500.1 (2.4%) | 12779.0 (61.3%) | 500.0 (2.4%) | 12773.1 (61.3%) |
| Remote ext | 125k | - | 1838.2 | 500.1 (27.2%) | 1778.1 (96.7%) | 500.0 (27.2%) | 1777.8 (96.7%) |
| Remote ext | 250k | - | 3676.5 | 500.1 (13.6%) | 3369.1 (91.6%) | 500.0 (13.6%) | 3368.5 (91.6%) |
| Remote ext | 500k | - | 7352.9 | 500.1 (6.8%) | 6401.2 (87.1%) | 500.0 (6.8%) | 6399.9 (87.0%) |
| Remote ext | 1M | - | 14705.9 | 500.1 (3.4%) | 10796.8 (73.4%) | 500.0 (3.4%) | 12455.9 (84.7%) |
| FD std | 500k | - | 828.9 | 333.4 (40.2%) | 803.0 (96.8%) | 333.3 (40.2%) | 801.2 (96.6%) |
| FD std | 1M | - | 1657.6 | 500.1 (30.2%) | 1561.9 (94.2%) | 500.0 (30.2%) | 1551.4 (93.6%) |
| FD ext | 500k | - | 801.0 | 333.4 (41.6%) | 775.9 (96.8%) | 333.3 (41.6%) | 775.7 (96.8%) |
| FD ext | 1M | - | 1601.8 | 500.1 (31.2%) | 1507.9 (94.1%) | 500.0 (31.2%) | 1506.9 (94.1%) |
| FD std BRS | 500k | 1M | 1579.1 | 500.1 (31.7%) | 1488.5 (94.2%) | 500.0 (31.7%) | 1486.6 (94.1%) |
| FD std BRS | 500k | 2M | 2884.8 | 500.1 (17.3%) | 2595.8 (90.0%) | 499.8 (17.3%) | 2577.5 (89.3%) |
| FD std BRS | 500k | 4M | 4918.3 | 500.1 (10.2%) | 3583.7 (72.9%) | 499.5 (10.2%) | 3628.1 (73.8%) |
| FD std BRS | 500k | 5M | 5725.5 | 500.1 (8.7%) | 3590.0 (62.7%) | 499.8 (8.7%) | 3726.4 (65.1%) |
| FD std BRS | 1M | 1M | 1657.6 | 500.1 (30.2%) | 1567.8 (94.6%) | 499.8 (30.1%) | 1548.8 (93.5%) |
| FD std BRS | 1M | 2M | 3158.1 | 500.1 (15.8%) | 2812.4 (89.0%) | 499.8 (15.8%) | 2776.6 (87.9%) |
| FD std BRS | 1M | 4M | 5769.7 | 500.1 (8.7%) | 3657.3 (63.4%) | 500.0 (8.7%) | 3717.8 (64.4%) |
| FD std BRS | 1M | 5M | 6912.9 | 500.1 (7.2%) | 3648.1 (52.8%) | 500.0 (7.2%) | 3709.0 (53.6%) |
| FD ext BRS | 500k | 1M | 1480.9 | 500.1 (33.8%) | 1399.0 (94.5%) | 500.0 (33.8%) | 1388.8 (93.8%) |
| FD ext BRS | 500k | 2M | 2573.1 | 500.1 (19.4%) | 2347.0 (91.2%) | 500.0 (19.4%) | 2333.0 (90.7%) |
| FD ext BRS | 500k | 4M | 4076.3 | 500.1 (12.3%) | 3392.1 (83.2%) | 500.0 (12.3%) | 3429.5 (84.1%) |
| FD ext BRS | 500k | 5M | 4615.6 | 500.1 (10.8%) | 3506.2 (76.0%) | 499.8 (10.8%) | 3508.8 (76.0%) |
| FD ext BRS | 1M | 1M | 1601.8 | 500.1 (31.2%) | 1505.2 (94.0%) | 499.8 (31.2%) | 1506.9 (94.1%) |
| FD ext BRS | 1M | 2M | 2961.7 | 500.1 (16.9%) | 2658.0 (89.7%) | 499.8 (16.9%) | 2661.8 (89.8%) |
| FD ext BRS | 1M | 4M | 5146.1 | 500.1 (9.7%) | 3455.0 (67.1%) | 500.0 (9.7%) | 3478.8 (67.6%) |
| FD ext BRS | 1M | 5M | 6036.6 | 500.1 (8.3%) | 3511.3 (58.1%) | 500.0 (8.3%) | 3533.7 (58.5%) |

The table was measured again with the 16384-frame receive queue and the failure handling in [Failures and recovery](#failures-and-recovery) in place. All 36 configurations were clean in all four columns. Against the table before that run, no cell moved by more than 5%.

What the table shows:

- **Batch mode gets close to the bus limit.** Classic frames reach 84% to 98% busload at all four bitrates, on both platforms. Remote frames reach 61% to 97%, and FD BRS frames reach 53% to 95%. A classic standard frame at 1 Mbit/s takes 7.7 ms of bus time per 64-frame burst, but the burst takes 9.0 ms, so the wait for acknowledgements adds about 1.3 ms per burst.
- **Short frames top out lower in batch mode.** Remote standard at 1 Mbit/s reaches 12,800 frames/s, 61% busload. That's 64 frames every 5 ms. The bus needs about 3 ms of that, so the other 2 ms is the acknowledgement wait for each burst. The stall test saw the same 12,800 frames/s ceiling for 0-byte classic and FD frames too.
- **Serial mode is limited by the acknowledgement round trip.** Most configurations run at 500 frames/s, a round trip of 2 ms, on both platforms. Classic ext at 125 kbit/s and FD without BRS at 500 kbit/s run at 333 frames/s, a round trip of 3 ms. In batch mode both run at close to full busload, so the slowdown is in the per-command acknowledgement, not the bus. The cause isn't known yet.
- **Most of the serial round trip is adapter and USB time.** A `V` query, which doesn't touch the bus, takes about 1 ms on Linux, so most of the 2 ms per frame is turnaround, not bus time.
- **Burst size is limited by the receiving adapter.** We sent 20 bursts at each size, with `transmit_batch` sending each burst as one chunk. FD BRS at 1 Mbit/s nominal and 5 Mbit/s data with 64 bytes: 192 frames per burst arrived intact (3840 of 3840). At 256, 48 of 5120 were missing, and at 300, 158 of 6000. Classic at 1 Mbit/s with 8 bytes arrived intact up to 300 (6000 of 6000). The sender saw every frame acknowledged, even in the bursts that lost frames, so the loss only shows at the receiver. `BATCH_CHUNK` is 64, three times below the first size that lost frames.
- **Two busy senders on one bus can starve the lower-priority one.** With both adapters sending batches at once, the sender whose identifiers lose arbitration times out after about 60 frames. Its device then fails with `.Timeout` until `recover_device`. Swapping the identifiers swapped which sender timed out, so this is CAN arbitration, not a fault in either adapter. The library doesn't retry the batch for you.
- **Batch runs weren't always clean.** The December 2026 run was clean on both platforms. Earlier, all four Linux batch runs were clean. On Windows, six full batch runs at the default settings had one clean run. Four lost frames at the receiver, all in the Remote standard 1 Mbit/s configuration: 3, 4, 5 and 5 frames out of about 38,000. The sequence had no gaps, so the missing frames were at the end of those runs, and the driver reported no overflow. The sixth run had 4 frames without a reply at the sender, though every frame arrived. Replies also went missing in two other Windows runs. One had 15 frames without a reply and lost one acknowledged frame at the receiver. It used both the 64 KB queue and the 4 KB reads described below. It finished. The other had 2 frames without a reply at configuration 11, and was aborted at configuration 12, when a bitrate change timed out before any of its frames were sent. The example exits on any configuration error. I haven't reproduced that abort since.

  A scratch build tested the driver's input queue and the read size, two runs each on the same batch configuration. A 64 KB queue alone lost 4 frames in one run (Remote extended 1 Mbit/s), and 4 KB reads alone lost 9 in one (Remote standard 1 Mbit/s). Each had one clean run. Both changes together had one clean run and the run with 15 missing replies. The driver's input queue defaults to 16 KB and peaked at 1.4 KB in these runs. Neither change removed the losses, so the cause isn't known. The VM's USB path or the adapter may be responsible. A raw SLCAN burst of 2000 remote frames at 1 Mbit/s also lost frames at the peer on Linux earlier, so some of the loss may be the adapter's firmware.

### Windows numbers come from a VM

The Windows runs are in a Windows 11 x64 guest under VirtualBox, on a Linux host. The adapters are passed through to the guest over USB, so each transfer crosses the host's USB stack and VirtualBox's USB layer as well as the guest's. The Windows columns are the only Windows figures we have, and they can't show what the same adapters do on native Windows.

What the VM changes, as far as we've measured:

- **Serial round trip.** A `version` round trip takes about 1 ms on the guest and about 1 ms on native Linux. The serial columns match at 500 frames/s, so the per-command path is about the same. Most of that round trip is the adapter's turnaround, which the VM doesn't add to.
- **Configuration commands.** On the guest, `SetCommState` took about 13 ms. The library now skips it when the adapter already reports 9600 8N1, so `open` takes about 6 ms in the latest run. The bitrate setters close and reopen the channel, so they take longer than a data frame does. The table doesn't include them.
- **Batch runs.** A clean Windows batch run matched Linux closely: the classic standard frame at 1 Mbit/s reached 84.3% busload on both. The Windows batch losses are the one place where the guest may differ, since the same adapters ran cleanly on Linux. We can't separate a VM cause from an adapter cause yet.
- **Timer resolution.** Windows' default timer tick is 15.6 ms, so a `Sleep` of 1 ms takes about 16 ms. The library doesn't sleep, so it isn't affected. A consumer loop that sleeps would be. The stress example's receiver doesn't sleep, so it uses a full core while it runs.

Native Windows could be faster than these figures, since the VM adds a layer that the host doesn't have. We haven't measured native Windows, so the table doesn't say.

## Tests

Plug in the adapters and run the tests. No setup is needed, because the hardware tests find the adapters themselves. On Linux they're found under `/dev/serial/by-id`. On Windows they're found by their USB product name, which contains `USB2CANV`, and their COM ports are used.

```
odin test tests -define:ODIN_TEST_THREADS=1
```

`odin test` builds the tests and runs them in one step. Run them one at a time, because they share hardware.

To build the test program without running it, use `-build-mode:test`. This writes an executable that runs the tests when you start it:

```
odin build tests -build-mode:test -define:ODIN_TEST_THREADS=1 -out:usb2canfd_tests
./usb2canfd_tests
```

Without any adapter, the 35 protocol, queue, reader, validation and fake-adapter tests run and the 35 hardware tests log a SKIP.

The first adapter found, in serial number order, is the port, and the second is the peer. The hardware tests use the port, and the loopback tests use both. Loopback tests need the two adapters wired together: CAN_H to CAN_H, CAN_L to CAN_L, with termination. Each loopback test opens its pair with a probe frame from the first adapter to the second first. The probe checks the ID and the data, and the test fails if it doesn't arrive intact. Without two adapters, the loopback tests log a SKIP instead.

To use different adapters, set `USB2CANFD_PORT` and `USB2CANFD_PEER`. This is optional. On Linux, on the command line:

```
USB2CANFD_PORT=/dev/serial/by-id/usb-WeAct_Studio_USB2CANV2_ComPort_<serial>-if00 USB2CANFD_PEER=/dev/serial/by-id/usb-WeAct_Studio_USB2CANV2_ComPort_<serial>-if00 ./usb2canfd_tests
```

On Windows, in `cmd`, set them before you run the binary. `set USB2CANFD_PEER=` clears a variable once you're done with it:

```
set USB2CANFD_PORT=COM7
set USB2CANFD_PEER=COM8
usb2canfd_tests.exe
```

The hardware transmit test only checks that the adapter answers. A lone adapter rejects its own frame, so delivery is tested by the loopback tests.

### Fuzz tests

The fuzz tests use fixed seeds, so a failure reproduces. Each one is named `test_fuzz_*`.

- **Codec** (`fuzz_test.odin`, no adapter): every standard id at every length, 50,000 random frames and the identifier limits all encode, decode and encode again to the same text. 100,000 frames with random edits and random garbage: the decoder either rejects a line with `.Malformed_Reply`, or accepts it as the frame whose text it is.
- **Reader** (`fuzz_test.odin`, no adapter): a mixed stream of frames and garbage gives the same frames and malformed-line reports whatever the read sizes. A feed larger than the line limit keeps its frames, and a megabyte of CRs doesn't overflow the stack. Both of these failed before the fix. The receive queue matches a reference list through 200,000 random pushes and pops.
- **Fake adapter** (`fuzz_device_test.odin` and `fake_port_test.odin`, no adapter): 300 random steps of transmit, `version`, `set_mode`, receive and recover, with random faults: BEL, junk, late and lost replies, failed writes and reads, extra and malformed lines, and frames. After each step the device must match a model of the failure rules. Breaking the library three ways (letting commands write while failing, ignoring stray replies, not waiting for owed replies) each made this test fail.
- **Adapter parser** (`fuzz_adapter_test.odin`, hardware): 2,000 generated lines, of which the 1,862 that start with a frame letter are sent raw. Every valid line is acknowledged, and the peer receives it exactly. Invalid lines are refused with BEL, apart from the malformed lines the adapter acknowledges (see Notes and limits). The results are the same on Linux and Windows: 751 valid lines matched, 1,074 refused, 37 acknowledged.
- **Configuration** (`fuzz_config_test.odin`, hardware): every bitrate preset, and 50 random nominal and data timings and filter pairs within the library's ranges, are accepted by the adapter.

### Parser checks

These are fixed cases, not random ones. They use the loopback pair, and send raw lines with `send_raw`.

- **Length matrix** (`parser_length_test.odin`, hardware): 810 lines check that a DLC or FD length code matches the data. Classic and extended frames, remote frames, and FD with and without BRS are all covered. Every mismatch is refused with BEL, and nothing reaches the peer. Every match is acknowledged, and the peer receives it exactly. Remote controls with a DLC above 0 need firmware that accepts them: V1.0.0.0 does, and V1.0.0.3 rejects them.
- **Pinned firmware behaviour** (`parser_firmware_test.odin`, hardware): the adapter's wrong behaviour, recorded with the frame the peer received. Out-of-range ids (standard 0x800 and above, extended 0x20000000 and above) arrive as a remote frame or with a bit dropped. Non-hex characters in the data are replaced. These tests check that wrong behaviour, not that it's right. They fail if the firmware changes, and then the table needs updating or the test needs to expect a refusal. In-range ids are checked alongside them, and arrive unchanged.

### What the tests can't assert

- **Why the firmware does this.** The firmware is a compiled image with no source. The out-of-range results suggest that the bit above the id width is read as the remote flag, but that's inferred from the outputs. The tests pin the outputs only.
- **What happened on the bus.** The host sees BEL, the frames the peer's adapter received, and nothing else. The error register reads 0, so a refused line may still have produced error frames on the wire. The tests can't see them.
- **Absence.** "Nothing arrives" can only be checked within a time window, 100 to 200 ms here. A frame that arrives later would be missed, except that a later control compares what arrives first, so a stray frame would show up there.
- **Two lines with no explanation.** An FD line with an out-of-range id (`ba72ABA29B9683ED00BA72EE8631F17B38643`) got an acknowledgement, and no frame reached the peer. A missing DLC (`r784`) also got an acknowledgement. What the peer received for `r784` wasn't recorded. Neither is pinned.
- **Other inputs.** The non-hex mappings are pinned only for the three lines shown. The rule that maps other bad digits isn't known, so other lines may map differently.
- **Other firmware.** The pinned behaviour and the remote controls were checked on V1.0.0.0 only. V1.0.0.3 rejects remote frames with a DLC above 0, so the matrix would fail there.
- **Delivery to every node.** An acknowledgement from the adapter doesn't show that every node on a bus received the frame. The loopback tests cover one peer.

## Layout

- Repository root: the package. `slcan.odin` is the protocol, `device.odin` is the API and reader thread, `config.odin` holds the bitrate, timing, mode, retransmission and filter commands, `rx_queue.odin` is the receive queue, and `serial_linux.odin` and `serial_windows.odin` are the platform backends.
- `tests/`: protocol, queue, reader, validation, hardware, loopback, mismatch, configuration, fuzz and parser tests. The reader and fuzz tests feed bytes straight to the reader, or use a fake adapter, so they need no adapter.
- `examples/demo/`: a runnable consumer example.
- `examples/speed_tx_one/`, `examples/speed_tx/`, `examples/speed_rx/`: ports of the vendor's `CDC_SpeedTest_Tx_One.py`, `CDC_SpeedTest_Tx.py` and `CDC_SpeedTest_Rx.py`. The first sends one burst of 100 CAN FD frames and reports how many were acknowledged. The second sends groups of 100 frames until you type `q`, reporting the rate once a second. The third counts received frames once a second. Both sides set 1 Mbit/s nominal and 5 Mbit/s data. Run the receiver on one adapter and a transmitter on the other.
- `examples/loopback_stress/`: runs every frame kind at its largest payload, at each bitrate it supports, over a loopback pair. It checks every frame, and compares throughput with the 100% bus load for those frames. See Examples and Throughput above.
- `doc/`: vendor documentation for the WeAct adapter, including the SLCAN command reference in `doc/WeActStudio.USB2CANFDV2/README.md`. The vendor's repository is a git submodule there.
