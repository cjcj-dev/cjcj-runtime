// Layer 1c (`rt_loader`) — `MFuncDesc` decoder + string-pool ULEB name decoding.
//
// Byte-exact mirror of:
//   - `ObjectModel/MFuncdesc.h` (stackMap rel32 @0, codeSize @4, name @8, directory @12,
//      filename @16, dictOffsets @20, ehTable @24: absolute pointer on Mach-O, rel32 elsewhere)
//   - `ObjectModel/MFuncdesc.inline.h:20-60` (flag bits, `GetStackTraceFormat` = int8 at dict-1)
//   - `ObjectModel/MFunc.cpp:20-35`  (`GetStrPoolDictSplitSize`)
//   - `ObjectModel/MFunc.cpp:41-66`  (`ULEBDecodeSingleStr`, 10-group cap, malformed -> 0)
//   - `ObjectModel/MFunc.cpp:114-145,169-220` (`Split` on ',', `FastULEBDecode`, `GetStringFromDict`)
//   - `Common/Dataref.h:21-34` (`DataRefOffset32`: 0 = null, else self-relative signed)
//
// The C++ decoder builds `std::vector` segments and `malloc`s the result; this one writes straight
// into a caller-owned buffer (truncating at `cap`), so it is usable from `@NoHeapAlloc` paths such
// as stack-trace capture during an exception or a fatal signal.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32}
@When[os == "macOS" || os == "iOS"]
import rt_mem.rawReadU64

public const FUNC_DESC_OFF_STACK_MAP: UInt64 = 0u64
public const FUNC_DESC_OFF_CODE_SIZE: UInt64 = 4u64
public const FUNC_DESC_OFF_NAME: UInt64 = 8u64
public const FUNC_DESC_OFF_DIRECTORY: UInt64 = 12u64
public const FUNC_DESC_OFF_FILENAME: UInt64 = 16u64
public const FUNC_DESC_OFF_DICT: UInt64 = 20u64
public const FUNC_DESC_OFF_EH_TABLE: UInt64 = 24u64
public const FUNC_DESC_SIZE_ELF: UInt64 = 32u64

// Mach-O pads the flags with four bytes to align the next descriptor's EH pointer.
@When[os == "macOS" || os == "iOS"]
public const FUNC_DESC_OFF_RETURN_POLL: UInt64 = 32u64
@When[os == "macOS" || os == "iOS"]
public const FUNC_DESC_SIZE: UInt64 = 40u64
@When[os != "macOS" && os != "iOS"]
public const FUNC_DESC_OFF_RETURN_POLL: UInt64 = 28u64
@When[os != "macOS" && os != "iOS"]
public const FUNC_DESC_SIZE: UInt64 = FUNC_DESC_SIZE_ELF

public const FUNC_DESC_FLAG_HAS_RETURN_POLL: UInt32 = 1u32
public const FUNC_DESC_FLAG_PRECISE_STACK_PTR_MAP: UInt32 = 2u32
public const FUNC_DESC_FLAG_MAY_HOLD_STACK_OUT_PTR: UInt32 = 4u32

// Which string field of the descriptor to decode.
public const FUNC_DESC_STR_NAME: Int32 = 0i32
public const FUNC_DESC_STR_DIRECTORY: Int32 = 1i32
public const FUNC_DESC_STR_FILENAME: Int32 = 2i32

// `MFunc.cpp:16-17`
public const STR_POOL_DICT_SPLIT_MAX: UInt32 = 5000u32
public const STR_POOL_DICT_SPLIT_MIN: UInt32 = 1000u32

// Decode status (returned through `FuncDescDecodeResult.status`).
public const FD_DECODE_OK: Int32 = 0i32
public const FD_DECODE_EMPTY: Int32 = 1i32
public const FD_DECODE_BAD_INDEX: Int32 = 2i32       // "invalid index in stringpool"
public const FD_DECODE_MALFORMED_ULEB: Int32 = 3i32  // "malformed ULEB encoding in stringpool"
public const FD_DECODE_SEGMENT_MISSING: Int32 = 4i32 // "string not found in stringpool"
public const FD_DECODE_TRUNCATED: Int32 = 5i32       // caller buffer too small (prefix written)
public const FD_DECODE_NULL_DESC: Int32 = 6i32

