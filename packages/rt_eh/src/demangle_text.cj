// Layer 3c (`rt_eh`) — text primitives for the Cangjie symbol demangler.
//
// C++ anchors: `Base/CString.cpp` (the `CString` operations `Demangler.cpp` relies on) and
// `Demangler/Utils.h` (`MANGLE_STDPKG_MAP`, `OperatorKind`).
//
// Everything lives in one caller-owned scratch buffer (`cx`). A string is a packed `UInt64`
// (`offset << 32 | length`, offset relative to `cx`), so substrings are free and nothing touches the
// managed heap. When the buffer is too small `DM_OVF` is set and the caller retries with a larger one.
// String constants are emitted as integer immediates, so no data relocation is needed.

package rt_eh

import rt_mem.{rawReadU8, rawWriteU8, rawReadU64, rawWriteU64, rawMemCopy}

const DM_CAP: UInt64 = 0u64
const DM_USED: UInt64 = 8u64
const DM_OVF: UInt64 = 16u64
const DM_VALID: UInt64 = 24u64
const DM_CI: UInt64 = 32u64
const DM_MN: UInt64 = 40u64
const DM_DUMP: UInt64 = 48u64
const DM_SIMPLIFY: UInt64 = 56u64
// Decompression state (`DeCompression<T>` members).
const DM_REC: UInt64 = 64u64
const DM_TN: UInt64 = 72u64
const DM_TB: UInt64 = 80u64
const DM_TC: UInt64 = 88u64
const DM_DCI: UInt64 = 96u64
const DM_DEC: UInt64 = 104u64
const DM_OUTIDX: UInt64 = 112u64
// Fallback `DemangleInfo` record handed out once the scratch buffer is exhausted.
const DM_SPARE_DI: UInt64 = 192u64
const DM_HDR_BYTES: UInt64 = 512u64

