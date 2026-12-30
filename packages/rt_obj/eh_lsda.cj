// Pure-Cangjie Zero-Allocation DWARF / Cangjie LSDA (`CJ_except_table`) Scanner (`rt_obj`)
//
// Zero-Allocation Bootstrap Invariants (DESIGN.md I1, I2):
//   - Every function and struct method carries `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @OverflowWrapping`.
//   - Fixes latent C++ 32-bit signed left-shift UB in `EHTable::ReadULEB128` (`EhTable.cpp:60`,
//     where `(byte & 0x7F) << shift` promoted `uint8_t` to 32-bit `int` instead of `uint64_t`).
//   - Integrates directly with L14 `typeInfoIsClassSubTypeFast` (`object_header.cj`) for zero-alloc
//     catch-clause type matching during stack unwinding, including `OutOfMemoryError` and
//     `StackOverflowError` throws where heap allocation is strictly forbidden.
//
// Verified Ground-Truth Source Anchors:
//   - `wt_007_rt_int/runtime/src/Exception/{EhTable.h:14-97, EhTable.cpp:15-226}`
//   - `wt_007_rt_int/runtime/src/Exception/{EhFrameInfo.h:48-179, Exception.cpp:26-248}`
//   - `wt_007_llvm_linkorder/llvm/lib/CodeGen/CJMetadata.cpp:559-576` (`CJ_except_table` in `MFuncDesc.ehTable`)

package rt_obj

public const TTYPE_ENC_ABS_PTR: UInt8 = 0u8
public const TTYPE_ENC_UDATA4: UInt8 = 3u8
public const TTYPE_ENC_PCREL_SDATA4: UInt8 = 27u8        // 0x1B: DW_EH_PE_pcrel | DW_EH_PE_sdata4
public const TTYPE_ENC_PCREL_SDATA8: UInt8 = 28u8        // 0x1C: DW_EH_PE_pcrel | DW_EH_PE_sdata8
public const TTYPE_ENC_INDIR_PCREL_SDATA4: UInt8 = 155u8 // 0x9B: DW_EH_PE_indirect | DW_EH_PE_pcrel | DW_EH_PE_sdata4
public const TTYPE_ENC_INDIR_PCREL_SDATA8: UInt8 = 156u8 // 0x9C: DW_EH_PE_indirect | DW_EH_PE_pcrel | DW_EH_PE_sdata8
public const TTYPE_ENC_OMIT: UInt8 = 255u8               // 0xFF: DW_EH_PE_omit

public const LSDA_ACTION_NONE: UInt64 = 0u64
public const LSDA_ACTION_CLEANUP: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
func lsdaTtypeEncodingSupported(enc: UInt8): Bool {
    return enc == TTYPE_ENC_ABS_PTR || enc == TTYPE_ENC_UDATA4 ||
        enc == TTYPE_ENC_PCREL_SDATA4 || enc == TTYPE_ENC_PCREL_SDATA8 ||
        enc == TTYPE_ENC_INDIR_PCREL_SDATA4 || enc == TTYPE_ENC_INDIR_PCREL_SDATA8
}

public const CALLSITE_ENC_ULEB128: UInt8 = 1u8           // 0x01: DW_EH_PE_uleb128
public const CALLSITE_ENC_UDATA4: UInt8 = 3u8            // 0x03: DW_EH_PE_udata4

public struct Leb128U64 {
    public var value: UInt64 = 0u64
    public var nextPtr: CPointer<UInt8> = CPointer<UInt8>()
    public var valid: Bool = false
}

public struct Leb128I64 {
    public var value: Int64 = 0
    public var nextPtr: CPointer<UInt8> = CPointer<UInt8>()
    public var valid: Bool = false
}

// Bounds-safe 64-bit ULEB128 decoder (`MFunc.cpp:40-68` BUG-23 guard + `EhTable.cpp:52-65`).
// Rejects malformed >10-byte sequences (`shift > 63`) without undefined shifts.
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func readUleb128(start: CPointer<UInt8>, limit: CPointer<UInt8>): Leb128U64 {
    var out = Leb128U64()
    if (start.isNull()) {
        return out
    }
    let hasLimit = !limit.isNull()
    var p = start
    var result: UInt64 = 0u64
    var shift: UInt32 = 0u32
    while (true) {
        if (hasLimit && p.toUIntNative() >= limit.toUIntNative()) {
            return out
        }
        if (shift > 63u32) {
            return out
        }
        let byte = p.read(0)
        p = p + 1
        let low7 = UInt64(byte & 0x7Fu8)
        if (shift == 63u32 && low7 > 1u64) {
            return out
        }
        result = result | (low7 << UInt64(shift & 63u32))
        if ((byte & 0x80u8) == 0u8) {
            out.value = result
            out.nextPtr = p
            out.valid = true
            return out
        }
        shift += 7u32
    }
    return out
}

