#+build linux
package usb2canfd

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// The port, and a pipe that wakes a blocked read, so `close` doesn't have to wait for data.
_Handle :: struct {
    fd:     posix.FD,
    wake_r: posix.FD,
    wake_w: posix.FD,
}

// How long a write may wait for the port to take more bytes before it's reported as a timeout.
@(private)
WRITE_WAIT_MS :: 1000

_serial_open :: proc(port: string) -> (_Handle, Error) {
    path := strings.clone_to_cstring(port, context.temp_allocator)
    fd := posix.open(path, {.RDWR, .NOCTTY, .NONBLOCK})
    if fd < 0 do return {}, .Open_Failed

    t: posix.termios
    if posix.tcgetattr(fd, &t) != .OK {
        posix.close(fd)
        return {}, .Configure_Failed
    }
    t.c_iflag -= {.IGNBRK, .BRKINT, .PARMRK, .ISTRIP, .INLCR, .IGNCR, .ICRNL, .IXON}
    t.c_oflag -= {.OPOST}
    t.c_lflag -= {.ECHO, .ECHONL, .ICANON, .ISIG, .IEXTEN}
    t.c_cflag -= {.PARENB}
    t.c_cflag += {.CS8, .CREAD, .CLOCAL}
    t.c_cc[.VMIN] = 0
    t.c_cc[.VTIME] = 0
    posix.cfsetispeed(&t, .B9600)
    posix.cfsetospeed(&t, .B9600)
    if posix.tcsetattr(fd, .TCSANOW, &t) != .OK {
        posix.close(fd)
        return {}, .Configure_Failed
    }
    posix.tcflush(fd, .TCIOFLUSH)

    wake: [2]posix.FD
    if posix.pipe(&wake) != .OK {
        posix.close(fd)
        return {}, .Open_Failed
    }
    return _Handle{fd = fd, wake_r = wake[0], wake_w = wake[1]}, .None
}

_serial_close :: proc(h: _Handle) {
    posix.close(h.wake_r)
    posix.close(h.wake_w)
    posix.close(h.fd)
}

// Makes a `_serial_read` that's waiting for data return at once.
_serial_wake :: proc(h: _Handle) {
    b: u8 = 1
    posix.write(h.wake_w, &b, 1)
}

// Blocks until the port has data or `_serial_wake` is called. Returns 0 bytes when woken without data.
_serial_read :: proc(h: _Handle, buf: []u8) -> (int, Error) {
    pfds := [2]posix.pollfd{{fd = h.fd, events = {.IN}}, {fd = h.wake_r, events = {.IN}}}
    if posix.poll(&pfds[0], 2, -1) < 0 {
        if posix.errno() == .EINTR do return 0, .None
        return 0, .Read_Failed
    }
    if .IN in pfds[1].revents do return 0, .None
    // A hung-up or failed port stays readable, so report it rather than looping on it.
    if pfds[0].revents & {.ERR, .HUP, .NVAL} != {} do return 0, .Read_Failed
    n := posix.read(h.fd, raw_data(buf), len(buf))
    if n > 0 do return int(n), .None
    if n == 0 do return 0, .Read_Failed
    if posix.errno() == .EAGAIN do return 0, .None
    return 0, .Read_Failed
}

// Writes all of `data`, waiting for the port to have room whenever its output buffer is full.
_serial_write :: proc(h: _Handle, data: []u8) -> Error {
    off := 0
    for off < len(data) {
        remaining := len(data) - off
        n := posix.write(h.fd, raw_data(data[off:]), uint(remaining))
        if n > 0 {
            off += int(n)
            continue
        }
        if n < 0 && posix.errno() != .EAGAIN do return .Write_Failed
        pfd := posix.pollfd{fd = h.fd, events = {.OUT}}
        ready := posix.poll(&pfd, 1, WRITE_WAIT_MS)
        if ready == 0 do return .Write_Failed
        if ready < 0 && posix.errno() != .EINTR do return .Write_Failed
    }
    return .None
}

// The adapters' ports under /dev/serial/by-id, sorted by name. A port is kept when the device's USB product string,
// read from sysfs, contains DISCOVERY_MATCH. The by-id name is only a symlink, so the description comes from the device.
// Only the returned strings and the returned array use `allocator`; paths, links and file contents use the temporary
// allocator and are freed on return.
@(private)
_find_adapter_ports :: proc(allocator: runtime.Allocator) -> [dynamic]string {
    found := make([dynamic]string, allocator)
    entries, err := os.read_all_directory_by_path("/dev/serial/by-id", context.temp_allocator)
    if err != nil do return found

    slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
    for e in entries {
        link := strings.concatenate({"/dev/serial/by-id/", e.name}, context.temp_allocator)
        target, lerr := os.read_link(link, context.temp_allocator)
        if lerr != nil do continue
        product_path := strings.concatenate({"/sys/class/tty/", filepath.base(target), "/device/../product"}, context.temp_allocator)
        product, perr := os.read_entire_file_from_path(product_path, context.temp_allocator)
        if perr != nil do continue
        if strings.contains(string(product), DISCOVERY_MATCH) {
            append(&found, strings.clone(link, allocator))
        }
    }
    return found
}
