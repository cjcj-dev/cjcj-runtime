// Pure-Cangjie Zero-Allocation `cjmeta_funcmap3` & `cjmeta_stackmap` Decoder (`rt_obj`)
//
// Zero-Allocation Bootstrap Invariants (DESIGN.md I1, I2):
//   - Every function and struct method carries `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @OverflowWrapping`.
//   - Zero heap vectors (`std::vector<SlotBits>` / `std::vector<U32>` eliminated completely!):
//     all bitstreams (`FramePrologue`, `StackMapTable`, `RegTable`, `SlotTableView`,
//     `LineNumTable`, `DerivedPtrTable`) decode directly in-place over read-only image sections,
//     matching L7 commit `cd27e6a662` and HotSpot `OopMapStream` (`oopMap.cpp:78-92, 695-710`).
//
// Verified Ground-Truth Source Anchors:
//   - `wt_007_rt_int/runtime/src/Loader/BinaryFile/CjFile/CjFileMeta.h:62-66` (`CompactFuncMapEntryV3`)
//   - `wt_007_rt_int/runtime/src/Loader/ElfUnloadQuiescence.cpp:595-749, 1197-1211` (`cjmeta_funcmap3` PC lookup)
//   - `wt_007_rt_int/runtime/src/ObjectModel/{MFuncdesc.h:15-48, MFuncdesc.inline.h:16-48}` (`MFuncDesc`)
//   - `wt_007_rt_int/runtime/src/Common/Dataref.h:20-34` (`DataRefOffset32`)
//   - `wt_007_rt_int/runtime/src/StackMap/StackMapTypeDef.h:24-62` (`STACKMAP_COMPRESSED_BIT`, `STACKMAP_OOP_SLOT_BIT`)
//   - `wt_007_rt_int/runtime/src/StackMap/StackMapTable.h:22-762` (`BitsManager`, `VarInt`, L7 single-pass `FindRow`)
//   - `wt_007_rt_int/runtime/src/StackMap/DerivedPtr.h:20-77` (L7 in-place `StackPtrSlotRow` plain + WAH walk)
//   - `wt_007_rt_int/runtime/src/StackMap/AArch64FrameLayout.h:21-36` (`AArch64CalleeSavedByteOffset`)
//   - `wt_007_rt_int/runtime/src/StackMap/StackMapX86.h:94-144` (x86_64 GPR + RIP bit 16 skip + XMM double-slot count)

package rt_obj

// =============================================================================
// 1. Compact V3 Function Map (`cjmeta_funcmap3`) & `MFuncDesc`
// =============================================================================
// Each `cjmeta_funcmap3` record is 8 bytes with ZERO link-time relocations
// (`CjFileMeta.h:62-66`, `CJMetadata.cpp:81-83, 640-656`):
//   `startRel`: signed 32-bit PC-relative offset from `&entry` to function `startPC`
//   `descRel`:  signed 32-bit PC-relative offset from `&entry` to `MFuncDesc`

public const FUNCDESC_FLAG_HAS_RETURN_POLL: UInt32 = 1u32
public const FUNCDESC_FLAG_PRECISE_STACK_PTR_MAP: UInt32 = 2u32
public const FUNCDESC_FLAG_MAY_HOLD_STACK_OUT_PTR: UInt32 = 4u32

public const FUNCDESC_RETURN_POLL_OFFSET_ELF: UIntNative = 28
public const FUNCDESC_RETURN_POLL_OFFSET_MACHO: UIntNative = 32

@C
public struct CompactFuncMapEntryV3 {
    public var startRel: Int32 = 0
    public var descRel: Int32 = 0

    public init(sRel: Int32, dRel: Int32) {
        this.startRel = sRel
        this.descRel = dRel
    }
}

// ELF/COFF `MFuncDesc` layout (`MFuncdesc.h:35-48`, `MFuncdesc.inline.h:25`, 32 bytes):
//   +0  stackMapRel: Int32 (`DataRefOffset32<Uptr>`)
//   +4  codeSize:    UInt32 (`.Lfunc_end - .Lfunc_begin`)
//   +8  nameOff:     UInt32
//   +12 dirOff:      UInt32
//   +16 fileOff:     UInt32
//   +20 dictOffsets: UInt32
//   +24 ehTableRel:  Int32 (`DataRefOffset32<Uptr>`)
//   +28 flags:       UInt32 (`returnPollFlag`)
@C
public struct MFuncDescELF {
    public var stackMapRel: Int32 = 0
    public var codeSize: UInt32 = 0u32
    public var nameOff: UInt32 = 0u32
    public var dirOff: UInt32 = 0u32
    public var fileOff: UInt32 = 0u32
    public var dictOffsets: UInt32 = 0u32
    public var ehTableRel: Int32 = 0
    public var returnPollFlag: UInt32 = 0u32
}

// Mach-O `MFuncDesc` layout (`MFuncdesc.h:41-47`, `CJMetadata.cpp:745-746`, 40 bytes):
//   +24 ehTableAddr: UInt64
//   +32 returnPollFlag: UInt32
//   +36 pad32: UInt32
@C
public struct MFuncDescMachO {
    public var stackMapRel: Int32 = 0
    public var codeSize: UInt32 = 0u32
    public var nameOff: UInt32 = 0u32
    public var dirOff: UInt32 = 0u32
    public var fileOff: UInt32 = 0u32
    public var dictOffsets: UInt32 = 0u32
    public var ehTableAddr: UInt64 = 0u64
    public var returnPollFlag: UInt32 = 0u32
    public var pad32: UInt32 = 0u32
}