const DM_NPOS: UInt64 = 0xFFFFFFFFFFFFFFFFu64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func hg(cx: UInt64, field: UInt64): UInt64 {
    return rawReadU64(cx + field)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func hs(cx: UInt64, field: UInt64, v: UInt64): Unit {
    rawWriteU64(cx + field, v)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmLen(s: UInt64): UInt64 {
    return s & 0xFFFFFFFFu64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmStr(off: UInt64, len: UInt64): UInt64 {
    return (off << 32u64) | len
}

// Returns an 8-byte aligned offset, or 0 when the scratch buffer is exhausted.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmAlloc(cx: UInt64, bytes: UInt64): UInt64 {
    let used = hg(cx, DM_USED)
    let need = (bytes + 7u64) & (!7u64)
    if (need > hg(cx, DM_CAP) - used) {
        hs(cx, DM_OVF, 1u64)
        return 0u64
    }
    hs(cx, DM_USED, used + need)
    return used
}

// Allocates one 8-byte by-reference cell and returns its address.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmCell(cx: UInt64, v: UInt64): UInt64 {
    let off = dmAlloc(cx, 8u64)
    let addr = if (off == 0u64) { cx + DM_SPARE_DI } else { cx + off }
    rawWriteU64(addr, v)
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmAt(cx: UInt64, s: UInt64, i: UInt64): UInt8 {
    if (i >= dmLen(s)) {
        return 0u8
    }
    return rawReadU8(cx + (s >> 32u64) + i)
}

// `CString::SubStr(index, len)`: empty when the range is out of bounds.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmSub(s: UInt64, index: UInt64, len: UInt64): UInt64 {
    let total = dmLen(s)
    if (index > total || len > total - index) {
        return 0u64
    }
    return dmStr((s >> 32u64) + index, len)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmFrom(s: UInt64, index: UInt64): UInt64 {
    if (index >= dmLen(s)) {
        return 0u64
    }
    return dmSub(s, index, dmLen(s) - index)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmCat(cx: UInt64, a: UInt64, b: UInt64): UInt64 {
    let la = dmLen(a)
    let lb = dmLen(b)
    if (lb == 0u64) {
        return a
    }
    if (la == 0u64) {
        return b
    }
    let off = dmAlloc(cx, la + lb)
    if (off == 0u64) {
        return 0u64
    }
    rawMemCopy(cx + off, cx + (a >> 32u64), la)
    rawMemCopy(cx + off + la, cx + (b >> 32u64), lb)
    return dmStr(off, la + lb)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmCat3(cx: UInt64, a: UInt64, b: UInt64, c: UInt64): UInt64 {
    return dmCat(cx, dmCat(cx, a, b), c)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmEq(cx: UInt64, a: UInt64, b: UInt64): Bool {
    let n = dmLen(a)
    if (n != dmLen(b)) {
        return false
    }
    var i = 0u64
    while (i < n) {
        if (dmAt(cx, a, i) != dmAt(cx, b, i)) {
            return false
        }
        i = i + 1u64
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmFindCh(cx: UInt64, s: UInt64, ch: UInt8, begin: UInt64): UInt64 {
    var i = begin
    while (i < dmLen(s)) {
        if (dmAt(cx, s, i) == ch) {
            return i
        }
        i = i + 1u64
    }
    return DM_NPOS
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmFind(cx: UInt64, s: UInt64, pat: UInt64): UInt64 {
    let n = dmLen(pat)
    var i = 0u64
    while (i + n <= dmLen(s)) {
        if (dmEq(cx, dmSub(s, i, n), pat)) {
            return i
        }
        i = i + 1u64
    }
    return DM_NPOS
}

// False for an empty `pat`: literals are empty once the scratch buffer is exhausted, and callers loop
// while a suffix matches.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmEnds(cx: UInt64, s: UInt64, pat: UInt64): Bool {
    let n = dmLen(s)
    let p = dmLen(pat)
    return p != 0u64 && n >= p && dmEq(cx, dmSub(s, n - p, p), pat)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmLit8(cx: UInt64, a: UInt64, len: UInt64): UInt64 {
    let off = dmAlloc(cx, 8u64)
    if (off == 0u64) {
        return 0u64
    }
    rawWriteU64(cx + off, a)
    return dmStr(off, len)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmLit16(cx: UInt64, a: UInt64, b: UInt64, len: UInt64): UInt64 {
    let off = dmAlloc(cx, 16u64)
    if (off == 0u64) {
        return 0u64
    }
    rawWriteU64(cx + off, a)
    rawWriteU64(cx + off + 8u64, b)
    return dmStr(off, len)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmLit32(cx: UInt64, a: UInt64, b: UInt64, c: UInt64, d: UInt64, len: UInt64): UInt64 {
    let off = dmAlloc(cx, 32u64)
    if (off == 0u64) {
        return 0u64
    }
    rawWriteU64(cx + off, a)
    rawWriteU64(cx + off + 8u64, b)
    rawWriteU64(cx + off + 16u64, c)
    rawWriteU64(cx + off + 24u64, d)
    return dmStr(off, len)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmIsDigit(ch: UInt8): Bool {
    return ch >= 48u8 && ch <= 57u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmIsLower(ch: UInt8): Bool {
    return ch >= 97u8 && ch <= 122u8
}

// Value of a base-62 digit, or 62 when `ch` is not one.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmBase62(ch: UInt8): UInt64 {
    if (dmIsDigit(ch)) {
        return UInt64(ch) - 48u64
    }
    if (ch >= 65u8 && ch <= 90u8) {
        return UInt64(ch) - 55u64
    }
    if (dmIsLower(ch)) {
        return UInt64(ch) - 61u64
    }
    return 62u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmUIntToStr(cx: UInt64, value: UInt64): UInt64 {
    let off = dmAlloc(cx, 24u64)
    if (off == 0u64) {
        return 0u64
    }
    var v = value
    var pos = 24u64
    while (true) {
        pos = pos - 1u64
        rawWriteU8(cx + off + pos, UInt8(48u64 + v % 10u64))
        v = v / 10u64
        if (v == 0u64) {
            break
        }
    }
    return dmStr(off + pos, 24u64 - pos)
}

// `(first - 'a') << 5 | (second - 'a')` for two lowercase letters, `DM_NPOS` otherwise.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmPairKey(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    let a = dmAt(cx, s, idx)
    let b = dmAt(cx, s, idx + 1u64)
    if (!dmIsLower(a) || !dmIsLower(b)) {
        return DM_NPOS
    }
    return ((UInt64(a) - 97u64) << 5u64) + UInt64(b) - 97u64
}

// `GetOperatorNameMap`: empty when the pair at `idx` does not encode an operator.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmOperator(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    return match (dmPairKey(cx, s, idx)) {
        case 279u64 => dmLit8(cx, 0x5d5bu64, 2u64) /* "[]" */
        case 435u64 => dmLit8(cx, 0x21u64, 1u64) /* "!" */
        case 422u64 => dmLit8(cx, 0x2du64, 1u64) /* "-" */
        case 502u64 => dmLit8(cx, 0x2a2au64, 2u64) /* "**" */
        case 395u64 => dmLit8(cx, 0x2au64, 1u64) /* "*" */
        case 117u64 => dmLit8(cx, 0x2fu64, 1u64) /* "/" */
        case 556u64 => dmLit8(cx, 0x25u64, 1u64) /* "%" */
        case 491u64 => dmLit8(cx, 0x2bu64, 1u64) /* "+" */
        case 370u64 => dmLit8(cx, 0x3c3cu64, 2u64) /* "<<" */
        case 562u64 => dmLit8(cx, 0x3e3eu64, 2u64) /* ">>" */
        case 371u64 => dmLit8(cx, 0x3cu64, 1u64) /* "<" */
        case 211u64 => dmLit8(cx, 0x3eu64, 1u64) /* ">" */
        case 356u64 => dmLit8(cx, 0x3d3cu64, 2u64) /* "<=" */
        case 196u64 => dmLit8(cx, 0x3d3eu64, 2u64) /* ">=" */
        case 144u64 => dmLit8(cx, 0x3d3du64, 2u64) /* "==" */
        case 420u64 => dmLit8(cx, 0x3d21u64, 2u64) /* "!=" */
        case 13u64 => dmLit8(cx, 0x26u64, 1u64) /* "&" */
        case 142u64 => dmLit8(cx, 0x5eu64, 1u64) /* "^" */
        case 465u64 => dmLit8(cx, 0x7cu64, 1u64) /* "|" */
        case 75u64 => dmLit8(cx, 0x2928u64, 2u64) /* "()" */
        case _ => 0u64
    }
}

// `MANGLE_STDPKG_MAP`: empty when the pair at `idx` is not a compressed std package name.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmStdPkg(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    return match (dmPairKey(cx, s, idx)) {
        case 0u64 => dmLit8(cx, 0x64612e647473u64, 6u64) /* "std.ad" */
        case 1u64 => dmLit8(cx, 0x636e79732e647473u64, 8u64) /* "std.sync" */
        case 2u64 => dmLit16(cx, 0x6c6c6f632e647473u64, 0x6e6f69746365u64, 14u64) /* "std.collection" */
        case 3u64 => dmLit16(cx, 0x697265642e647473u64, 0x676e6976u64, 12u64) /* "std.deriving" */
        case 4u64 => dmLit16(cx, 0x617461642e647473u64, 0x65736162u64, 12u64) /* "std.database" */
        case 5u64 => dmLit8(cx, 0x74656e2e647473u64, 7u64) /* "std.net" */
        case 6u64 => dmLit16(cx, 0x726968632e647473u64, 0x6461u64, 10u64) /* "std.chirad" */
        case 7u64 => dmLit8(cx, 0x6f692e647473u64, 6u64) /* "std.io" */
        case 8u64 => dmLit16(cx, 0x766e6f632e647473u64, 0x747265u64, 11u64) /* "std.convert" */
        case 9u64 => dmLit8(cx, 0x6966662e647473u64, 7u64) /* "std.ffi" */
        case 10u64 => dmLit16(cx, 0x6f6772612e647473u64, 0x7470u64, 10u64) /* "std.argopt" */
        case 11u64 => dmLit16(cx, 0x656a626f2e647473u64, 0x6c6f6f707463u64, 14u64) /* "std.objectpool" */
        case 12u64 => dmLit16(cx, 0x6c6665722e647473u64, 0x746365u64, 11u64) /* "std.reflect" */
        case 13u64 => dmLit8(cx, 0x73662e647473u64, 6u64) /* "std.fs" */
        case 14u64 => dmLit16(cx, 0x746e75722e647473u64, 0x656d69u64, 11u64) /* "std.runtime" */
        case 15u64 => dmLit16(cx, 0x7265766f2e647473u64, 0x776f6c66u64, 12u64) /* "std.overflow" */
        case 16u64 => dmLit16(cx, 0x74696e752e647473u64, 0x74736574u64, 12u64) /* "std.unittest" */
        case 17u64 => dmLit16(cx, 0x616e69622e647473u64, 0x7972u64, 10u64) /* "std.binary" */
        case 18u64 => dmLit16(cx, 0x63696e752e647473u64, 0x65646fu64, 11u64) /* "std.unicode" */
        case 19u64 => dmLit8(cx, 0x65726f632e647473u64, 8u64) /* "std.core" */
        case 20u64 => dmLit16(cx, 0x736e6f632e647473u64, 0x656c6fu64, 11u64) /* "std.console" */
        case 21u64 => dmLit16(cx, 0x646e61722e647473u64, 0x6d6fu64, 10u64) /* "std.random" */
        case 22u64 => dmLit8(cx, 0x74726f732e647473u64, 8u64) /* "std.sort" */
        case 23u64 => dmLit8(cx, 0x7473612e647473u64, 7u64) /* "std.ast" */
        case 24u64 => dmLit8(cx, 0x766e652e647473u64, 7u64) /* "std.env" */
        case 32u64 => dmLit16(cx, 0x636f72702e647473u64, 0x737365u64, 11u64) /* "std.process" */
        case 33u64 => dmLit8(cx, 0x656d69742e647473u64, 8u64) /* "std.time" */
        case 34u64 => dmLit16(cx, 0x656765722e647473u64, 0x78u64, 9u64) /* "std.regex" */
        case 35u64 => dmLit16(cx, 0x69736f702e647473u64, 0x78u64, 9u64) /* "std.posix" */
        case 36u64 => dmLit16(cx, 0x707972632e647473u64, 0x6f74u64, 10u64) /* "std.crypto" */
        case 37u64 => dmLit8(cx, 0x6665722e647473u64, 7u64) /* "std.ref" */
        case 38u64 => dmLit8(cx, 0x6874616d2e647473u64, 8u64) /* "std.math" */
        case 39u64 => dmLit32(cx, 0x6c6c6f632e647473u64, 0x632e6e6f69746365u64, 0x6e65727275636e6fu64, 0x74u64, 25u64) /* "std.collection.concurrent" */
        case 40u64 => dmLit32(cx, 0x6c6c6f632e647473u64, 0x632e6e6f69746365u64, 0x6e65727275636e6fu64, 0x65766974616e2e74u64, 32u64) /* "std.collection.concurrent.native" */
        case 41u64 => dmLit32(cx, 0x697265642e647473u64, 0x706d692e676e6976u64, 0x6cu64, 0x0u64, 17u64) /* "std.deriving.impl" */
        case 42u64 => dmLit32(cx, 0x697265642e647473u64, 0x6975622e676e6976u64, 0x736e69746cu64, 0x0u64, 21u64) /* "std.deriving.builtins" */
        case 43u64 => dmLit16(cx, 0x697265642e647473u64, 0x6970612e676e6976u64, 16u64) /* "std.deriving.api" */
        case 44u64 => dmLit32(cx, 0x697265642e647473u64, 0x7365722e676e6976u64, 0x65766c6fu64, 0x0u64, 20u64) /* "std.deriving.resolve" */
        case 45u64 => dmLit16(cx, 0x617461642e647473u64, 0x6c71732e65736162u64, 16u64) /* "std.database.sql" */
        case 46u64 => dmLit16(cx, 0x2e74656e2e647473u64, 0x65766974616eu64, 14u64) /* "std.net.native" */
        case 47u64 => dmLit32(cx, 0x2e74656e2e647473u64, 0x632e65766974616eu64, 0x6d766au64, 0x0u64, 19u64) /* "std.net.native.cjvm" */
        case 48u64 => dmLit32(cx, 0x766e6f632e647473u64, 0x6974616e2e747265u64, 0x6576u64, 0x0u64, 18u64) /* "std.convert.native" */
        case 49u64 => dmLit16(cx, 0x2e6966662e647473u64, 0x6176616au64, 12u64) /* "std.ffi.java" */
        case 50u64 => dmLit32(cx, 0x656a626f2e647473u64, 0x6e2e6c6f6f707463u64, 0x6576697461u64, 0x0u64, 21u64) /* "std.objectpool.native" */
        case 51u64 => dmLit16(cx, 0x6e2e73662e647473u64, 0x6576697461u64, 13u64) /* "std.fs.native" */
        case 52u64 => dmLit32(cx, 0x746e75722e647473u64, 0x6974616e2e656d69u64, 0x6576u64, 0x0u64, 18u64) /* "std.runtime.native" */
        case 53u64 => dmLit32(cx, 0x74696e752e647473u64, 0x636f6d2e74736574u64, 0x6bu64, 0x0u64, 17u64) /* "std.unittest.mock" */
        case 54u64 => dmLit32(cx, 0x74696e752e647473u64, 0x7365742e74736574u64, 0x6f7263616d74u64, 0x0u64, 22u64) /* "std.unittest.testmacro" */
        case 55u64 => dmLit32(cx, 0x74696e752e647473u64, 0x6f72702e74736574u64, 0x747365745f70u64, 0x0u64, 22u64) /* "std.unittest.prop_test" */
        case 56u64 => dmLit32(cx, 0x74696e752e647473u64, 0x6d6f632e74736574u64, 0x6e6f6du64, 0x0u64, 19u64) /* "std.unittest.common" */
        case 64u64 => dmLit32(cx, 0x74696e752e647473u64, 0x74616e2e74736574u64, 0x657669u64, 0x0u64, 19u64) /* "std.unittest.native" */
        case 65u64 => dmLit32(cx, 0x74696e752e647473u64, 0x6669642e74736574u64, 0x66u64, 0x0u64, 17u64) /* "std.unittest.diff" */
        case 66u64 => dmLit32(cx, 0x74696e752e647473u64, 0x636f6d2e74736574u64, 0x616d6b636f6d2e6bu64, 0x6f7263u64, 27u64) /* "std.unittest.mock.mockmacro" */
        case 67u64 => dmLit32(cx, 0x74696e752e647473u64, 0x636f6d2e74736574u64, 0x6e7265746e692e6bu64, 0x6c61u64, 26u64) /* "std.unittest.mock.internal" */
        case 68u64 => dmLit16(cx, 0x65726f632e647473u64, 0x65766974616e2eu64, 15u64) /* "std.core.native" */
        case 69u64 => dmLit32(cx, 0x646e61722e647473u64, 0x766974616e2e6d6fu64, 0x65u64, 0x0u64, 17u64) /* "std.random.native" */
        case 70u64 => dmLit16(cx, 0x2e7473612e647473u64, 0x65766974616eu64, 14u64) /* "std.ast.native" */
        case 71u64 => dmLit16(cx, 0x2e766e652e647473u64, 0x65766974616eu64, 14u64) /* "std.env.native" */
        case 72u64 => dmLit32(cx, 0x636f72702e647473u64, 0x6974616e2e737365u64, 0x6576u64, 0x0u64, 18u64) /* "std.process.native" */
        case 73u64 => dmLit16(cx, 0x656d69742e647473u64, 0x65766974616e2eu64, 15u64) /* "std.time.native" */
        case 74u64 => dmLit16(cx, 0x656765722e647473u64, 0x65766974616e2e78u64, 16u64) /* "std.regex.native" */
        case 75u64 => dmLit16(cx, 0x69736f702e647473u64, 0x65766974616e2e78u64, 16u64) /* "std.posix.native" */
        case 76u64 => dmLit32(cx, 0x707972632e647473u64, 0x73656769642e6f74u64, 0x74u64, 0x0u64, 17u64) /* "std.crypto.digest" */
        case 77u64 => dmLit32(cx, 0x707972632e647473u64, 0x65687069632e6f74u64, 0x72u64, 0x0u64, 17u64) /* "std.crypto.cipher" */
        case 78u64 => dmLit16(cx, 0x6874616d2e647473u64, 0x636972656d756e2eu64, 16u64) /* "std.math.numeric" */
        case 79u64 => dmLit16(cx, 0x6874616d2e647473u64, 0x65766974616e2eu64, 15u64) /* "std.math.native" */
        case 80u64 => dmLit32(cx, 0x6874616d2e647473u64, 0x636972656d756e2eu64, 0x65766974616e2eu64, 0x0u64, 23u64) /* "std.math.numeric.native" */
        case 81u64 => dmLit16(cx, 0x636e6f632e647473u64, 0x746e65727275u64, 14u64) /* "std.concurrent" */
        case 82u64 => dmLit32(cx, 0x65746e692e647473u64, 0x746b72612e706f72u64, 0x73u64, 0x0u64, 17u64) /* "std.interop.arkts" */
        case _ => 0u64
    }
}

// `GetPrimitiveDemangleMap`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmPrimitive(cx: UInt64, ch: UInt8): UInt64 {
    return match (UInt64(ch)) {
        case 117u64 => dmLit8(cx, 0x74696e55u64, 4u64) /* "Unit" */
        case 110u64 => dmLit8(cx, 0x676e6968746f4eu64, 7u64) /* "Nothing" */
        case 98u64 => dmLit8(cx, 0x6c6f6f42u64, 4u64) /* "Bool" */
        case 68u64 => dmLit8(cx, 0x363174616f6c46u64, 7u64) /* "Float16" */
        case 102u64 => dmLit8(cx, 0x323374616f6c46u64, 7u64) /* "Float32" */
        case 100u64 => dmLit8(cx, 0x343674616f6c46u64, 7u64) /* "Float64" */
        case 99u64 => dmLit8(cx, 0x656e7552u64, 4u64) /* "Rune" */
        case 97u64 => dmLit8(cx, 0x38746e49u64, 4u64) /* "Int8" */
        case 115u64 => dmLit8(cx, 0x3631746e49u64, 5u64) /* "Int16" */
        case 105u64 => dmLit8(cx, 0x3233746e49u64, 5u64) /* "Int32" */
        case 108u64 => dmLit8(cx, 0x3436746e49u64, 5u64) /* "Int64" */
        case 104u64 => dmLit8(cx, 0x38746e4955u64, 5u64) /* "UInt8" */
        case 116u64 => dmLit8(cx, 0x3631746e4955u64, 6u64) /* "UInt16" */
        case 106u64 => dmLit8(cx, 0x3233746e4955u64, 6u64) /* "UInt32" */
        case 109u64 => dmLit8(cx, 0x3436746e4955u64, 6u64) /* "UInt64" */
        case 113u64 => dmLit16(cx, 0x766974614e746e49u64, 0x65u64, 9u64) /* "IntNative" */
        case 114u64 => dmLit16(cx, 0x6974614e746e4955u64, 0x6576u64, 10u64) /* "UIntNative" */
        case _ => 0u64
    }
}