// Bounds-safe 64-bit SLEB128 decoder (`EhTable.cpp:68-91`).
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func readSleb128(start: CPointer<UInt8>, limit: CPointer<UInt8>): Leb128I64 {
    var out = Leb128I64()
    if (start.isNull()) {
        return out
    }
    let hasLimit = !limit.isNull()
    var p = start
    var raw: UInt64 = 0u64
    var shift: UInt32 = 0u32
    var lastByte: UInt8 = 0u8
    while (true) {
        if (hasLimit && p.toUIntNative() >= limit.toUIntNative()) {
            return out
        }
        if (shift > 63u32) {
            return out
        }
        lastByte = p.read(0)
        p = p + 1
        raw = raw | (UInt64(lastByte & 0x7Fu8) << UInt64(shift & 63u32))
        shift += 7u32
        if ((lastByte & 0x80u8) == 0u8) {
            break
        }
    }
    if (shift < 64u32 && (lastByte & 0x40u8) != 0u8) {
        let signMask = (!0u64) << UInt64(shift & 63u32)
        raw = raw | signMask
    }
    out.value = Int64(raw)
    out.nextPtr = p
    out.valid = true
    return out
}

@C
public struct EhScanResult {
    public var typeIndex: UInt64 = 0u64
    public var landingPad: UIntNative = 0
    public var isCaught: Bool = false
    public var hasLandingPad: Bool = false
}

@C
public struct LsdaHeaderView {
    public var valid: Bool = false
    public var lpStartEncoding: UInt8 = TTYPE_ENC_OMIT
    public var ttypeEncoding: UInt8 = TTYPE_ENC_OMIT
    public var callSiteEncoding: UInt8 = CALLSITE_ENC_ULEB128
    public var callSiteTableStart: CPointer<UInt8> = CPointer<UInt8>()
    public var callSiteTableEnd: CPointer<UInt8> = CPointer<UInt8>()
    public var actionTableStart: CPointer<UInt8> = CPointer<UInt8>()
    public var exceptionTypeStart: CPointer<UInt8> = CPointer<UInt8>()

    // Parses DWARF / Cangjie LSDA header (`EHTable::BuildEHTable`, `EhTable.cpp:93-120`).
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(lsda: CPointer<UInt8>): LsdaHeaderView {
        var h = LsdaHeaderView()
        if (lsda.isNull()) {
            return h
        }
        let noLimit = CPointer<UInt8>()
        var cur = lsda
        h.lpStartEncoding = cur.read(0)
        cur = cur + 1
        h.ttypeEncoding = cur.read(0)
        cur = cur + 1

        if (h.ttypeEncoding != TTYPE_ENC_OMIT) {
            let classInfoOff = readUleb128(cur, noLimit)
            if (!classInfoOff.valid) {
                return h
            }
            cur = classInfoOff.nextPtr
            h.exceptionTypeStart = cur + Int64(classInfoOff.value)
        }

        h.callSiteEncoding = cur.read(0)
        cur = cur + 1
        let csLen = readUleb128(cur, noLimit)
        if (!csLen.valid) {
            return h
        }
        h.callSiteTableStart = csLen.nextPtr
        h.callSiteTableEnd = h.callSiteTableStart + Int64(csLen.value)
        h.actionTableStart = h.callSiteTableEnd
        h.valid = true
        return h
    }