// Resolves `DataRefOffset32<T>::GetDataRef()` (`Common/Dataref.h:20-34`):
// returns `0` when `relOffset == 0`, otherwise `fieldAddr + sign_extend(relOffset)`.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func resolveDataRef32(fieldAddr: UIntNative, relOffset: Int32): UIntNative {
    if (relOffset == 0i32) {
        return 0
    }
    return UIntNative(Int64(fieldAddr) + Int64(relOffset))
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func funcDescGetStackMapAddr(descPtr: CPointer<MFuncDescELF>): UIntNative {
    if (descPtr.isNull()) {
        return 0
    }
    let base = descPtr.toUIntNative()
    return resolveDataRef32(base, descPtr.read(0).stackMapRel)
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func funcDescGetEhTableAddrELF(descPtr: CPointer<MFuncDescELF>): UIntNative {
    if (descPtr.isNull()) {
        return 0
    }
    let base = descPtr.toUIntNative()
    return resolveDataRef32(base + 24, descPtr.read(0).ehTableRel)
}

@C
public struct ResolvedFuncRange {
    public var startPC: UIntNative = 0
    public var endPC: UIntNative = 0
    public var descAddr: UIntNative = 0

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isValid(): Bool {
        return startPC != 0 && endPC > startPC && descAddr != 0
    }
}

// Decodes one `CompactFuncMapEntryV3` (`ElfUnloadQuiescence.cpp:601-621, 1201-1209`).
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func decodeCompactFuncEntryV3(entryPtr: CPointer<CompactFuncMapEntryV3>): ResolvedFuncRange {
    var out = ResolvedFuncRange()
    if (entryPtr.isNull()) {
        return out
    }
    let entry = entryPtr.read(0)
    if (entry.startRel == 0i32 && entry.descRel == 0i32) {
        return out
    }
    let entryAddr = Int64(entryPtr.toUIntNative())
    let startPC = UIntNative(entryAddr + Int64(entry.startRel))
    let descAddr = UIntNative(entryAddr + Int64(entry.descRel))
    if (startPC == 0 || descAddr == 0) {
        return out
    }
    let codeSize = ptrFromAddr<UInt32>(descAddr + 4).read(0)
    if (codeSize == 0u32) {
        return out
    }
    let endPC = startPC + UIntNative(codeSize)
    if (endPC <= startPC) {
        return out
    }
    out.startPC = startPC
    out.endPC = endPC
    out.descAddr = descAddr
    return out
}

// Single-pass binary search over sorted `ResolvedFuncRange[0..count)`
// (`ElfUnloadQuiescence.cpp:662-701, 732-749`).
// When `isReturnAddr` is true (saved return PC on stack), searches `pc - 1` so a call at
// the end of a function or immediately before the next function resolves to the caller.
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func findFuncRangeByPC(
    ranges: CPointer<ResolvedFuncRange>,
    count: UInt32,
    pc: UIntNative,
    isReturnAddr: Bool
): ResolvedFuncRange {
    var miss = ResolvedFuncRange()
    if (ranges.isNull() || count == 0u32 || pc == 0) {
        return miss
    }
    let key: UIntNative = if (isReturnAddr) { pc - 1 } else { pc }
    let first = ranges.read(0)
    if (key < first.startPC) {
        return miss
    }
    // Upper-bound - 1: find last range with `range.startPC <= key`.
    var lo: UInt32 = 0u32
    var hi: UInt32 = count
    while (lo + 1u32 < hi) {
        let mid = lo + ((hi - lo) >> 1)
        let midEntry = ranges.read(Int64(mid))
        if (midEntry.startPC <= key) {
            lo = mid
        } else {
            hi = mid
        }
    }
    // Rewind to the first entry of a duplicate-`startPC` group (Mach-O uncoalesced COMDATs,
    // `ElfUnloadQuiescence.cpp:685, 695-700`).
    let groupStartPC = ranges.read(Int64(lo)).startPC
    while (lo > 0u32 && ranges.read(Int64(lo - 1u32)).startPC == groupStartPC) {
        lo -= 1u32
    }
    var idx = lo
    while (idx < count) {
        let cand = ranges.read(Int64(idx))
        if (cand.startPC != groupStartPC) {
            break
        }
        if (key >= cand.startPC && key < cand.endPC) {
            return cand
        }
        idx += 1u32
    }
    return miss
}

// =============================================================================
// 2. Bitstream Reader (`BitsManager`) & 4-Bit-Tagged `VarInt` (`StackMapTable.h:22-151`)
// =============================================================================

public const STACKMAP_FORMAT_PURE: UInt32 = 0u32
public const STACKMAP_COMPRESSED_BIT: UInt32 = 1u32
public const STACKMAP_OOP_SLOT_BIT: UInt32 = 2u32
public const STACKMAP_MAX_ROW_BITS: UInt32 = 1024u32
public const STACKMAP_MAX_SLOTS: UInt32 = 1048576u32

public const VARINT_TAG_LEN: UInt32 = 4u32
public const VARINT_MAX_INLINE_TAG: UInt32 = 11u32
public const VARINT_TAG_U8: UInt32 = 12u32
public const VARINT_TAG_U16: UInt32 = 13u32
public const VARINT_TAG_U24: UInt32 = 14u32
public const VARINT_TAG_U32: UInt32 = 15u32

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func stackMapIsCompressed(format: UInt32): Bool {
    return (format & STACKMAP_COMPRESSED_BIT) != 0u32
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func stackMapHasOopSlot(format: UInt32): Bool {
    return (format & STACKMAP_OOP_SLOT_BIT) != 0u32
}

// Value-type bitstream cursor (`BitsManager`, `StackMapTable.h:22-91`).
// `bitPos` is always maintained in `[0..7]`.
public struct BitsCursor {
    public var addr: CPointer<UInt8> = CPointer<UInt8>()
    public var bitPos: UInt32 = 0u32

    public init(ptr: CPointer<UInt8>, pos: UInt32) {
        let byteStep = pos >> 3
        this.addr = unsafe { ptr + Int64(byteStep) }
        this.bitPos = pos & 7u32
    }

    // Endian-neutral 5-byte little-endian pack (`BitsManager::ConnectBytesToU64`, `StackMapTable.h:75-84`).
    // Guarantees up to 32 payload bits can be extracted at any `bitPos` in `0..7` (`7 + 32 = 39 <= 40`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func connect5BytesLE(): UInt64 {
        let b0 = UInt64(addr.read(0))
        let b1 = UInt64(addr.read(1)) << 8
        let b2 = UInt64(addr.read(2)) << 16
        let b3 = UInt64(addr.read(3)) << 24
        let b4 = UInt64(addr.read(4)) << 32
        return b0 | b1 | b2 | b3 | b4
    }

    // Reads only the exact 1..5 bytes covering `[bitPos, bitPos + min(bitLen, 32))` so
    // short reads near the end of a stackmap section never over-read past the record.
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func readNeededBytesLE(bitLen: UInt32): UInt64 {
        if (bitLen == 0u32 || addr.isNull()) {
            return 0u64
        }
        let clamped = if (bitLen >= 32u32) { 32u32 } else { bitLen }
        let needBytes = ((bitPos & 7u32) + clamped + 7u32) >> 3
        var acc = UInt64(addr.read(0))
        if (needBytes >= 2u32) { acc |= UInt64(addr.read(1)) << 8 }
        if (needBytes >= 3u32) { acc |= UInt64(addr.read(2)) << 16 }
        if (needBytes >= 4u32) { acc |= UInt64(addr.read(3)) << 24 }
        if (needBytes >= 5u32) { acc |= UInt64(addr.read(4)) << 32 }
        return acc
    }

    // Reads `0..32` bits starting at `(addr, bitPos)` (`BitsManager::GetBits`, `StackMapTable.h:54-58`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getBits(bitLen: UInt32): UInt32 {
        if (bitLen == 0u32) {
            return 0u32
        }
        let shifted = readNeededBytesLE(bitLen) >> UInt64(bitPos & 7u32)
        if (bitLen >= 32u32) {
            return UInt32(shifted & 0xFFFF_FFFFu64)
        }
        let mask = (1u64 << UInt64(bitLen & 31u32)) - 1u64
        return UInt32(shifted & mask)
    }

    // Wide field reader up to 64 bits (`RegTable::GetActiveRegBits`, `StackMapTable.h:288-299`),
    // supporting x86_64 register bitmaps that include bit 16 (`RIP`) through bit 32 (`XMM15`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getBits64(bitLen: UInt32): UInt64 {
        if (bitLen <= 32u32) {
            return UInt64(getBits(bitLen))
        }
        let low = UInt64(getBits(32u32))
        let highLen = if (bitLen >= 64u32) { 32u32 } else { bitLen - 32u32 }
        let high = UInt64(next(32u32).getBits(highLen))
        return low | (high << 32)
    }

    // Advances cursor by a 64-bit bit offset without UInt32 wrap-around.
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func nextU64(bitsLen: UInt64): BitsCursor {
        let addrStep = bitsLen >> 3
        let bitStep = UInt32(bitsLen & 7u64)
        var nextAddr = unsafe { addr + Int64(addrStep) }
        var nextBitPos = bitPos + bitStep
        if (nextBitPos >= 8u32) {
            nextAddr = unsafe { nextAddr + 1 }
            nextBitPos -= 8u32
        }
        var out = BitsCursor(CPointer<UInt8>(), 0u32)
        out.addr = nextAddr
        out.bitPos = nextBitPos
        return out
    }

    // Advances cursor by `bitsLen` bits (`BitsManager::GetNext`, `StackMapTable.h:59-71`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func next(bitsLen: UInt32): BitsCursor {
        return nextU64(UInt64(bitsLen))
    }
}