@C
public struct FuncDescDecodeResult {
    public var len: Int64 = 0      // bytes written (excluding the NUL terminator)
    public var status: Int32 = 0i32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescCodeSize(desc: UInt64): UInt32 {
    return rawReadU32(desc + FUNC_DESC_OFF_CODE_SIZE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescFlags(desc: UInt64): UInt32 {
    return rawReadU32(desc + FUNC_DESC_OFF_RETURN_POLL)
}

// `Dataref.h:24-33` (`DataRefOffset32::GetDataRef`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dataRefOffset32(fieldAddr: UInt64): UInt64 {
    let rel = Int64(Int32(rawReadU32(fieldAddr)))
    if (rel == 0) {
        return 0u64
    }
    return fieldAddr + UInt64(rel)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescStackMap(desc: UInt64): UInt64 {
    return dataRefOffset32(desc + FUNC_DESC_OFF_STACK_MAP)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescEhTable(desc: UInt64): UInt64 {
    return rawReadU64(desc + FUNC_DESC_OFF_EH_TABLE)
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescEhTable(desc: UInt64): UInt64 {
    return dataRefOffset32(desc + FUNC_DESC_OFF_EH_TABLE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescDictBase(desc: UInt64): UInt64 {
    return desc + UInt64(rawReadU32(desc + FUNC_DESC_OFF_DICT))
}

// `MFuncdesc.inline.h:48-53`: one signed byte immediately before the dictionary offsets.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func funcDescStackTraceFormat(desc: UInt64): Int8 {
    return Int8(rawReadU8(funcDescDictBase(desc) - 1u64))
}

// Exact integer form of `MFunc.cpp:24`: `U32(sqrt(T / 10) * 10)` == `isqrt(100 * (T / 10))`.
// Bitwise restoring square root: zero `/` instructions, zero `CreateArithmeticException` relocs.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func isqrtU64(n: UInt64): UInt64 {
    var rem = n
    var res = 0u64
    var bit = 1u64 << 62u64
    while (bit > rem) {
        bit = bit >> 2u64
    }
    while (bit != 0u64) {
        if (rem >= res + bit) {
            rem = rem - (res + bit)
            res = (res >> 1u64) + bit
        } else {
            res = res >> 1u64
        }
        bit = bit >> 2u64
    }
    return res
}

// Shift-subtract unsigned division returning quotient (zero `CreateArithmeticException` relocs).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func divU64NoTrap(num: UInt64, den: UInt64): UInt64 {
    if (den == 0u64 || num < den) {
        return 0u64
    }
    var q = 0u64
    var r = 0u64
    var i: Int64 = 63
    while (i >= 0) {
        r = (r << 1u64) | ((num >> UInt64(i)) & 1u64)
        if (r >= den) {
            r = r - den
            q = q | (1u64 << UInt64(i))
        }
        i = i - 1
    }
    return q
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func strPoolDictSplitSize(totalSize: UInt32): UInt32 {
    let desired = UInt32(isqrtU64(100u64 * divU64NoTrap(UInt64(totalSize), 10u64)))
    if (desired <= STR_POOL_DICT_SPLIT_MIN) {
        return STR_POOL_DICT_SPLIT_MIN
    }
    if (desired >= STR_POOL_DICT_SPLIT_MAX) {
        return STR_POOL_DICT_SPLIT_MAX
    }
    return UInt32(divU64NoTrap(UInt64(desired), 100u64) * 100u64)
}

// Appends segment `target` of the ','-separated NUL-terminated list at `listAddr` to `out[pos..]`.
// Returns the new position, or -1 when the segment does not exist (`MFunc.cpp:114-145`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func appendDictSegment(listAddr: UInt64, target: UInt64, out: CPointer<UInt8>, cap: Int64, pos: Int64): Int64 {
    var p = listAddr
    var start = listAddr
    var index = 0u64
    var found = false
    var segEnd = 0u64
    while (true) {
        let c = rawReadU8(p)
        if (c == 0u8) {
            break
        }
        if (c == 0x2Cu8) { // ','
            if (index == target) {
                segEnd = p
                found = true
                break
            }
            index = index + 1u64
            start = p + 1u64
        }
        p = p + 1u64
    }
    if (!found && index == target) {
        segEnd = p
        found = true
    }
    if (!found) {
        return -1
    }
    var w = pos
    var q = start
    while (q < segEnd) {
        if (cap > 0 && w >= 0 && w < cap - 1) {
            unsafe { out.write(w, rawReadU8(q)) }
        }
        w = w + 1
        q = q + 1u64
    }
    return w
}

// Decodes the ULEB index string at `strAddr` against the dictionary at `dictAddr` into `out`.
// Always NUL-terminates when `cap > 0`. `len` reports the full decoded length even when truncated.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func strPoolDecode(strAddr: UInt64, dictAddr: UInt64, out: CPointer<UInt8>, cap: Int64): FuncDescDecodeResult {
    var res = FuncDescDecodeResult()
    if (cap > 0) {
        unsafe { out.write(0, 0u8) }
    }
    if (rawReadU8(strAddr) == 0u8) {
        res.status = FD_DECODE_EMPTY
        return res
    }
    let total = rawReadU32(dictAddr)
    let split = strPoolDictSplitSize(total)
    var pos: Int64 = 0
    var p = strAddr
    var value = 0u64
    var shift = 0u32
    while (true) {
        let b = rawReadU8(p)
        if (b == 0u8) {
            if (shift != 0u32) {
                res.status = FD_DECODE_MALFORMED_ULEB
            }
            break
        }
        if (shift > 63u32 || (shift == 63u32 && b > 1u8)) {
            res.status = FD_DECODE_MALFORMED_ULEB
            break
        }
        value = value | (UInt64(b & 0x7Fu8) << UInt64(shift))
        if ((b & 0x80u8) == 0u8) {
            if (value == 0u64 || value > UInt64(total)) {
                res.status = FD_DECODE_BAD_INDEX
                break
            }
            let splitU64 = UInt64(split)
            let q = divU64NoTrap(value - 1u64, splitU64)
            let rem = (value - 1u64) - q * splitU64
            let subIdx = q + 1u64
            let subOff = rawReadU32(dictAddr + 4u64 * subIdx)
            let np = appendDictSegment(dictAddr + UInt64(subOff), rem, out, cap, pos)
            if (np < 0) {
                res.status = FD_DECODE_SEGMENT_MISSING
            } else {
                pos = np
            }
            value = 0u64
            shift = 0u32
        } else {
            shift = shift + 7u32
        }
        p = p + 1u64
    }
    if (cap > 0) {
        let term = if (pos < cap - 1) { pos } else { cap - 1 }
        unsafe { out.write(term, 0u8) }
        if (pos > cap - 1 && res.status == FD_DECODE_OK) {
            res.status = FD_DECODE_TRUNCATED
        }
    }
    res.len = pos
    return res
}

// `MFuncDesc::GetFuncName/GetFuncDir/GetFuncFilename` (`MFuncdesc.inline.h:45-47`, `MFunc.cpp:211-220`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func funcDescDecodeString(desc: UInt64, which: Int32, out: CPointer<UInt8>, cap: Int64): FuncDescDecodeResult {
    if (desc == 0u64) {
        var r = FuncDescDecodeResult()
        r.status = FD_DECODE_NULL_DESC
        if (cap > 0) {
            unsafe { out.write(0, 0u8) }
        }
        return r
    }
    let fieldOff = if (which == FUNC_DESC_STR_DIRECTORY) {
        FUNC_DESC_OFF_DIRECTORY
    } else if (which == FUNC_DESC_STR_FILENAME) {
        FUNC_DESC_OFF_FILENAME
    } else {
        FUNC_DESC_OFF_NAME
    }
    let strAddr = desc + UInt64(rawReadU32(desc + fieldOff))
    return strPoolDecode(strAddr, funcDescDictBase(desc), out, cap)
}

// Scalar-return entry for `MFuncDesc::GetStringFromDict(U32 offset)` (`ObjectModel/MFunc.cpp:211-220`),
// where `strRelOff` is the already-loaded `U32` displacement (`name`, `directory`, or `filename`)
// relative to `desc`. Returns the full decoded string byte length (`0` when empty or null).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func funcDescDecodeAtOffset(desc: UInt64, strRelOff: UInt32, out: CPointer<UInt8>, cap: Int64): Int64 {
    if (desc == 0u64) {
        if (cap > 0 && !out.isNull()) {
            unsafe { out.write(0, 0u8) }
        }
        return 0
    }
    let res = strPoolDecode(desc + UInt64(strRelOff), funcDescDictBase(desc), out, cap)
    return res.len
}
