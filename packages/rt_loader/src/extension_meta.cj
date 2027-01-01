// Layer 1c (`rt_loader`) — Pure-Cangjie extension, enum and generic-instantiation metadata logic.
//
// Live replacements for C++ code in `ObjectModel/MClass.cpp`, `Loader/CjFileLoader` and
// `Loader/CjSemanticVersion`. Functions bound to a C++ member symbol are listed in
// `CJCJ_SELFHOST_RT_LOADER_FULL_BINDINGS`, functions the remaining C++ code calls by name in
// `CJCJ_SELFHOST_RT_LOADER_FULL_LEAVES` (`CjcjSelfhost.cmake`).
//
// ABI as in `object_model.cj`: pointers travel as `UInt64`, `bool` results as `UInt32`, and
// replacements of C++ `void` members return a dummy `UInt64`.

package rt_loader

import rt_mem.{atomicLoadAcquireU64, rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU64}

// `Flags.h`
const XM_KIND_BOOL: UInt8 = 2u8
const XM_KIND_CPOINTER: UInt8 = 18u8
const XM_KIND_CFUNC: UInt8 = 19u8
const XM_KIND_VARRAY: UInt8 = 20u8
const XM_KIND_RAWARRAY: UInt8 = 130u8
const XM_MODIFIER_ENUM_KIND0: UInt32 = 0x2000u32
const XM_MODIFIER_ENUM_KIND2: UInt32 = 0x8000u32

// `TypeInfo::componentTypeInfo` shares its slot with `superTypeInfo`.
const XM_TI_OFF_COMPONENT: UInt64 = 64u64
// `EnumCtorInfo::typeInfo`
const XM_ECI_OFF_TYPE_INFO: UInt64 = 8u64
// `TypeExt::size`; records are laid out on 16-byte boundaries.
const XM_TYPE_EXT_OFF_SIZE: UInt64 = 12u64
const XM_TYPE_EXT_BYTES: UInt64 = 16u64
// `SemanticVersionInfo`, `CjSemanticVersion::stableSemanticVersionInfo`
const XM_SVI_OFF_MINOR: UInt64 = 8u64
const XM_SVI_OFF_PATCH: UInt64 = 16u64
const XM_CSV_OFF_STABLE: UInt64 = 72u64

const XM_CH_LPAREN: UInt8 = 40u8
const XM_CH_RPAREN: UInt8 = 41u8
const XM_CH_COMMA: UInt8 = 44u8
const XM_CH_DASH: UInt8 = 45u8
const XM_CH_DOT: UInt8 = 46u8
const XM_CH_ZERO: UInt8 = 48u8
const XM_CH_COLON: UInt8 = 58u8
const XM_CH_LT: UInt8 = 60u8
const XM_CH_GT: UInt8 = 62u8

// `TypeInfo::GetEnumInfo` (falls back to template EnumInfo for lazily parsed FE generic enums).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func xmEnumInfo(ti: UInt64): UInt64 {
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u64
    }
    let ei = atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
    if (ei != 0u64) {
        return ei
    }
    let source = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    if (source != 0u64) {
        return rawReadU64(source + TT_OFF_REFLECT_INFO)
    }
    return 0u64
}

// `TypeInfo::IsOptionLikeRefEnum`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeIsOptionLikeRefEnum(ti: UInt64): UInt32 {
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u32
    }
    var parent = ti
    if (omTypeIsEnumCtor(ti) != 0u32) {
        parent = rawReadU64(ti + TI_OFF_SUPER)
    }
    if (parent == 0u64 || Int8(rawReadU8(parent + TI_OFF_TYPE)) == META_KIND_TEMP_ENUM) {
        return 0u32
    }
    let info = xmEnumInfo(parent)
    if (info == 0u64 || (rawReadU32(info + EI_OFF_MODIFIER) & XM_MODIFIER_ENUM_KIND2) == 0u32) {
        return 0u32
    }
    let fields = rawReadU64(ti + TI_OFF_FIELDS)
    if (fields == 0u64) {
        return 0u32
    }
    let first = rawReadU64(fields)
    if (first == 0u64) {
        return 0u32
    }
    return omFlag(rawReadU8(first + TI_OFF_TYPE) != XM_KIND_BOOL)
}