    // Resolves 1-based positive `typeIndex` from the reverse-indexed `TType` table (`EhTable.cpp:186-205`).
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func readCatchTypeInfo(typeIndex: UInt64): CPointer<TypeInfoRaw> {
        if (typeIndex == 0u64 || exceptionTypeStart.isNull()) {
            return CPointer<TypeInfoRaw>()
        }
        let baseAddr = exceptionTypeStart.toUIntNative()
        if (ttypeEncoding == TTYPE_ENC_ABS_PTR) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 8
            let tiAddr = ptrFromAddr<UInt64>(slotAddr).read(0)
            return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
        }
        if (ttypeEncoding == TTYPE_ENC_UDATA4) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 4
            let tiAddr = UInt64(ptrFromAddr<UInt32>(slotAddr).read(0))
            return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
        }
        if (ttypeEncoding == TTYPE_ENC_PCREL_SDATA4) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 4
            let rel = ptrFromAddr<Int32>(slotAddr).read(0)
            if (rel == 0i32) {
                return CPointer<TypeInfoRaw>()
            }
            return ptrFromAddr<TypeInfoRaw>(UIntNative(Int64(slotAddr) + Int64(rel)))
        }
        if (ttypeEncoding == TTYPE_ENC_PCREL_SDATA8) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 8
            let rel = ptrFromAddr<Int64>(slotAddr).read(0)
            if (rel == 0) {
                return CPointer<TypeInfoRaw>()
            }
            return ptrFromAddr<TypeInfoRaw>(UIntNative(Int64(slotAddr) + rel))
        }
        if (ttypeEncoding == TTYPE_ENC_INDIR_PCREL_SDATA4) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 4
            let rel = ptrFromAddr<Int32>(slotAddr).read(0)
            if (rel == 0i32) {
                return CPointer<TypeInfoRaw>()
            }
            let indAddr = UIntNative(Int64(slotAddr) + Int64(rel))
            let tiAddr = ptrFromAddr<UInt64>(indAddr).read(0)
            return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
        }
        if (ttypeEncoding == TTYPE_ENC_INDIR_PCREL_SDATA8) {
            let slotAddr = baseAddr - UIntNative(typeIndex) * 8
            let rel = ptrFromAddr<Int64>(slotAddr).read(0)
            if (rel == 0) {
                return CPointer<TypeInfoRaw>()
            }
            let indAddr = UIntNative(Int64(slotAddr) + rel)
            let tiAddr = ptrFromAddr<UInt64>(indAddr).read(0)
            return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
        }
        return CPointer<TypeInfoRaw>()
    }

    // Walks action chain starting at 1-based byte offset `actionEntry` (`EhTable.cpp:166-226`).
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func matchActionChain(
        actionEntry: UInt64,
        thrownTypeInfo: CPointer<TypeInfoRaw>
    ): UInt64 {
        if (actionEntry == 0u64 || actionTableStart.isNull()) {
            return 0u64
        }
        let startAddr = actionTableStart.toUIntNative()
        let endPtr = exceptionTypeStart
        let hasEnd = !endPtr.isNull()
        let endAddr = if (hasEnd) { endPtr.toUIntNative() } else { !UIntNative(0) }
        var actionPtr = actionTableStart + Int64(actionEntry - 1u64)

        var sawCleanup = false
        var guardSteps: UInt32 = 0u32
        while (guardSteps < 4096u32) {
            guardSteps += 1u32
            let curAddr = actionPtr.toUIntNative()
            if (curAddr < startAddr || curAddr >= endAddr) {
                return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
            }
            let typeIdxDec = readSleb128(actionPtr, endPtr)
            if (!typeIdxDec.valid) {
                return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
            }
            actionPtr = typeIdxDec.nextPtr
            if (actionPtr.toUIntNative() >= endAddr) {
                return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
            }
            if (typeIdxDec.value > 0) {
                if (lsdaTtypeEncodingSupported(ttypeEncoding) && !exceptionTypeStart.isNull()) {
                    let idx = UInt64(typeIdxDec.value)
                    let catchTi = readCatchTypeInfo(idx)
                    // Null `catchTi` from a valid table slot represents a catch-all clause (`EhTable.cpp:205-209`).
                    if (catchTi.isNull() || typeInfoIsClassSubTypeEh(thrownTypeInfo, catchTi)) {
                        return idx
                    }
                }
            } else if (typeIdxDec.value == 0) {
                sawCleanup = true
            }
            if (actionPtr.read(0) == 0u8) {
                return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
            }
            let offsetBasePtr = actionPtr
            let nextOffDec = readSleb128(actionPtr, endPtr)
            if (!nextOffDec.valid || nextOffDec.value == 0) {
                return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
            }
            actionPtr = offsetBasePtr + nextOffDec.value
        }
        return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
    }
}

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func lsdaDecode(lsda: CPointer<UInt8>): LsdaHeaderView {
    var h = LsdaHeaderView()
    if (lsda.isNull()) {
        return h
    }
    let noLimit = CPointer<UInt8>()
    var cur = lsda
    h.lpStartEncoding = cur.read(0)
    cur = cur + 1
    h.ttypeEncoding = cur.read(0)
    cur = cur + 1

    if (h.ttypeEncoding != TTYPE_ENC_OMIT) {
        let classInfoOff = readUleb128(cur, noLimit)
        if (!classInfoOff.valid) {
            return h
        }
        cur = classInfoOff.nextPtr
        h.exceptionTypeStart = cur + Int64(classInfoOff.value)
    }

    h.callSiteEncoding = cur.read(0)
    cur = cur + 1
    let csLen = readUleb128(cur, noLimit)
    if (!csLen.valid) {
        return h
    }
    h.callSiteTableStart = csLen.nextPtr
    h.callSiteTableEnd = h.callSiteTableStart + Int64(csLen.value)
    h.actionTableStart = h.callSiteTableEnd
    h.valid = true
    return h
}

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func lsdaReadCatchTypeInfo(h: LsdaHeaderView, typeIndex: UInt64): CPointer<TypeInfoRaw> {
    if (typeIndex == 0u64 || h.exceptionTypeStart.isNull()) {
        return CPointer<TypeInfoRaw>()
    }
    let baseAddr = h.exceptionTypeStart.toUIntNative()
    if (h.ttypeEncoding == TTYPE_ENC_ABS_PTR) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 8
        let tiAddr = ptrFromAddr<UInt64>(slotAddr).read(0)
        return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
    }
    if (h.ttypeEncoding == TTYPE_ENC_UDATA4) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 4
        let tiAddr = UInt64(ptrFromAddr<UInt32>(slotAddr).read(0))
        return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
    }
    if (h.ttypeEncoding == TTYPE_ENC_PCREL_SDATA4) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 4
        let rel = ptrFromAddr<Int32>(slotAddr).read(0)
        if (rel == 0i32) {
            return CPointer<TypeInfoRaw>()
        }
        return ptrFromAddr<TypeInfoRaw>(UIntNative(Int64(slotAddr) + Int64(rel)))
    }
    if (h.ttypeEncoding == TTYPE_ENC_PCREL_SDATA8) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 8
        let rel = ptrFromAddr<Int64>(slotAddr).read(0)
        if (rel == 0) {
            return CPointer<TypeInfoRaw>()
        }
        return ptrFromAddr<TypeInfoRaw>(UIntNative(Int64(slotAddr) + rel))
    }
    if (h.ttypeEncoding == TTYPE_ENC_INDIR_PCREL_SDATA4) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 4
        let rel = ptrFromAddr<Int32>(slotAddr).read(0)
        if (rel == 0i32) {
            return CPointer<TypeInfoRaw>()
        }
        let indAddr = UIntNative(Int64(slotAddr) + Int64(rel))
        let tiAddr = ptrFromAddr<UInt64>(indAddr).read(0)
        return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
    }
    if (h.ttypeEncoding == TTYPE_ENC_INDIR_PCREL_SDATA8) {
        let slotAddr = baseAddr - UIntNative(typeIndex) * 8
        let rel = ptrFromAddr<Int64>(slotAddr).read(0)
        if (rel == 0) {
            return CPointer<TypeInfoRaw>()
        }
        let indAddr = UIntNative(Int64(slotAddr) + rel)
        let tiAddr = ptrFromAddr<UInt64>(indAddr).read(0)
        return ptrFromAddr<TypeInfoRaw>(UIntNative(tiAddr))
    }
    return CPointer<TypeInfoRaw>()
}

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func lsdaMatchActionChain(
    h: LsdaHeaderView,
    actionEntry: UInt64,
    thrownTypeInfo: CPointer<TypeInfoRaw>
): UInt64 {
    if (actionEntry == 0u64 || h.actionTableStart.isNull()) {
        return 0u64
    }
    let startAddr = h.actionTableStart.toUIntNative()
    let endPtr = h.exceptionTypeStart
    let hasEnd = !endPtr.isNull()
    let endAddr = if (hasEnd) { endPtr.toUIntNative() } else { !UIntNative(0) }
    var actionPtr = h.actionTableStart + Int64(actionEntry - 1u64)

    var sawCleanup = false
    var guardSteps: UInt32 = 0u32
    while (guardSteps < 4096u32) {
        guardSteps += 1u32
        let curAddr = actionPtr.toUIntNative()
        if (curAddr < startAddr || curAddr >= endAddr) {
            return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
        }
        let typeIdxDec = readSleb128(actionPtr, endPtr)
        if (!typeIdxDec.valid) {
            return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
        }
        actionPtr = typeIdxDec.nextPtr
        if (actionPtr.toUIntNative() >= endAddr) {
            return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
        }
        if (typeIdxDec.value > 0) {
            if (lsdaTtypeEncodingSupported(h.ttypeEncoding) && !h.exceptionTypeStart.isNull()) {
                let idx = UInt64(typeIdxDec.value)
                let catchTi = lsdaReadCatchTypeInfo(h, idx)
                if (catchTi.isNull() || typeInfoIsClassSubTypeEh(thrownTypeInfo, catchTi)) {
                    return idx
                }
            }
        } else if (typeIdxDec.value == 0) {
            sawCleanup = true
        }
        if (actionPtr.read(0) == 0u8) {
            return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
        }
        let offsetBasePtr = actionPtr
        let nextOffDec = readSleb128(actionPtr, endPtr)
        if (!nextOffDec.valid || nextOffDec.value == 0) {
            return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
        }
        actionPtr = offsetBasePtr + nextOffDec.value
    }
    return if (sawCleanup) { LSDA_ACTION_CLEANUP } else { LSDA_ACTION_NONE }
}