public struct VarIntResult {
    public var value: UInt32 = 0u32
    public var bitLen: UInt32 = 4u32

    public init(v: UInt32, len: UInt32) {
        this.value = v
        this.bitLen = len
    }
}

// Decodes Cangjie StackMap `VarInt` (`StackMapTable.h:93-151`):
//   tag `0..11` -> `{tag, 4}`
//   tag `12`    -> `{u8,  12}`
//   tag `13`    -> `{u16, 20}`
//   tag `14`    -> `{u24, 28}`
//   tag `15`    -> `{u32, 36}`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func decodeVarInt(bits: BitsCursor): VarIntResult {
    let tag = bits.getBits(VARINT_TAG_LEN)
    if (tag <= VARINT_MAX_INLINE_TAG) {
        return VarIntResult(tag, VARINT_TAG_LEN)
    }
    let payload = bits.next(VARINT_TAG_LEN)
    if (tag == VARINT_TAG_U8) {
        return VarIntResult(payload.getBits(8u32), 12u32)
    }
    if (tag == VARINT_TAG_U16) {
        return VarIntResult(payload.getBits(16u32), 20u32)
    }
    if (tag == VARINT_TAG_U24) {
        return VarIntResult(payload.getBits(24u32), 28u32)
    }
    return VarIntResult(payload.getBits(32u32), 36u32)
}

// =============================================================================
// 3. `FramePrologue` & Zero-Alloc `PrologueRegStream` (`StackMapTable.h:227-269`)
// =============================================================================

public const AARCH64_CALLEE_SAVED_FP: UInt32 = 10u32
public const AARCH64_CALLEE_SAVED_LR: UInt32 = 11u32

// Platform-independent AArch64 callee-saved byte offset from `x29` (`AArch64FrameLayout.h:25-29`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func aarch64CalleeSavedByteOffset(regIdx: UInt32, slotOffset: UInt32, slotFactor: Int64): Int64 {
    let inFrameRecord = (regIdx == AARCH64_CALLEE_SAVED_FP) || (regIdx == AARCH64_CALLEE_SAVED_LR)
    let coef: Int64 = if (inFrameRecord) { 8 } else { slotFactor }
    return coef * Int64(slotOffset)
}

// Platform-independent AArch64 managed caller SP (`AArch64FrameLayout.h:32-36`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func aarch64ManagedCallerSP(fp: UIntNative, savedOutsideRecord: UInt32, savedBelowRecord: Bool): UIntNative {
    let savedAbove: UIntNative = if (savedBelowRecord) { 0 } else { UIntNative(savedOutsideRecord) }
    let evenSavedAbove = (savedAbove + 1) & (!UIntNative(1))
    return fp + 16 + evenSavedAbove * 8
}

public struct PrologueRegSave {
    public var valid: Bool = false
    public var regIdx: UInt32 = 0u32
    public var slotOffset: UInt32 = 0u32
}

// Streams `(regIdx, slotOffset)` entries directly from a function's `FramePrologue`
// bitstream without allocating `std::vector<U32> calleeSaved` / `offset`!
public struct PrologueRegStream {
    public var cursor: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var remainingBitmap: UInt32 = 0u32
    public var nextRegIdx: UInt32 = 0u32

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public mut unsafe func next(): PrologueRegSave {
        var out = PrologueRegSave()
        while (remainingBitmap != 0u32) {
            let bit = remainingBitmap & 1u32
            let reg = nextRegIdx
            remainingBitmap >>= 1
            nextRegIdx += 1u32
            if (bit != 0u32) {
                let off = decodeVarInt(cursor)
                cursor = cursor.next(off.bitLen)
                out.valid = true
                out.regIdx = reg
                out.slotOffset = off.value
                return out
            }
        }
        return out
    }
}

public struct FramePrologueView {
    public var frameSize: UInt32 = 0u32
    public var slotFormat: UInt32 = 0u32
    public var calleeSavedBitmap: UInt32 = 0u32
    public var savedRegCount: UInt32 = 0u32
    public var savedAboveFrameHead: UInt32 = 0u32
    public var regOffsetsCursor: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var nextTable: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(stackMapPtr: CPointer<UInt8>): FramePrologueView {
        var view = FramePrologueView()
        var cur = BitsCursor(stackMapPtr, 0u32)
        let fs = decodeVarInt(cur)
        cur = cur.next(fs.bitLen)
        let fmt = decodeVarInt(cur)
        cur = cur.next(fmt.bitLen)
        let bm = decodeVarInt(cur)
        cur = cur.next(bm.bitLen)

        view.frameSize = fs.value
        view.slotFormat = fmt.value
        view.calleeSavedBitmap = bm.value
        view.regOffsetsCursor = cur

        var mask = bm.value
        var count: UInt32 = 0u32
        var aboveHead: UInt32 = 0u32
        while (mask != 0u32) {
            if ((mask & 1u32) != 0u32) {
                let off = decodeVarInt(cur)
                cur = cur.next(off.bitLen)
                count += 1u32
                if (off.value > 1u32) {
                    aboveHead += 1u32
                }
            }
            mask >>= 1
        }
        view.savedRegCount = count
        view.savedAboveFrameHead = aboveHead
        view.nextTable = cur
        return view
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func regStream(): PrologueRegStream {
        var s = PrologueRegStream()
        s.cursor = regOffsetsCursor
        s.remainingBitmap = calleeSavedBitmap
        s.nextRegIdx = 0u32
        return s
    }
}

// =============================================================================
// 4. `StackMapTable` & L7 Single-Pass Binary Search `findRow` (`StackMapTable.h:490-731`)
// =============================================================================

public const STACKMAP_LOOKUP_FOUND: UInt8 = 0u8
public const STACKMAP_LOOKUP_ZERO_ENTRIES: UInt8 = 1u8
public const STACKMAP_LOOKUP_PC_MISS: UInt8 = 2u8

public const STACKMAP_PC_OFF_BITS: UInt32 = 32u32

public struct StackMapRow {
    public var status: UInt8 = STACKMAP_LOOKUP_PC_MISS
    public var row: UInt32 = 0u32