// `TypeInfo::IsZeroSizedEnum`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func omTypeIsZeroSizedEnum(ti: UInt64): UInt32 {
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u32
    }
    if (omTypeIsEnumCtor(ti) != 0u32) {
        return omFlag(rawReadU32(ti + TI_OFF_INSTANCE_SIZE) == 0u32)
    }
    if (Int8(rawReadU8(ti + TI_OFF_TYPE)) == META_KIND_TEMP_ENUM) {
        return 0u32
    }
    let info = xmEnumInfoParsed(ti)
    if (info == 0u64 || (rawReadU32(info + EI_OFF_MODIFIER) & XM_MODIFIER_ENUM_KIND0) == 0u32) {
        return 0u32
    }
    if (rawReadU32(info + EI_OFF_CTOR_CNT) != 1u32) {
        return 0u32
    }
    let ctors = dataRefOffset64(info + EI_OFF_CTORS)
    if (ctors == 0u64) {
        return 0u32
    }
    let ctorTi = rawReadU64(ctors + XM_ECI_OFF_TYPE_INFO)
    if (ctorTi == 0u64) {
        return 0u32
    }
    return omFlag(rawReadU32(ctorTi + TI_OFF_INSTANCE_SIZE) == 0u32)
}

// `TypeInfo::SetEnumDebugInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeSetEnumDebugInfo(ti: UInt64, info: UInt64): UInt64 {
    rawWriteU64(ti + TI_OFF_REFLECT, info)
    return 0u64
}

// `CjSemanticVersion::IsUnstableVersion`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func semverIsUnstable(self: UInt64, version: UInt64): UInt32 {
    let stable = self + XM_CSV_OFF_STABLE
    if (rawReadU64(version) > rawReadU64(stable)) {
        return 0u32
    }
    let minor = rawReadU64(version + XM_SVI_OFF_MINOR)
    let stableMinor = rawReadU64(stable + XM_SVI_OFF_MINOR)
    if (minor > stableMinor) {
        return 0u32
    }
    if (minor == stableMinor && rawReadU64(version + XM_SVI_OFF_PATCH) >= rawReadU64(stable + XM_SVI_OFF_PATCH)) {
        return 0u32
    }
    return 1u32
}

// Type arguments an extension of `ti` is resolved with: writes the address of the argument array to
// `outArgs` and returns the argument count. `CPointer` and `RawArray` keep their only argument in the
// component slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func extGenericArgs(ti: UInt64, outArgs: UInt64): UInt32 {
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind == XM_KIND_CPOINTER || kind == XM_KIND_RAWARRAY) {
        rawWriteU64(outArgs, ti + XM_TI_OFF_COMPONENT)
        return 1u32
    }
    rawWriteU64(outArgs, rawReadU64(ti + TI_OFF_TYPE_ARGS))
    return UInt32(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM))
}

// Whether two type names, each `<full package name>:<type name>`, belong to the same full package: equal up to
// and including `:`. Different subpackages of one root package do not match, because the extension data found by
// one of them need not be in the other's own mTable. Names without `:` do not match.
// The function name is part of the link contract with the C++ runtime (MClass.cpp), so it keeps its old wording.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func extSameRootPackage(lhs: UInt64, rhs: UInt64): UInt32 {
    var pos = 0u64
    var ch = rawReadU8(lhs)
    while (ch != 0u8 && ch == rawReadU8(rhs + pos)) {
        if (ch == XM_CH_COLON) {
            return 1u32
        }
        pos += 1u64
        ch = rawReadU8(lhs + pos)
    }
    return 0u32
}

// Whether `child` starts with `parent` followed by `.`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func pkgIsSubPackage(parent: UInt64, child: UInt64): UInt32 {
    var i = 0u64
    while (true) {
        let c = rawReadU8(parent + i)
        if (c == 0u8) {
            break
        }
        if (c != rawReadU8(child + i)) {
            return 0u32
        }
        i += 1u64
    }
    return omFlag(rawReadU8(child + i) == XM_CH_DOT)
}

// CJMetadataInfo::emitSubExpr stores slot - target on Mach-O and target - slot elsewhere
// for outer extensions and static GI. Inner extensions are arrays of pointers.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func extRelativeRef(slot: UInt64): UInt64 {
    return slot - UInt64(Int64(Int32(rawReadU32(slot))))
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func extRelativeRef(slot: UInt64): UInt64 {
    return slot + UInt64(Int64(Int32(rawReadU32(slot))))
}

