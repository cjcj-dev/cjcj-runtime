// JavaScript host layer for wasm32-js. Every declaration is inert on the WASI targets.
// wasi-libc and the standard library reach the host through __wasi_* functions. These
// definitions map them to the "cj" imports in asm/wasm_js_host.cj, before -lc is searched.
// Host calls return a negative errno. __wasi_* functions return a positive one.
package rt_wasm

@When[os == "JS"]
@FastNative
foreign func cjw_js_write(fd: UInt32, ptr: UInt32, len: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_read(fd: UInt32, ptr: UInt32, cap: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_clock_wall_ns(): Int64

@When[os == "JS"]
@FastNative
foreign func cjw_js_clock_mono_ns(): Int64

@When[os == "JS"]
@FastNative
foreign func cjw_js_random_fill(ptr: UInt32, len: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_sleep_ms(ms: Int64): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_args_count(): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_args_len(index: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_args_read(index: UInt32, ptr: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_env_count(): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_env_len(index: UInt32): Int32

@When[os == "JS"]
@FastNative
foreign func cjw_js_env_read(index: UInt32, ptr: UInt32): Int32

@When[os == "JS"]
const JS_SUCCESS: UInt32 = 0u32
@When[os == "JS"]
const JS_EBADF: UInt32 = 8u32
@When[os == "JS"]
const JS_EINVAL: UInt32 = 28u32

// Round up so that a short sleep never becomes a zero-length one.
@When[os == "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jsSleepNs(ns: UInt64): Int32 {
    if (ns == 0u64) { return 0i32 }
    return unsafe { cjw_js_sleep_ms(Int64((ns - 1u64) / 1000000u64 + 1u64)) }
}

@When[os == "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jsTransfer(fd: UInt32, iovs: UInt32, count: UInt32, result: UInt32, reading: Bool): UInt32 {
    var total = 0u32
    var i = 0u32
    wasmWriteU32(result, 0u32)
    while (i < count) {
        var ptr = wasmReadU32(iovs + i * 8u32)
        var left = wasmReadU32(iovs + i * 8u32 + 4u32)
        while (left != 0u32) {
            let n = if (reading) { unsafe { cjw_js_read(fd, ptr, left) } } else { unsafe { cjw_js_write(fd, ptr, left) } }
            // A later failure must not hide bytes that were already transferred.
            if (n < 0i32 && total == 0u32) { return UInt32(0i32 - n) }
            if (n <= 0i32) { return JS_SUCCESS }
            total += UInt32(n)
            wasmWriteU32(result, total)
            // A short read is complete. Asking again could block an interactive stdin.
            if (reading && UInt32(n) < left) { return JS_SUCCESS }
            ptr += UInt32(n)
            left -= UInt32(n)
        }
        i += 1u32
    }
    return JS_SUCCESS
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_fd_write(fd: UInt32, iovs: UInt32, count: UInt32, result: UInt32): UInt32 {
    if (fd != 1u32 && fd != 2u32) { return JS_EBADF }
    return jsTransfer(fd, iovs, count, result, false)
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_fd_read(fd: UInt32, iovs: UInt32, count: UInt32, result: UInt32): UInt32 {
    if (fd != 0u32) { return JS_EBADF }
    return jsTransfer(fd, iovs, count, result, true)
}

// __wasi_fdstat_t: a character device without seek rights, which isatty() accepts.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_fd_fdstat_get(fd: UInt32, stat: UInt32): UInt32 {
    if (fd > 2u32) { return JS_EBADF }
    wasmWriteI64(stat, 0i64)
    wasmWriteU8(stat, 2u8)
    // FD_READ is bit 1 and FD_WRITE is bit 6.
    wasmWriteI64(stat + 8u32, if (fd == 0u32) { 2i64 } else { 64i64 })
    wasmWriteI64(stat + 16u32, 0i64)
    return JS_SUCCESS
}

// __wasi_filestat_t: 64 bytes with the file type at offset 16.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_fd_filestat_get(fd: UInt32, stat: UInt32): UInt32 {
    if (fd > 2u32) { return JS_EBADF }
    var offset = 0u32
    while (offset < 64u32) {
        wasmWriteI64(stat + offset, 0i64)
        offset += 8u32
    }
    wasmWriteU8(stat + 16u32, 2u8)
    return JS_SUCCESS
}

// The host has no CPU clocks. Process and thread time use the monotonic clock.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_clock_time_get(clock: UInt32, _: UInt64, result: UInt32): UInt32 {
    if (clock > 3u32) { return JS_EINVAL }
    let now = if (clock == 0u32) { unsafe { cjw_js_clock_wall_ns() } } else { unsafe { cjw_js_clock_mono_ns() } }
    wasmWriteI64(result, now)
    return JS_SUCCESS
}

// Date.now() counts milliseconds. Browsers may coarsen performance.now() to 100 us.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_clock_res_get(clock: UInt32, result: UInt32): UInt32 {
    if (clock > 3u32) { return JS_EINVAL }
    wasmWriteI64(result, if (clock == 0u32) { 1000000i64 } else { 100000i64 })
    return JS_SUCCESS
}

// crypto.getRandomValues() rejects requests above 65536 bytes.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_random_get(buf: UInt32, len: UInt32): UInt32 {
    var ptr = buf
    var left = len
    while (left != 0u32) {
        let n = if (left > 65536u32) { 65536u32 } else { left }
        let rc = unsafe { cjw_js_random_fill(ptr, n) }
        if (rc < 0i32) { return UInt32(0i32 - rc) }
        ptr += n
        left -= n
    }
    return JS_SUCCESS
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_args_sizes_get(countOut: UInt32, sizeOut: UInt32): UInt32 {
    let count = unsafe { cjw_js_args_count() }
    if (count < 0i32) { return UInt32(0i32 - count) }
    var size = 0u32
    var i = 0u32
    while (i < UInt32(count)) {
        let len = unsafe { cjw_js_args_len(i) }
        if (len < 0i32) { return UInt32(0i32 - len) }
        size += UInt32(len) + 1u32
        i += 1u32
    }
    wasmWriteU32(countOut, UInt32(count))
    wasmWriteU32(sizeOut, size)
    return JS_SUCCESS
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_args_get(pointers: UInt32, buf: UInt32): UInt32 {
    let count = unsafe { cjw_js_args_count() }
    if (count < 0i32) { return UInt32(0i32 - count) }
    var ptr = buf
    var i = 0u32
    while (i < UInt32(count)) {
        let len = unsafe { cjw_js_args_read(i, ptr) }
        if (len < 0i32) { return UInt32(0i32 - len) }
        wasmWriteU32(pointers + i * 4u32, ptr)
        wasmWriteU8(ptr + UInt32(len), 0u8)
        ptr += UInt32(len) + 1u32
        i += 1u32
    }
    return JS_SUCCESS
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_environ_sizes_get(countOut: UInt32, sizeOut: UInt32): UInt32 {
    let count = unsafe { cjw_js_env_count() }
    if (count < 0i32) { return UInt32(0i32 - count) }
    var size = 0u32
    var i = 0u32
    while (i < UInt32(count)) {
        let len = unsafe { cjw_js_env_len(i) }
        if (len < 0i32) { return UInt32(0i32 - len) }
        size += UInt32(len) + 1u32
        i += 1u32
    }
    wasmWriteU32(countOut, UInt32(count))
    wasmWriteU32(sizeOut, size)
    return JS_SUCCESS
}

@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_environ_get(pointers: UInt32, buf: UInt32): UInt32 {
    let count = unsafe { cjw_js_env_count() }
    if (count < 0i32) { return UInt32(0i32 - count) }
    var ptr = buf
    var i = 0u32
    while (i < UInt32(count)) {
        let len = unsafe { cjw_js_env_read(i, ptr) }
        if (len < 0i32) { return UInt32(0i32 - len) }
        wasmWriteU32(pointers + i * 4u32, ptr)
        wasmWriteU8(ptr + UInt32(len), 0u8)
        ptr += UInt32(len) + 1u32
        i += 1u32
    }
    return JS_SUCCESS
}

// Remaining time of a clock subscription at the given clock samples. Bit 0 of the flags marks an absolute deadline.
@When[os == "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jsPollDelay(sub: UInt32, wall: UInt64, mono: UInt64): UInt64 {
    let timeout = UInt64(wasmReadI64(sub + 24u32))
    if ((wasmReadU16(sub + 40u32) & 1u16) == 0u16) { return timeout }
    let now = if (wasmReadU32(sub + 16u32) == 0u32) { wall } else { mono }
    return if (timeout > now) { timeout - now } else { 0u64 }
}

// __wasi_subscription_t is 48 bytes and __wasi_event_t is 32 bytes. Standard streams are
// always ready, so only a set made entirely of clocks sleeps.
@When[os == "JS"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __wasi_poll_oneoff(subs: UInt32, events: UInt32, count: UInt32, result: UInt32): UInt32 {
    if (count == 0u32) { return JS_EINVAL }
    // Both passes must see the same time. If the wall clock stepped back between two
    // reads, no subscription would match the delay and the call would report no event.
    let wall = UInt64(unsafe { cjw_js_clock_wall_ns() })
    let mono = UInt64(unsafe { cjw_js_clock_mono_ns() })
    var delay = 0xFFFFFFFFFFFFFFFFu64
    var i = 0u32
    while (i < count) {
        let sub = subs + i * 48u32
        let remaining = if (wasmReadU8(sub + 8u32) == 0u8) { jsPollDelay(sub, wall, mono) } else { 0u64 }
        if (remaining < delay) { delay = remaining }
        i += 1u32
    }
    // Select before sleeping: an absolute deadline would read as expired afterwards.
    var ready = 0u32
    i = 0u32
    while (i < count) {
        let sub = subs + i * 48u32
        let tag = wasmReadU8(sub + 8u32)
        if (tag != 0u8 || jsPollDelay(sub, wall, mono) <= delay) {
            let event = events + ready * 32u32
            let userdata = wasmReadI64(sub)
            let fd = wasmReadU32(sub + 16u32)
            wasmWriteI64(event, userdata)
            wasmWriteI64(event + 8u32, 0i64)
            wasmWriteI64(event + 16u32, 0i64)
            wasmWriteI64(event + 24u32, 0i64)
            wasmWriteU8(event + 10u32, tag)
            if (tag != 0u8) {
                if (fd > 2u32) { wasmWriteU16(event + 8u32, 8u16) } else { wasmWriteI64(event + 16u32, 1i64) }
            }
            ready += 1u32
        }
        i += 1u32
    }
    let rc = jsSleepNs(delay)
    if (rc < 0i32) { return UInt32(0i32 - rc) }
    wasmWriteU32(result, ready)
    return JS_SUCCESS
}