// Scans a frame's LSDA for `returnPC` (`ip = returnPC - 1`, matching `EHTable::ScanEHTable`,
// `EhTable.cpp:122-161`). Handles both catch handlers (`isCaught = true, typeIndex > 0`)
// and cleanup/finally epilogues (`actionEntry == 0, hasLandingPad = true, isCaught = false`).
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func scanEhTable(
    lsda: CPointer<UInt8>,
    funcStartPC: UIntNative,
    returnPC: UIntNative,
    thrownTypeInfo: CPointer<TypeInfoRaw>
): EhScanResult {
    var result = EhScanResult()
    if (lsda.isNull() || returnPC <= funcStartPC) {
        return result
    }
    let header = lsdaDecode(lsda)
    if (!header.valid) {
        return result
    }
    let ipOffset = UInt64((returnPC - 1) - funcStartPC)
    var cur = header.callSiteTableStart
    let end = header.callSiteTableEnd
    while (cur.toUIntNative() < end.toUIntNative()) {
        var csStart: UInt64 = 0u64
        var csLen: UInt64 = 0u64
        var csLp: UInt64 = 0u64
        if (header.callSiteEncoding == CALLSITE_ENC_UDATA4) {
            if (cur.toUIntNative() + 12 > end.toUIntNative()) {
                return result
            }
            let u32Ptr = CPointer<UInt32>(cur)
            csStart = UInt64(u32Ptr.read(0))
            csLen = UInt64(u32Ptr.read(1))
            csLp = UInt64(u32Ptr.read(2))
            cur = cur + 12
        } else {
            let s = readUleb128(cur, end)
            if (!s.valid) { return result }
            let l = readUleb128(s.nextPtr, end)
            if (!l.valid) { return result }
            let lp = readUleb128(l.nextPtr, end)
            if (!lp.valid) { return result }
            csStart = s.value
            csLen = l.value
            csLp = lp.value
            cur = lp.nextPtr
        }
        let act = readUleb128(cur, end)
        if (!act.valid) {
            return result
        }
        cur = act.nextPtr

        if (csStart <= ipOffset && ipOffset < csStart + csLen) {
            if (csLp == 0u64) {
                continue
            }
            let absLandingPad = funcStartPC + UIntNative(csLp)
            if (act.value == 0u64) {
                result.landingPad = absLandingPad
                result.hasLandingPad = true
                result.isCaught = false
                return result
            }
            let matchedIdx = lsdaMatchActionChain(header, act.value, thrownTypeInfo)
            if (matchedIdx == LSDA_ACTION_CLEANUP) {
                result.typeIndex = 0u64
                result.landingPad = absLandingPad
                result.hasLandingPad = true
                result.isCaught = false
                return result
            }
            if (matchedIdx > 0u64) {
                result.typeIndex = matchedIdx
                result.landingPad = absLandingPad
                result.hasLandingPad = true
                result.isCaught = true
                return result
            }
        }
    }
    return result
}