// Address of the `TypeExt` record after `record`, or 0 when the record is malformed: its header or its `size`
// bytes do not fit before `end`, or `size` is smaller than the header or overflows when aligned. Records are 16-byte
// aligned, but compilers do not pad the last one, so the result is capped at `end`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func typeExtNext(record: UInt64, end: UInt64): UInt64 {
    if (record >= end || end - record < XM_TYPE_EXT_BYTES) {
        return 0u64
    }
    let size = rawReadU32(record + XM_TYPE_EXT_OFF_SIZE)
    if (size < UInt32(XM_TYPE_EXT_BYTES) || size > 0xFFFF_FFF0u32 || UInt64(size) > end - record) {
        return 0u64
    }
    let next = record + UInt64((size + 15u32) & 0xFFFF_FFF0u32)
    if (next <= record || next > end) {
        return end
    }
    return next
}

// `out == 0` only measures.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func xmPutChar(out: UInt64, pos: UInt64, ch: UInt8): UInt64 {
    if (out != 0u64) {
        rawWriteU8(out + pos, ch)
    }
    return pos + 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func xmPutCStr(out: UInt64, pos: UInt64, str: UInt64): UInt64 {
    var p = pos
    var i = 0u64
    while (true) {
        let c = rawReadU8(str + i)
        if (c == 0u8) {
            break
        }
        p = xmPutChar(out, p, c)
        i += 1u64
    }
    return p
}

// Decimal digits by repeated subtraction: freestanding code cannot use `/` or `%`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func xmPutDecimal(out: UInt64, pos: UInt64, value: UInt32): UInt64 {
    var p = pos
    var rest = UInt64(value)
    var k = 9
    var started = false
    while (k >= 0) {
        var unit = 1u64
        var j = 0
        while (j < k) {
            unit = unit * 10u64
            j += 1
        }
        var digit = 0u8
        while (rest >= unit) {
            rest -= unit
            digit += 1u8
        }
        if (digit != 0u8 || started || k == 0) {
            started = true
            p = xmPutChar(out, p, XM_CH_ZERO + digit)
        }
        k -= 1
    }
    return p
}

// `TypeTemplate::GetTypeInfoName`: writes the name of the instantiation of `tt` with `args` to `out`
// (no terminator) and returns its length; `out == 0` only measures.
//   `CFunc`:  `(A1,A2)->R`, `args[0]` is the result type
//   `VArray`: `Name<T,N>`, `argSize` is the length
//   others:   `Name<A0,A1>`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiNameBuild(tt: UInt64, argSize: UInt32, args: UInt64, out: UInt64): UInt64 {
    let kind = rawReadU8(tt + OM_TT_OFF_TYPE)
    let isCFunc = kind == XM_KIND_CFUNC
    let count = UInt64(argSize)
    var pos = 0u64
    var idx = 0u64
    if (isCFunc) {
        idx = 1u64
    } else {
        pos = xmPutCStr(out, pos, rawReadU64(tt + TT_OFF_NAME))
    }
    pos = xmPutChar(out, pos, if (isCFunc) { XM_CH_LPAREN } else { XM_CH_LT })
    if (kind == XM_KIND_VARRAY) {
        pos = xmPutCStr(out, pos, rawReadU64(rawReadU64(args) + TI_OFF_NAME))
        pos = xmPutChar(out, pos, XM_CH_COMMA)
        pos = xmPutDecimal(out, pos, argSize)
    } else {
        while (idx < count) {
            pos = xmPutCStr(out, pos, rawReadU64(rawReadU64(omSlot(args, idx)) + TI_OFF_NAME))
            idx += 1u64
            if (idx < count) {
                pos = xmPutChar(out, pos, XM_CH_COMMA)
            }
        }
    }
    if (isCFunc) {
        pos = xmPutChar(out, pos, XM_CH_RPAREN)
        pos = xmPutChar(out, pos, XM_CH_DASH)
        pos = xmPutChar(out, pos, XM_CH_GT)
        return xmPutCStr(out, pos, rawReadU64(rawReadU64(args) + TI_OFF_NAME))
    }
    return xmPutChar(out, pos, XM_CH_GT)
}
