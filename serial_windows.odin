#+build windows
package usb2canfd

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sys/windows"

foreign import setupapi "system:setupapi.lib"

@(private)
DEVPROPKEY :: struct {
    fmtid: windows.GUID,
    pid:   windows.DWORD,
}

@(private)
DEVPROP_TYPE_STRING :: 0x12

// Bus-reported description of a USB device: the product string from its descriptor, "USB2CANV2 ComPort" on the adapters.
@(private)
DEVPKEY_Device_BusReportedDeviceDesc :: DEVPROPKEY{{0x540b947e, 0x8b40, 0x45bc, {0xa8, 0xa2, 0x6a, 0x0b, 0x89, 0x4c, 0xbd, 0xa2}}, 4}

@(private, default_calling_convention = "system")
foreign setupapi {
    SetupDiGetDevicePropertyW :: proc(DeviceInfoSet: windows.HDEVINFO, DeviceInfoData: windows.PSP_DEVINFO_DATA, PropertyKey: ^DEVPROPKEY, PropertyType: ^u32, PropertyBuffer: [^]u8, PropertyBufferSize: windows.DWORD, RequiredSize: windows.PDWORD, Flags: windows.DWORD) -> windows.BOOL ---
    SetupDiGetDeviceInstanceIdW :: proc(DeviceInfoSet: windows.HDEVINFO, DeviceInfoData: windows.PSP_DEVINFO_DATA, DeviceInstanceId: [^]u16, DeviceInstanceIdSize: windows.DWORD, RequiredSize: windows.PDWORD) -> windows.BOOL ---
}

// Reads and writes are overlapped, so a read waiting for data doesn't hold up a write on the same handle.
_Handle :: struct {
    file:     windows.HANDLE,
    read_ev:  windows.HANDLE, // signalled when a wait for received bytes completes
    write_ev: windows.HANDLE, // signalled when an overlapped write completes
    stop_ev:  windows.HANDLE, // signalled by `_serial_wake`, to end a wait for received bytes
}

// How long a write may take before it's cancelled and reported as a timeout.
@(private)
WRITE_WAIT_MS :: 1000