    public init(st: UInt8, r: UInt32) {
        this.status = st
        this.row = r
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isFound(): Bool {
        return status == STACKMAP_LOOKUP_FOUND
    }
}

public struct StackMapIdxSet {
    public var regIdx: UInt32 = 0u32
    public var slotIdx: UInt32 = 0u32
    public var lineNumIdx: UInt32 = 0u32
    public var derivedPtrIdx: UInt32 = 0u32
    public var stackRegIdx: UInt32 = 0u32
    public var stackSlotIdx: UInt32 = 0u32
    public var oopRegIdx: UInt32 = 0u32
    public var oopSlotIdx: UInt32 = 0u32
}

public struct StackMapTableView {
    public var recordNum: UInt32 = 0u32
    public var regBitsLen: UInt32 = 0u32
    public var slotBitsLen: UInt32 = 0u32
    public var lineNumBitsLen: UInt32 = 0u32
    public var derivePtrBitsLen: UInt32 = 0u32
    public var stackRegBitsLen: UInt32 = 0u32
    public var stackSlotBitsLen: UInt32 = 0u32
    public var oopRegBitsLen: UInt32 = 0u32
    public var oopSlotBitsLen: UInt32 = 0u32
    public var paddingBitsLen: UInt32 = 0u32
    public var mapFormat: UInt32 = 0u32
    public var hasStackPointerMap: Bool = false
    public var rowBitsLen: UInt32 = 0u32
    public var data: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var nextTable: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    // Decodes `StackMapTable::Init()` (`StackMapTable.h:616-647`) without heap or `VArray` traps.
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(
        tableBits: BitsCursor,
        format: UInt32,
        hasStackPointerMap: Bool
    ): StackMapTableView {
        var t = StackMapTableView()
        t.mapFormat = format
        t.hasStackPointerMap = hasStackPointerMap

        var cur = tableBits
        let c0 = decodeVarInt(cur); cur = cur.next(c0.bitLen); t.recordNum = c0.value
        let c1 = decodeVarInt(cur); cur = cur.next(c1.bitLen); t.regBitsLen = c1.value
        let c2 = decodeVarInt(cur); cur = cur.next(c2.bitLen); t.slotBitsLen = c2.value
        let c3 = decodeVarInt(cur); cur = cur.next(c3.bitLen); t.lineNumBitsLen = c3.value
        let c4 = decodeVarInt(cur); cur = cur.next(c4.bitLen); t.derivePtrBitsLen = c4.value

        var rowBits: UInt64 = UInt64(STACKMAP_PC_OFF_BITS) + UInt64(t.regBitsLen) + UInt64(t.slotBitsLen) +
            UInt64(t.lineNumBitsLen) + UInt64(t.derivePtrBitsLen)

        if (hasStackPointerMap) {
            let s0 = decodeVarInt(cur); cur = cur.next(s0.bitLen); t.stackRegBitsLen = s0.value
            let s1 = decodeVarInt(cur); cur = cur.next(s1.bitLen); t.stackSlotBitsLen = s1.value
            rowBits += UInt64(t.stackRegBitsLen) + UInt64(t.stackSlotBitsLen)
        }
        if (stackMapHasOopSlot(format)) {
            let o0 = decodeVarInt(cur); cur = cur.next(o0.bitLen); t.oopRegBitsLen = o0.value
            let o1 = decodeVarInt(cur); cur = cur.next(o1.bitLen); t.oopSlotBitsLen = o1.value
            rowBits += UInt64(t.oopRegBitsLen) + UInt64(t.oopSlotBitsLen)
        }
        let pad = decodeVarInt(cur); cur = cur.next(pad.bitLen); t.paddingBitsLen = pad.value

        t.data = cur.nextU64(UInt64(t.paddingBitsLen))
        if (rowBits > UInt64(STACKMAP_MAX_ROW_BITS)) {
            t.recordNum = 0u32
            t.rowBitsLen = 0u32
            t.nextTable = t.data
            return t
        }
        t.rowBitsLen = UInt32(rowBits)
        t.nextTable = t.data.nextU64(rowBits * UInt64(t.recordNum))
        return t
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func pcOffsetAt(row: UInt32): UInt32 {
        return data.nextU64(UInt64(row) * UInt64(rowBitsLen)).getBits(STACKMAP_PC_OFF_BITS)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func derivePtrIdxAt(row: UInt32): UInt32 {
        let skip = UInt64(row) * UInt64(rowBitsLen) + UInt64(STACKMAP_PC_OFF_BITS) +
            UInt64(regBitsLen) + UInt64(slotBitsLen) + UInt64(lineNumBitsLen)
        return data.nextU64(skip).getBits(derivePtrBitsLen)
    }

    // L7 Single-Pass Binary Search (`StackMapTable::FindRow`, `StackMapTable.h:532-567`,
    // commit `cd27e6a662`; HotSpot `OopMapSet::find_map_at_offset`, `oopMap.cpp:695-710`).
    // One search resolves both lookup status (`ZERO_ENTRIES`/`PC_MISS`/`FOUND`) and exact `row`.
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func findRow(startPC: UIntNative, framePC: UIntNative): StackMapRow {
        if (recordNum == 0u32) {
            return StackMapRow(STACKMAP_LOOKUP_ZERO_ENTRIES, 0u32)
        }
        if (framePC < startPC || (framePC - startPC) > 0xFFFF_FFFF) {
            return StackMapRow(STACKMAP_LOOKUP_PC_MISS, 0u32)
        }
        let targetPCOff = UInt32(framePC - startPC)
        var left: UInt32 = 0u32
        var right: UInt32 = recordNum - 1u32
        let leftPCOff = pcOffsetAt(left)
        let rightPCOff = pcOffsetAt(right)
        if (targetPCOff < leftPCOff || targetPCOff > rightPCOff) {
            return StackMapRow(STACKMAP_LOOKUP_PC_MISS, 0u32)
        }
        if (leftPCOff == targetPCOff) {
            return StackMapRow(STACKMAP_LOOKUP_FOUND, left)
        }
        if (rightPCOff == targetPCOff) {
            return StackMapRow(STACKMAP_LOOKUP_FOUND, right)
        }
        while (left <= right) {
            let mid = left + ((right - left) >> 1)
            let midPCOff = pcOffsetAt(mid)
            if (midPCOff == targetPCOff) {
                return StackMapRow(STACKMAP_LOOKUP_FOUND, mid)
            }
            if (midPCOff < targetPCOff) {
                left = mid + 1u32
            } else {
                // Guard unsigned underflow; `targetPCOff > leftPCOff` holds by entry check.
                if (mid == 0u32) {
                    break
                }
                right = mid - 1u32
            }
        }
        return StackMapRow(STACKMAP_LOOKUP_PC_MISS, 0u32)
    }

    // Decodes all 1-based table indices from an already resolved `row` (`StackMapTable.h:574, 608-615`).
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getIdxSetAtRow(row: UInt32): StackMapIdxSet {
        var out = StackMapIdxSet()
        var cur = data.nextU64(UInt64(row) * UInt64(rowBitsLen) + UInt64(STACKMAP_PC_OFF_BITS))
        out.regIdx = cur.getBits(regBitsLen); cur = cur.next(regBitsLen)
        out.slotIdx = cur.getBits(slotBitsLen); cur = cur.next(slotBitsLen)
        out.lineNumIdx = cur.getBits(lineNumBitsLen); cur = cur.next(lineNumBitsLen)
        out.derivedPtrIdx = cur.getBits(derivePtrBitsLen); cur = cur.next(derivePtrBitsLen)
        if (hasStackPointerMap) {
            out.stackRegIdx = cur.getBits(stackRegBitsLen); cur = cur.next(stackRegBitsLen)
            out.stackSlotIdx = cur.getBits(stackSlotBitsLen); cur = cur.next(stackSlotBitsLen)
        }
        if (stackMapHasOopSlot(mapFormat)) {
            out.oopRegIdx = cur.getBits(oopRegBitsLen); cur = cur.next(oopRegBitsLen)
            out.oopSlotIdx = cur.getBits(oopSlotBitsLen)
        }
        return out
    }

    // Counts derived-pointer rows starting at 1-based `currentStart` (`StackMapTable.h:588-605`),
    // stopping early as soon as `nextStart == currentStart + 1`.
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getDerivedPtrRows(currentStart: UInt32, totalDerivedRows: UInt32): UInt32 {
        if (currentStart == 0u32 || currentStart > totalDerivedRows || totalDerivedRows == 0xFFFF_FFFFu32) {
            return 0u32
        }
        var nextStart = totalDerivedRows + 1u32
        var r: UInt32 = 0u32
        while (r < recordNum) {
            let cand = derivePtrIdxAt(r)
            if (cand > currentStart && cand < nextStart) {
                nextStart = cand
                if (nextStart == currentStart + 1u32) {
                    break
                }
            }
            r += 1u32
        }
        return nextStart - currentStart
    }
}

// =============================================================================
// 5. `RegTable`, `SlotTableView`, `LineNumTable`, `DerivedPtrTable` &
//    L7 In-Place Zero-Allocation `StackSlotStream` (`DerivedPtr.h:20-77`)
// =============================================================================

public struct RegTableView {
    public var recordNum: UInt32 = 0u32
    public var bitsLen: UInt32 = 0u32
    public var data: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var nextTable: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(tableBits: BitsCursor): RegTableView {
        var t = RegTableView()
        var cur = tableBits
        let c0 = decodeVarInt(cur); cur = cur.next(c0.bitLen); t.recordNum = c0.value
        let c1 = decodeVarInt(cur); cur = cur.next(c1.bitLen); t.bitsLen = c1.value
        t.data = cur
        t.nextTable = cur.nextU64(UInt64(t.bitsLen) * UInt64(t.recordNum))
        return t
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getActiveRegBits(row: UInt32): UInt64 {
        return data.nextU64(UInt64(row) * UInt64(bitsLen)).getBits64(bitsLen)
    }
}

// Counts x86_64 register root slots (`StackMapX86.h:128-144`):
// bits `0..15` = GPRs RAX..R15 (1 slot each), bit `16` = RIP (skipped!), bits `17..32` = XMM0..XMM15 (2 slots each).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func countX86RegRootSlots(regBits: UInt64): UInt32 {
    var count: UInt32 = 0u32
    var gprs = regBits & 0xFFFFu64
    while (gprs != 0u64) {
        gprs = gprs & (gprs - 1u64)
        count += 1u32
    }
    // Bit 16 is RIP in X86Bit2Reg; XMM0..XMM15 occupy bits 17..32 (`StackMapX86.h:111-125`).
    var xmms = (regBits >> 17) & 0xFFFFu64
    while (xmms != 0u64) {
        xmms = xmms & (xmms - 1u64)
        count += 2u32
    }
    return count
}

// Borrowed slot-table row (`StackPtrSlotRow`, `DerivedPtr.h:20-62`).
// Walks plain 32-bit bitmaps and WAH (Word-Aligned Hybrid) 31-bit run/literal bitmaps
// directly from `cjmeta_stackmap` with ZERO heap allocation!
public struct BorrowedSlotRow {
    public var bitmap: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var width: UInt32 = 0u32
    public var baseOffset: Int32 = 0i32
    public var compressed: Bool = false

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func stream(fp: UIntNative, wordBytes: UIntNative): StackSlotStream {
        return StackSlotStream.fromRow(this, fp, wordBytes)
    }

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func countSlots(wordBytes: UIntNative): UInt32 {
        var s = stream(0x1000_0000, wordBytes)
        var n: UInt32 = 0u32
        while (s.nextSlotAddr() != 0) {
            n += 1u32
        }
        return n
    }
}

// Stateful `OopMapStream`-style value iterator over a `BorrowedSlotRow` (`DerivedPtr.h:28-61`).
// Slot address progression matches `StackPtrSlotRow::Visit` & `SlotRoot::VisitGCRoots`:
//   - Starts at `slot = fp + baseOffset` (`BYTES_PER_SLOT = -wordBytes`, `BIAS_COEF = 1`, `SlotRoot.h:168-173`).
//   - Plain mode: reads `min(remaining, 32)` literal bits; bit `i` marks `slot - i * wordBytes`,
//     then `slot -= length * wordBytes`.
//   - WAH compressed mode (`StackMapTable.h:394-441`, `DerivedPtr.h:34-59`):
//       * `1` + `min(remaining, 31)` literal bits -> bit `i` marks `slot - i * wordBytes`;
//         advances `slot -= length * wordBytes`.
//       * `0` + (if `remaining < 5` => padding stop) + `ones` (1b) + `VarInt(run)` (if `run == 0` => padding stop):
//         represents `count = run * 31` consecutive 1-bits (`ones == 1`) or 0-bits (`ones == 0`);
//         advances `slot -= count * wordBytes`.
public struct StackSlotStream {
    public var bits: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var slotCursor: UIntNative = 0
    public var wordBytes: UIntNative = 8
    public var remaining: UInt32 = 0u32
    public var compressed: Bool = false

    // Active literal chunk state (`curMask` low bits pending at `literalBaseSlot - curBitIdx * wordBytes`).
    public var literalBaseSlot: UIntNative = 0
    public var curMask: UInt32 = 0u32

    // Active WAH all-ones run state (`pendingOnesCount` slots starting at `onesCursor`, stepping `-wordBytes`).
    public var onesCursor: UIntNative = 0
    public var pendingOnesCount: UIntNative = 0
    public var budget: UInt32 = STACKMAP_MAX_SLOTS

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    public init() {}

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static func fromRow(row: BorrowedSlotRow, fp: UIntNative, wordBytes: UIntNative): StackSlotStream {
        var s = StackSlotStream()
        s.bits = row.bitmap
        s.slotCursor = UIntNative(Int64(fp) + Int64(row.baseOffset))
        s.wordBytes = wordBytes
        s.remaining = row.width
        s.compressed = row.compressed
        return s
    }

    // Returns the next stack root slot address, or `0` when all active slots have been visited.
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public mut unsafe func nextSlotAddr(): UIntNative {
        while (true) {
            if (curMask != 0u32) {
                let bitIdx = ctzU64(UInt64(curMask))
                curMask = curMask & (curMask - 1u32)
                return literalBaseSlot - UIntNative(bitIdx) * wordBytes
            }
            if (pendingOnesCount != 0) {
                let addr = onesCursor
                onesCursor = onesCursor - wordBytes
                pendingOnesCount = pendingOnesCount - 1
                return addr
            }
            if (remaining == 0u32) {
                return 0
            }
            if (compressed) {
                let isLiteral = bits.getBits(1u32) != 0u32
                bits = bits.next(1u32)
                remaining -= 1u32
                if (!isLiteral) {
                    if (remaining < 1u32 + VARINT_TAG_LEN) {
                        remaining = 0u32
                        return 0
                    }
                    let ones = bits.getBits(1u32) != 0u32
                    let run = decodeVarInt(bits.next(1u32))
                    let consumed = 1u32 + run.bitLen
                    if (run.value == 0u32 || consumed > remaining) {
                        remaining = 0u32
                        return 0
                    }
                    let count = UInt64(run.value) * 31u64
                    if (count > UInt64(budget)) {
                        remaining = 0u32
                        return 0
                    }
                    budget -= UInt32(count)
                    if (ones) {
                        onesCursor = slotCursor
                        pendingOnesCount = UIntNative(count)
                    }
                    slotCursor = slotCursor - UIntNative(count) * wordBytes
                    bits = bits.next(consumed)
                    remaining -= consumed
                    continue
                }
            }
            let maxChunk: UInt32 = if (compressed) { 31u32 } else { 32u32 }
            let length: UInt32 = if (remaining < maxChunk) { remaining } else { maxChunk }
            if (length == 0u32) {
                remaining = 0u32
                return 0
            }
            literalBaseSlot = slotCursor
            curMask = bits.getBits(length)
            slotCursor = slotCursor - UIntNative(length) * wordBytes
            bits = bits.next(length)
            remaining -= length
        }
        return 0
    }
}

public struct SlotTableView {
    public var recordNum: UInt32 = 0u32
    public var baseOffBitsLen: UInt32 = 0u32
    public var bitMapBitsLen: UInt32 = 0u32
    public var slotFormat: UInt32 = 0u32
    public var rowBitsLen: UInt32 = 0u32
    public var data: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var nextTable: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(tableBits: BitsCursor, format: UInt32): SlotTableView {
        var t = SlotTableView()
        t.slotFormat = format
        var cur = tableBits
        let c0 = decodeVarInt(cur); cur = cur.next(c0.bitLen); t.recordNum = c0.value
        let c1 = decodeVarInt(cur); cur = cur.next(c1.bitLen); t.baseOffBitsLen = c1.value
        let c2 = decodeVarInt(cur); cur = cur.next(c2.bitLen); t.bitMapBitsLen = c2.value
        let rowBits = UInt64(t.baseOffBitsLen) + UInt64(t.bitMapBitsLen)
        t.data = cur
        if (rowBits > 0xFFFF_FFFFu64) {
            t.recordNum = 0u32
            t.rowBitsLen = 0u32
            t.nextTable = cur
            return t
        }
        t.rowBitsLen = UInt32(rowBits)
        t.nextTable = cur.nextU64(UInt64(t.recordNum) * rowBits)
        return t
    }

    // Sign-extends 8-, 16-, or 32-bit `baseOffset` (`SlotTable::GetBaseOffset`, `StackMapTable.h:336-350`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getBaseOffset(row: UInt32): Int32 {
        let raw = data.nextU64(UInt64(row) * UInt64(rowBitsLen)).getBits(baseOffBitsLen)
        if (baseOffBitsLen == 8u32) {
            return Int32(Int8(UInt8(raw & 0xFFu32)))
        }
        if (baseOffBitsLen == 16u32) {
            return Int32(Int16(UInt16(raw & 0xFFFFu32)))
        }
        return Int32(raw)
    }

    // Borrows `row` (`0`-based) in place with ZERO heap allocation (`StackPtrSlotTable::GetRow`, `DerivedPtr.h:69-76`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getBorrowedRow(row: UInt32): BorrowedSlotRow {
        var r = BorrowedSlotRow()
        if (row >= recordNum) {
            return r
        }
        r.bitmap = data.nextU64(UInt64(row) * UInt64(rowBitsLen) + UInt64(baseOffBitsLen))
        r.width = bitMapBitsLen
        r.baseOffset = getBaseOffset(row)
        r.compressed = stackMapIsCompressed(slotFormat)
        return r
    }
}

public struct LineNumTableView {
    public var recordNum: UInt32 = 0u32
    public var lineNumBitsLen: UInt32 = 0u32
    public var data: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)
    public var nextTable: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(tableBits: BitsCursor): LineNumTableView {
        var t = LineNumTableView()
        var cur = tableBits
        let c0 = decodeVarInt(cur); cur = cur.next(c0.bitLen); t.recordNum = c0.value
        let c1 = decodeVarInt(cur); cur = cur.next(c1.bitLen); t.lineNumBitsLen = c1.value
        t.data = cur
        t.nextTable = cur.nextU64(UInt64(t.lineNumBitsLen) * UInt64(t.recordNum))
        return t
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getLineNumber(row: UInt32): UInt32 {
        return data.nextU64(UInt64(row) * UInt64(lineNumBitsLen)).getBits(lineNumBitsLen)
    }
}

public struct DerivedPtrPair {
    public var regIdx: UInt32 = 0u32
    public var slotIdx: UInt32 = 0u32
}

public struct DerivedPtrTableView {
    public var recordNum: UInt32 = 0u32
    public var regBitsLen: UInt32 = 0u32
    public var slotBitsLen: UInt32 = 0u32
    public var rowBitsLen: UInt32 = 0u32
    public var data: BitsCursor = BitsCursor(CPointer<UInt8>(), 0u32)

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func decode(tableBits: BitsCursor, regBits: UInt32, slotBits: UInt32): DerivedPtrTableView {
        var t = DerivedPtrTableView()
        let c0 = decodeVarInt(tableBits)
        t.recordNum = c0.value
        t.regBitsLen = regBits
        t.slotBitsLen = slotBits
        t.rowBitsLen = regBits + slotBits
        t.data = tableBits.next(c0.bitLen)
        return t
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func getPair(row: UInt32): DerivedPtrPair {
        var p = DerivedPtrPair()
        let rowBits = data.nextU64(UInt64(row) * UInt64(rowBitsLen))
        p.regIdx = rowBits.getBits(regBitsLen)
        p.slotIdx = rowBits.next(regBitsLen).getBits(slotBitsLen)
        return p
    }
}

// =============================================================================
// 6. Unified Single-Pass Zero-Allocation Frame StackMap Entry Decoder
//    (`StackMapBuilder::DecodeEntry`, `StackMap.h:379-406`, commit `cd27e6a662`)
// =============================================================================

public struct DecodedStackMapEntry {
    public var lookupStatus: UInt8 = STACKMAP_LOOKUP_PC_MISS
    public var row: UInt32 = 0u32
    public var prologue: FramePrologueView = FramePrologueView()
    public var indices: StackMapIdxSet = StackMapIdxSet()
    public var regs: RegTableView = RegTableView()
    public var slots: SlotTableView = SlotTableView()
    public var lines: LineNumTableView = LineNumTableView()
    public var derived: DerivedPtrTableView = DerivedPtrTableView()
    public var baseSlotRow: BorrowedSlotRow = BorrowedSlotRow()
    public var oopSlotRow: BorrowedSlotRow = BorrowedSlotRow()
    public var stackSlotRow: BorrowedSlotRow = BorrowedSlotRow()
    public var derivedPtrRows: UInt32 = 0u32

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isValid(): Bool {
        return lookupStatus == STACKMAP_LOOKUP_FOUND
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func baseRegBits(): UInt64 {
        if (indices.regIdx == 0u32) {
            return 0u64
        }
        return regs.getActiveRegBits(indices.regIdx - 1u32)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func oopRegBits(): UInt64 {
        if (indices.oopRegIdx == 0u32) {
            return 0u64
        }
        return regs.getActiveRegBits(indices.oopRegIdx - 1u32)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public unsafe func lineNumber(): UInt32 {
        if (indices.lineNumIdx == 0u32) {
            return 0u32
        }
        return lines.getLineNumber(indices.lineNumIdx - 1u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func decodeFrameEntryInPlace(
    stackMapPtr: CPointer<UInt8>,
    startPC: UIntNative,
    framePC: UIntNative,
    hasStackPointerMap: Bool,
    countDerivedRows: Bool
): DecodedStackMapEntry {
    var entry = DecodedStackMapEntry()
    if (stackMapPtr.isNull()) {
        return entry
    }
    let prologue = FramePrologueView.decode(stackMapPtr)
    entry.prologue = prologue
    let frames = StackMapTableView.decode(prologue.nextTable, prologue.slotFormat, hasStackPointerMap)
    let found = frames.findRow(startPC, framePC)
    entry.lookupStatus = found.status
    entry.row = found.row
    if (!found.isFound()) {
        return entry
    }
    let idx = frames.getIdxSetAtRow(found.row)
    entry.indices = idx
    entry.regs = RegTableView.decode(frames.nextTable)
    entry.slots = SlotTableView.decode(entry.regs.nextTable, prologue.slotFormat)
    entry.lines = LineNumTableView.decode(entry.slots.nextTable)
    entry.derived = DerivedPtrTableView.decode(entry.lines.nextTable, frames.regBitsLen, frames.slotBitsLen)

    if (idx.slotIdx != 0u32) {
        entry.baseSlotRow = entry.slots.getBorrowedRow(idx.slotIdx - 1u32)
    }
    if (idx.oopSlotIdx != 0u32) {
        entry.oopSlotRow = entry.slots.getBorrowedRow(idx.oopSlotIdx - 1u32)
    }
    if (idx.stackSlotIdx != 0u32) {
        entry.stackSlotRow = entry.slots.getBorrowedRow(idx.stackSlotIdx - 1u32)
    }
    if (countDerivedRows && idx.derivedPtrIdx != 0u32) {
        entry.derivedPtrRows = frames.getDerivedPtrRows(idx.derivedPtrIdx, entry.derived.recordNum)
    }
    return entry
}

// =============================================================================
// 7. Freestanding Pure-Cangjie StackMap Entrypoints (Zero `.ti` Struct Methods)
// =============================================================================
// Used directly by `libcangjie-runtime.so` (`EhFrameInfo.h:RestoreToCallerContext`
// and `StackMetadataHelper.cpp:GetLineNumber`) under `--freestanding -O2` with
// zero heap vector allocations and zero TypeInfo metadata dependencies.

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
func smReadBits(base: CPointer<UInt8>, bitCursor: UInt64, bitLen: UInt32): UInt32 {
    if (bitLen == 0u32 || base.isNull()) {
        return 0u32
    }
    let clamped = if (bitLen >= 32u32) { 32u32 } else { bitLen }
    let p = unsafe { base + Int64(bitCursor >> 3) }
    let pos = bitCursor & 7u64
    let needBytes = (pos + UInt64(clamped) + 7u64) >> 3
    var pack = unsafe { UInt64(p.read(0)) }
    if (needBytes >= 2u64) { pack |= unsafe { UInt64(p.read(1)) << 8 } }
    if (needBytes >= 3u64) { pack |= unsafe { UInt64(p.read(2)) << 16 } }
    if (needBytes >= 4u64) { pack |= unsafe { UInt64(p.read(3)) << 24 } }
    if (needBytes >= 5u64) { pack |= unsafe { UInt64(p.read(4)) << 32 } }
    let shifted = pack >> pos
    if (bitLen >= 32u32) {
        return UInt32(shifted & 0xFFFF_FFFFu64)
    }
    return UInt32(shifted & ((1u64 << UInt64(bitLen & 31u32)) - 1u64))
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
func smVarIntValue(base: CPointer<UInt8>, bitCursor: UInt64): UInt32 {
    let tag = smReadBits(base, bitCursor, VARINT_TAG_LEN)
    if (tag <= VARINT_MAX_INLINE_TAG) {
        return tag
    }
    let p = bitCursor + UInt64(VARINT_TAG_LEN)
    if (tag == VARINT_TAG_U8) {
        return smReadBits(base, p, 8u32)
    }
    if (tag == VARINT_TAG_U16) {
        return smReadBits(base, p, 16u32)
    }
    if (tag == VARINT_TAG_U24) {
        return smReadBits(base, p, 24u32)
    }
    return smReadBits(base, p, 32u32)
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
func smVarIntBitLen(base: CPointer<UInt8>, bitCursor: UInt64): UInt64 {
    let tag = smReadBits(base, bitCursor, VARINT_TAG_LEN)
    if (tag <= VARINT_MAX_INLINE_TAG) {
        return 4u64
    }
    if (tag == VARINT_TAG_U8) {
        return 12u64
    }
    if (tag == VARINT_TAG_U16) {
        return 20u64
    }
    if (tag == VARINT_TAG_U24) {
        return 28u64
    }
    return 36u64
}

// Decodes the `frameSize` varint from `FramePrologue` (`StackMapTable.h:227-234`).
// On Windows x86_64, LLVM sets `%rbp = %rsp + FrameOffset` inside the frame, so the
// canonical FrameAddress (`[saved_rbp, return_pc]`) sits at `winRbp + frameSize`
// (`os/Windows/UnwindWin.cpp:105,163`).
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func rtStackMapDecodeFrameSize(stackMapPtr: CPointer<UInt8>): UInt32 {
    if (stackMapPtr.isNull()) {
        return 0u32
    }
    return smVarIntValue(stackMapPtr, 0u64)
}

// Decodes `FramePrologue` (`StackMapTable.h:227-269`, `EhFrameInfo.h:117-121`)
// directly into caller stack arrays `outRegIdx[0..n)` and `outSlotOff[0..n)`
// without allocating `std::vector<uint32_t>` during exception stack unwinding.
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func rtStackMapDecodePrologue(
    stackMapPtr: CPointer<UInt8>,
    outRegIdx: CPointer<UInt32>,
    outSlotOff: CPointer<UInt32>,
    cap: UInt32
): UInt32 {
    if (stackMapPtr.isNull()) {
        return 0u32
    }
    var cur: UInt64 = 0u64
    cur += smVarIntBitLen(stackMapPtr, cur) // frameSize
    cur += smVarIntBitLen(stackMapPtr, cur) // slotFormat
    let bm = smVarIntValue(stackMapPtr, cur)
    cur += smVarIntBitLen(stackMapPtr, cur) // calleeSavedBitmap

    var mask = bm
    var regIdx: UInt32 = 0u32
    var count: UInt32 = 0u32
    while (mask != 0u32) {
        if ((mask & 1u32) != 0u32) {
            let off = smVarIntValue(stackMapPtr, cur)
            cur += smVarIntBitLen(stackMapPtr, cur)
            if (count < cap) {
                if (!outRegIdx.isNull()) {
                    outRegIdx.write(Int64(count), regIdx)
                }
                if (!outSlotOff.isNull()) {
                    outSlotOff.write(Int64(count), off)
                }
            }
            count += 1u32
        }
        mask >>= 1
        regIdx += 1u32
    }
    return if (count <= cap) { count } else { cap }
}

// Decodes the source line number for `(startPC, framePC)` directly from a function's
// `cjmeta_stackmap` bitstream (`StackMetadataHelper::GetLineNumber`, `StackMetadataHelper.cpp:16-28`).
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func rtStackMapDecodeLineNum(
    stackMapPtr: CPointer<UInt8>,
    startPC: UIntNative,
    framePC: UIntNative,
    hasStackPointerMap: Bool
): UInt32 {
    if (stackMapPtr.isNull() || framePC < startPC || (framePC - startPC) > 0xFFFF_FFFF) {
        return 0u32
    }
    var cur: UInt64 = 0u64
    cur += smVarIntBitLen(stackMapPtr, cur) // frameSize
    let slotFormat = smVarIntValue(stackMapPtr, cur)
    cur += smVarIntBitLen(stackMapPtr, cur)
    var mask = smVarIntValue(stackMapPtr, cur)
    cur += smVarIntBitLen(stackMapPtr, cur)
    while (mask != 0u32) {
        if ((mask & 1u32) != 0u32) {
            cur += smVarIntBitLen(stackMapPtr, cur)
        }
        mask >>= 1
    }

    // `StackMapTable::Init()` (`StackMapTable.h:616-647`)
    let recordNum = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
    if (recordNum == 0u32) {
        return 0u32
    }
    let regBitsLen = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
    let slotBitsLen = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
    let lineNumBitsLen = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
    let derivePtrBitsLen = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)

    var rowBits: UInt64 = UInt64(STACKMAP_PC_OFF_BITS) + UInt64(regBitsLen) + UInt64(slotBitsLen) +
        UInt64(lineNumBitsLen) + UInt64(derivePtrBitsLen)
    if (hasStackPointerMap) {
        let s0 = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
        let s1 = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
        rowBits += UInt64(s0) + UInt64(s1)
    }
    if (stackMapHasOopSlot(slotFormat)) {
        let o0 = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
        let o1 = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
        rowBits += UInt64(o0) + UInt64(o1)
    }
    let padBits = smVarIntValue(stackMapPtr, cur); cur += smVarIntBitLen(stackMapPtr, cur)
    if (rowBits > UInt64(STACKMAP_MAX_ROW_BITS)) {
        return 0u32
    }
    let framesData = cur + UInt64(padBits)

    // L7 single-pass binary search (`StackMapTable::FindRow`, `StackMapTable.h:532-567`)
    let targetOff = UInt32(framePC - startPC)
    var left: UInt32 = 0u32
    var right: UInt32 = recordNum - 1u32
    let leftOff = smReadBits(stackMapPtr, framesData, STACKMAP_PC_OFF_BITS)
    let rightOff = smReadBits(stackMapPtr, framesData + UInt64(right) * rowBits, STACKMAP_PC_OFF_BITS)
    if (targetOff < leftOff || targetOff > rightOff) {
        return 0u32
    }
    var found = false
    var foundRow: UInt32 = 0u32
    if (leftOff == targetOff) {
        found = true
        foundRow = left
    } else if (rightOff == targetOff) {
        found = true
        foundRow = right
    } else {
        while (left <= right) {
            let mid = left + ((right - left) >> 1)
            let midOff = smReadBits(stackMapPtr, framesData + UInt64(mid) * rowBits, STACKMAP_PC_OFF_BITS)
            if (midOff == targetOff) {
                found = true
                foundRow = mid
                break
            }
            if (midOff < targetOff) {
                left = mid + 1u32
            } else {
                if (mid == 0u32) {
                    break
                }
                right = mid - 1u32
            }
        }
    }
    if (!found || lineNumBitsLen == 0u32) {
        return 0u32
    }

    let lineIdxPos = framesData + UInt64(foundRow) * rowBits + UInt64(STACKMAP_PC_OFF_BITS) +
        UInt64(regBitsLen) + UInt64(slotBitsLen)
    let lineNumIdx = smReadBits(stackMapPtr, lineIdxPos, lineNumBitsLen)
    if (lineNumIdx == 0u32) {
        return 0u32
    }

    // Advance past `StackMapTable`, `RegTable`, and `SlotTable` to `LineNumTable`.
    var tCur = framesData + rowBits * UInt64(recordNum)
    let regRecs = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    let regRowBits = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    tCur += UInt64(regRecs) * UInt64(regRowBits)

    let slotRecs = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    let baseOffBits = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    let bitMapBits = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    tCur += UInt64(slotRecs) * (UInt64(baseOffBits) + UInt64(bitMapBits))

    let lineRecs = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    let lineBits = smVarIntValue(stackMapPtr, tCur); tCur += smVarIntBitLen(stackMapPtr, tCur)
    if (lineNumIdx > lineRecs || lineBits == 0u32) {
        return 0u32
    }
    return smReadBits(stackMapPtr, tCur + UInt64(lineNumIdx - 1u32) * UInt64(lineBits), lineBits)
}
