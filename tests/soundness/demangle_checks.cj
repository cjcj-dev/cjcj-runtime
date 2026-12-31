package rt_eh

import rt_mem.{rawReadU64, rawWriteU64, rawMemZero}

var w32Scratch = VArray<UInt64, $1024>(repeat: 0u64)

// Parses the first `len` bytes of the NUL-padded little-endian text as a compressed path.
// Returns the end of the parsed prefix, or `DM_NPOS` if a recorded span leaves the text.
func w32ParsePath(a: UInt64, b: UInt64, c: UInt64, len: UInt64): UInt64 {
    let cx = UInt64(unsafe { CPointer<UInt64>(inout w32Scratch).toUIntNative() })
    rawMemZero(cx, DM_HDR_BYTES)
    hs(cx, DM_CAP, 8192u64)
    hs(cx, DM_USED, DM_HDR_BYTES)
    hs(cx, DM_VALID, 1u64)
    let off = dmAlloc(cx, 24u64)
    rawWriteU64(cx + off, a)
    rawWriteU64(cx + off + 8u64, b)
    rawWriteU64(cx + off + 16u64, c)
    let end = dcParsePath(cx, dmStr(off, len))
    var i = 0u64
    while (i < hg(cx, DM_TN)) {
        let start = rawReadU64(dcTreeAddr(cx, i))
        let size = rawReadU64(dcTreeAddr(cx, i) + 8u64)
        if (start > len || size > len - start) { return DM_NPOS }
        i += 1u64
    }
    return end
}

// Whether the last `w32ParsePath` recorded the span `(start, size)`.
func w32HasSpan(start: UInt64, size: UInt64): Bool {
    let cx = UInt64(unsafe { CPointer<UInt64>(inout w32Scratch).toUIntNative() })
    var i = 0u64
    while (i < hg(cx, DM_TN)) {
        if (rawReadU64(dcTreeAddr(cx, i)) == start && rawReadU64(dcTreeAddr(cx, i) + 8u64) == size) { return true }
        i += 1u64
    }
    return false
}

// Regression test for Wave 32 F5: after a `K<num>_` suffix the file-number scan must start
// past the 'U', not inside the suffix, and a failed scan must not record a wrapped span.
@C
func wave32DemangleFileNumberAfterCount(): Int32 {
    // 13-character file id without a suffix.
    if (w32ParsePath(0x636261556f6f6633u64, 0x6b6a696867666564u64, 0x0000000000006d6cu64, 18u64) != 18u64) { return 1i32 }
    if (!w32HasSpan(4u64, 14u64)) { return 2i32 }
    // The same id after "K0_".
    if (w32ParsePath(0x555f304b6f6f6633u64, 0x6867666564636261u64, 0x0000006d6c6b6a69u64, 21u64) != 21u64) { return 3i32 }
    if (!w32HasSpan(7u64, 14u64)) { return 4i32 }
    // '$'-terminated id.
    if (w32ParsePath(0x555f304b6f6f6633u64, 0x0000000000246261u64, 0x0000000000000000u64, 11u64) != 11u64) { return 5i32 }
    if (!w32HasSpan(7u64, 4u64)) { return 6i32 }
    // No file id: the path ends after the name.
    if (w32ParsePath(0x555f304b6f6f6633u64, 0x0000000000000000u64, 0x0000000000000000u64, 8u64) != 4u64) { return 7i32 }
    if (w32ParsePath(0x006261556f6f6633u64, 0x0000000000000000u64, 0x0000000000000000u64, 7u64) != 4u64) { return 8i32 }
    return 0i32
}