_serial_open :: proc(port: string) -> (_Handle, Error) {
    name := strings.concatenate({`\\.\`, port}, context.temp_allocator)
    wname := windows.utf8_to_wstring(name, context.temp_allocator)
    file := windows.CreateFileW(
        wname,
        windows.GENERIC_READ | windows.GENERIC_WRITE,
        0,
        nil,
        windows.OPEN_EXISTING,
        windows.FILE_FLAG_OVERLAPPED,
        nil,
    )
    if file == windows.INVALID_HANDLE_VALUE do return {}, .Open_Failed

    dcb := windows.DCB{DCBlength = size_of(windows.DCB)}
    if !windows.GetCommState(file, &dcb) {
        windows.CloseHandle(file)
        return {}, .Configure_Failed
    }
    // The adapter already reports 9600 8N1, and SetCommState costs about 13 ms on the VM, so it's only called when
    // the settings differ.
    if dcb.BaudRate != 9600 || dcb.ByteSize != 8 || dcb.Parity != .None || dcb.StopBits != .One {
        dcb.BaudRate = 9600
        dcb.ByteSize = 8
        dcb.Parity = .None
        dcb.StopBits = .One
        if !windows.SetCommState(file, &dcb) {
            windows.CloseHandle(file)
            return {}, .Configure_Failed
        }
    }

    // Zero timeouts. The reader only reads bytes that are already waiting, so each read completes at once.
    timeouts := windows.COMMTIMEOUTS{}
    if !windows.SetCommTimeouts(file, &timeouts) {
        windows.CloseHandle(file)
        return {}, .Configure_Failed
    }
    // WaitCommEvent reports the arrival of a received byte.
    if !windows.SetCommMask(file, windows.EV_RXCHAR) {
        windows.CloseHandle(file)
        return {}, .Configure_Failed
    }
    windows.PurgeComm(file, windows.PURGE_RXCLEAR | windows.PURGE_TXCLEAR)

    h := _Handle {
        file     = file,
        read_ev  = windows.CreateEventW(nil, true, false, nil),
        write_ev = windows.CreateEventW(nil, true, false, nil),
        stop_ev  = windows.CreateEventW(nil, true, false, nil),
    }
    if h.read_ev == nil || h.write_ev == nil || h.stop_ev == nil {
        _serial_close(h)
        return {}, .Open_Failed
    }
    return h, .None
}

_serial_close :: proc(h: _Handle) {
    if h.stop_ev != nil do windows.CloseHandle(h.stop_ev)
    if h.write_ev != nil do windows.CloseHandle(h.write_ev)
    if h.read_ev != nil do windows.CloseHandle(h.read_ev)
    windows.CloseHandle(h.file)
}

// Makes a `_serial_read` that's waiting for data return at once.
_serial_wake :: proc(h: _Handle) {
    windows.SetEvent(h.stop_ev)
}

// Blocks until the port has data or `_serial_wake` is called. Returns 0 bytes when woken without data.
_serial_read :: proc(h: _Handle, buf: []u8) -> (int, Error) {
    count := waiting_bytes(h)
    if count == 0 {
        arrived, err := wait_for_byte(h)
        if err != .None || !arrived do return 0, err
        count = waiting_bytes(h)
        if count == 0 do return 0, .None
    }
    return read_bytes(h, buf[:min(count, len(buf))])
}

_serial_write :: proc(h: _Handle, data: []u8) -> Error {
    off := 0
    for off < len(data) {
        ov := windows.OVERLAPPED{hEvent = h.write_ev}
        windows.ResetEvent(h.write_ev)
        n: windows.DWORD
        chunk := data[off:]
        if !windows.WriteFile(h.file, rawptr(raw_data(chunk)), windows.DWORD(len(chunk)), &n, &ov) {
            if windows.GetLastError() != windows.ERROR_IO_PENDING do return .Write_Failed
            if windows.WaitForSingleObject(h.write_ev, WRITE_WAIT_MS) == windows.WAIT_TIMEOUT {
                windows.CancelIoEx(h.file, &ov)
                windows.GetOverlappedResult(h.file, &ov, &n, true)
                return .Write_Failed
            }
            if !windows.GetOverlappedResult(h.file, &ov, &n, false) do return .Write_Failed
        }
        off += int(n)
    }
    return .None
}

// Bytes already in the receive buffer.
waiting_bytes :: proc(h: _Handle) -> int {
    errors: windows.Com_Error
    stat: windows.COMSTAT
    if !windows.ClearCommError(h.file, &errors, &stat) do return 0
    return int(stat.cbInQue)
}

// Waits for a received byte, or for `_serial_wake`. Returns false if woken without one.
wait_for_byte :: proc(h: _Handle) -> (arrived: bool, err: Error) {
    mask: windows.DWORD
    ov := windows.OVERLAPPED{hEvent = h.read_ev}
    windows.ResetEvent(h.read_ev)
    if windows.WaitCommEvent(h.file, &mask, &ov) do return true, .None
    if windows.GetLastError() != windows.ERROR_IO_PENDING do return false, .Read_Failed

    events := [2]windows.HANDLE{h.read_ev, h.stop_ev}
    n: windows.DWORD
    if windows.WaitForMultipleObjects(2, &events[0], false, windows.INFINITE) == windows.WAIT_OBJECT_0 + 1 {
        // Woken for shutdown. Cancel the wait, and let the cancel finish before `ov` goes out of scope.
        windows.CancelIoEx(h.file, &ov)
        windows.GetOverlappedResult(h.file, &ov, &n, true)
        return false, .None
    }
    if !windows.GetOverlappedResult(h.file, &ov, &n, false) do return false, .Read_Failed
    return true, .None
}

// The COM ports of the adapters, sorted by instance ID, so by serial number. A port is kept when the device's bus-reported
// description contains DISCOVERY_MATCH. Only the returned port strings and the returned array use `allocator`; the
// SetupAPI buffers and the instance IDs use the temporary allocator and are freed on return.
@(private)
_find_adapter_ports :: proc(allocator: runtime.Allocator) -> [dynamic]string {
    ports := make([dynamic]string, allocator)
    devices := windows.SetupDiGetClassDevsW(nil, windows.utf8_to_wstring("USB", context.temp_allocator), nil, windows.DIGCF_PRESENT | windows.DIGCF_ALLCLASSES)
    if windows.HANDLE(devices) == windows.INVALID_HANDLE_VALUE do return ports
    defer windows.SetupDiDestroyDeviceInfoList(devices)

    Adapter :: struct {
        instance: string,
        port:     string,
    }
    found := make([dynamic]Adapter, context.temp_allocator)
    info: windows.SP_DEVINFO_DATA
    info.cbSize = size_of(windows.SP_DEVINFO_DATA)
    for i := windows.DWORD(0); ; i += 1 {
        if !windows.SetupDiEnumDeviceInfo(devices, i, &info) do break
        product := device_string_property(devices, &info, DEVPKEY_Device_BusReportedDeviceDesc)
        if !strings.contains(product, DISCOVERY_MATCH) do continue
        port := com_port(devices, &info)
        if port == "" do continue
        append(&found, Adapter{instance = instance_id(devices, &info), port = port})
    }
    slice.sort_by(found[:], proc(a, b: Adapter) -> bool { return a.instance < b.instance })

    for a in found do append(&ports, strings.clone(a.port, allocator))
    return ports
}

@(private)
device_string_property :: proc(devices: windows.HDEVINFO, info: windows.PSP_DEVINFO_DATA, key: DEVPROPKEY) -> string {
    key := key
    buf: [512]u8
    prop_type: u32
    required: windows.DWORD
    if !SetupDiGetDevicePropertyW(devices, info, &key, &prop_type, &buf[0], size_of(buf), &required, 0) do return ""
    if prop_type != DEVPROP_TYPE_STRING do return ""
    return utf16_bytes_to_string(buf[:required])
}

// The COM port named in the friendly name, such as "USB Serial Device (COM4)".
@(private)
com_port :: proc(devices: windows.HDEVINFO, info: windows.PSP_DEVINFO_DATA) -> string {
    buf: [512]u8
    reg_type: windows.DWORD
    required: windows.DWORD
    if !windows.SetupDiGetDeviceRegistryPropertyW(devices, info, windows.SPDRP_FRIENDLYNAME, &reg_type, windows.PBYTE(&buf[0]), size_of(buf), &required) do return ""
    name := utf16_bytes_to_string(buf[:required])
    open := strings.last_index_byte(name, '(')
    close := strings.last_index_byte(name, ')')
    if open < 0 || close < open do return ""
    return name[open + 1:close]
}

@(private)
instance_id :: proc(devices: windows.HDEVINFO, info: windows.PSP_DEVINFO_DATA) -> string {
    buf: [512]u16
    required: windows.DWORD
    if !SetupDiGetDeviceInstanceIdW(devices, info, &buf[0], len(buf), &required) do return ""
    return windows.utf16_to_utf8(buf[:required], context.temp_allocator) or_else ""
}

// Converts a UTF-16 string, given as bytes including its terminator, to UTF-8.
@(private)
utf16_bytes_to_string :: proc(bytes: []u8) -> string {
    wide := ([^]u16)(raw_data(bytes))[:len(bytes) / 2]
    end := len(wide)
    for c, i in wide do if c == 0 {
        end = i
        break
    }
    return windows.utf16_to_utf8(wide[:end], context.temp_allocator) or_else ""
}

// Reads bytes that are already waiting. Completes at once, because the buffer holds at least `buf` bytes.
read_bytes :: proc(h: _Handle, buf: []u8) -> (int, Error) {
    ov := windows.OVERLAPPED{hEvent = h.read_ev}
    windows.ResetEvent(h.read_ev)
    n: windows.DWORD
    if !windows.ReadFile(h.file, rawptr(raw_data(buf)), windows.DWORD(len(buf)), &n, &ov) {
        if windows.GetLastError() != windows.ERROR_IO_PENDING do return 0, .Read_Failed
        if !windows.GetOverlappedResult(h.file, &ov, &n, true) do return 0, .Read_Failed
    }
    return int(n), .None
}
