// Layer 1c (`rt_loader`) — `CJFileHeaderV2` metadata header decoder.
//
// Byte-exact mirror of the C++ loader ABI:
//   - `Loader/BinaryFile/CjFile/CjFileMeta.h:13-66`  (`CFileTable`, magic/version, `CJFileHeaderV2`,
//      `CJ_HEADER_FLAG_*`, `CompactFuncMapEntryV3`)
//   - `arch/x86_64_linux/Cjstart.S:79-100`            (`cjmeta_header` emission order: sdk_version,
//      19 tables in `CFileTable` order, then trailing slot0=`cjmeta_funcmap`, slot1=`cjmeta_funcmap3`)
//   - `Loader/BinaryFile/CjFile/CjFile.cpp:18-30`     (`ReadGCFlags`, `RangeSize`)
//   - `Loader/ElfUnloadQuiescence.cpp:1157-1212`      (`ReadFunctionMapSlot`, `ValidFunctionMap`)
//
// Every function here is a pure read of linker-emitted, already-relocated metadata: no heap,
// no locks, no syscalls.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU32, rawWriteU64}

// `CjFileMeta.h:37-38`
public const CJ_METADATA_MAGIC: UInt32 = 0x12345678u32
public const CJ_METADATA_VERSION_V2: UInt32 = 0x80000001u32

// `CjFileMeta.h:13-35` (`enum CFileTable`)
public const CJ_TABLE_FUNC_DESC: Int64 = 0
public const CJ_TABLE_GLOBAL_INIT_FUNC: Int64 = 1
public const CJ_TABLE_STRING_POOL_DICT: Int64 = 2
public const CJ_TABLE_STRING_POOL: Int64 = 3
public const CJ_TABLE_STACK_MAP: Int64 = 4
public const CJ_TABLE_GC_TIB: Int64 = 5
public const CJ_TABLE_GC_ROOT: Int64 = 6
public const CJ_TABLE_TYPE_TEMPLATE: Int64 = 7
public const CJ_TABLE_TYPE_INFO: Int64 = 8
public const CJ_TABLE_TYPE_FIELDS: Int64 = 9
public const CJ_TABLE_EXTENSION_DATA: Int64 = 10
public const CJ_TABLE_INNER_TYPE_EXTENSIONS: Int64 = 11
public const CJ_TABLE_OUTER_TYPE_EXTENSIONS: Int64 = 12
public const CJ_TABLE_STATIC_GI: Int64 = 13
public const CJ_TABLE_GC_FLAGS: Int64 = 14
public const CJ_TABLE_PACKINFO: Int64 = 15
public const CJ_TABLE_REFLECT_GV: Int64 = 16
public const CJ_TABLE_REFLECT_GI: Int64 = 17
public const CJ_TABLE_TYPE_EXT: Int64 = 18
public const CJ_TABLE_COUNT: Int64 = 19

// `CjFileMeta.h:58-59`
public const CJ_HEADER_FLAG_MANAGED_CODE_MAP: UInt64 = 1u64
public const CJ_HEADER_FLAG_COMPACT_FUNC_MAP: UInt64 = 2u64

// `CJFileHeaderV2` field offsets (`CjFileMeta.h:47-70` static_asserts).
public const CJ_HDR_OFF_MAGIC: UInt64 = 0u64
public const CJ_HDR_OFF_VERSION: UInt64 = 4u64
public const CJ_HDR_OFF_FLAGS: UInt64 = 8u64
public const CJ_HDR_OFF_SDK_VERSION: UInt64 = 16u64
public const CJ_HDR_OFF_TABLES: UInt64 = 32u64
public const CJ_TABLE_RANGE_BYTES: UInt64 = 16u64
// sizeof(CJFileHeaderV2) = 32 + 19 * 16 = 336; trailing function-map slots follow it.
public const CJ_HDR_SIZE_V2: UInt64 = 336u64
public const CJ_FUNC_MAP_SLOT_LEGACY: Int64 = 0
public const CJ_FUNC_MAP_SLOT_COMPACT: Int64 = 1

// Legacy (`ImageAddressMap::Function`) record = { startPC: Uptr, descriptor: Uptr }.
public const CJ_FUNC_MAP_LEGACY_ENTRY_BYTES: UInt64 = 16u64
// `CompactFuncMapEntryV3` = { I32 startRel, I32 descRel }, alignas(8).
public const CJ_FUNC_MAP_COMPACT_ENTRY_BYTES: UInt64 = 8u64

@C
public struct CjTableRange {
    public var begin: UInt64 = 0u64
    public var end: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func make(b: UInt64, e: UInt64): CjTableRange {
        var r = CjTableRange()
        r.begin = b
        r.end = e
        return r
    }

    // `CjFile.cpp:25-28` (`RangeSize`): empty when begin == 0 or end <= begin.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func size(): UInt64 {
        if (begin != 0u64 && end > begin) {
            return end - begin
        }
        return 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func contains(addr: UInt64): Bool {
        return begin != 0u64 && begin <= addr && addr < end
    }
}

// `CJGCFlagsTable` (`CjFileMeta.h:118-123`).
@C
public struct CjGcFlags {
    public var withSafepoint: UInt8 = 0u8
    public var withBarrier: UInt8 = 0u8
    public var hasStackPointerMap: UInt8 = 0u8
    public var stackGrowConfig: UInt8 = 0u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderMagic(hdr: UInt64): UInt32 {
    return rawReadU32(hdr + CJ_HDR_OFF_MAGIC)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderVersion(hdr: UInt64): UInt32 {
    return rawReadU32(hdr + CJ_HDR_OFF_VERSION)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderFlags(hdr: UInt64): UInt64 {
    return rawReadU64(hdr + CJ_HDR_OFF_FLAGS)
}

// `CjFile.cpp:171-175` (`LoadCJFileMeta` probe).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderIsValid(hdr: UInt64): Bool {
    if (hdr == 0u64 || (hdr & 7u64) != 0u64) {
        return false
    }
    return cjHeaderMagic(hdr) == CJ_METADATA_MAGIC && cjHeaderVersion(hdr) == CJ_METADATA_VERSION_V2
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderSdkVersion(hdr: UInt64): CjTableRange {
    let p = hdr + CJ_HDR_OFF_SDK_VERSION
    return CjTableRange.make(rawReadU64(p), rawReadU64(p + 8u64))
}

// Returns an empty range for an out-of-range table index (never reads past the header).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderTable(hdr: UInt64, idx: Int64): CjTableRange {
    if (idx < 0 || idx >= CJ_TABLE_COUNT) {
        return CjTableRange()
    }
    let p = hdr + CJ_HDR_OFF_TABLES + UInt64(idx) * CJ_TABLE_RANGE_BYTES
    return CjTableRange.make(rawReadU64(p), rawReadU64(p + 8u64))
}

// `ElfUnloadQuiescence.cpp:1157-1165` + `:1180-1187`: slot N is only meaningful when its header
// flag bit is advertised; otherwise the slot is treated as absent.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderFuncMapSlot(hdr: UInt64, slot: Int64): CjTableRange {
    let flags = cjHeaderFlags(hdr)
    if (slot == CJ_FUNC_MAP_SLOT_LEGACY && (flags & CJ_HEADER_FLAG_MANAGED_CODE_MAP) == 0u64) {
        return CjTableRange()
    }
    if (slot == CJ_FUNC_MAP_SLOT_COMPACT && (flags & CJ_HEADER_FLAG_COMPACT_FUNC_MAP) == 0u64) {
        return CjTableRange()
    }
    if (slot != CJ_FUNC_MAP_SLOT_LEGACY && slot != CJ_FUNC_MAP_SLOT_COMPACT) {
        return CjTableRange()
    }
    let p = hdr + CJ_HDR_SIZE_V2 + UInt64(slot) * CJ_TABLE_RANGE_BYTES
    return CjTableRange.make(rawReadU64(p), rawReadU64(p + 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjHeaderFuncMapBegin(hdr: UInt64, slot: Int64): UInt64 {
    if (hdr == 0u64) {
        return 0u64
    }
    let flags = cjHeaderFlags(hdr)
    if (slot == CJ_FUNC_MAP_SLOT_LEGACY && (flags & CJ_HEADER_FLAG_MANAGED_CODE_MAP) == 0u64) {
        return 0u64
    }
    if (slot == CJ_FUNC_MAP_SLOT_COMPACT && (flags & CJ_HEADER_FLAG_COMPACT_FUNC_MAP) == 0u64) {
        return 0u64
    }
    if (slot != CJ_FUNC_MAP_SLOT_LEGACY && slot != CJ_FUNC_MAP_SLOT_COMPACT) {
        return 0u64
    }
    return rawReadU64(hdr + CJ_HDR_SIZE_V2 + UInt64(slot) * CJ_TABLE_RANGE_BYTES)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjHeaderFuncMapEnd(hdr: UInt64, slot: Int64): UInt64 {
    if (hdr == 0u64) {
        return 0u64
    }
    let flags = cjHeaderFlags(hdr)
    if (slot == CJ_FUNC_MAP_SLOT_LEGACY && (flags & CJ_HEADER_FLAG_MANAGED_CODE_MAP) == 0u64) {
        return 0u64
    }
    if (slot == CJ_FUNC_MAP_SLOT_COMPACT && (flags & CJ_HEADER_FLAG_COMPACT_FUNC_MAP) == 0u64) {
        return 0u64
    }
    if (slot != CJ_FUNC_MAP_SLOT_LEGACY && slot != CJ_FUNC_MAP_SLOT_COMPACT) {
        return 0u64
    }
    return rawReadU64(hdr + CJ_HDR_SIZE_V2 + UInt64(slot) * CJ_TABLE_RANGE_BYTES + 8u64)
}

// `ElfUnloadQuiescence.cpp:1167-1172` (`ValidFunctionMap<Entry>`), minus the image-containment
// check, which the registry performs against the image's own metadata ranges.
// Uses power-of-2 bitmasks (`entryBytes` is 8 or 16, `entryAlign` is 8) to avoid runtime `%`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFuncMapIsValid(r: CjTableRange, entryBytes: UInt64, entryAlign: UInt64): Bool {
    if (r.begin == 0u64 || r.end <= r.begin || entryBytes == 0u64 || entryAlign == 0u64) {
        return false
    }
    let alignMask = entryAlign - 1u64
    let sizeMask = entryBytes - 1u64
    return (entryAlign & alignMask) == 0u64 && (entryBytes & sizeMask) == 0u64 &&
        (r.begin & alignMask) == 0u64 && ((r.end - r.begin) & sizeMask) == 0u64
}

// `CjFile.cpp:18-24` (`ReadGCFlags`): all-zero when the table is absent or truncated.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderGcFlags(hdr: UInt64): CjGcFlags {
    var f = CjGcFlags()
    let r = cjHeaderTable(hdr, CJ_TABLE_GC_FLAGS)
    if (r.size() < 4u64) {
        return f
    }
    f.withSafepoint = rawReadU8(r.begin)
    f.withBarrier = rawReadU8(r.begin + 1u64)
    f.hasStackPointerMap = rawReadU8(r.begin + 2u64)
    f.stackGrowConfig = rawReadU8(r.begin + 3u64)
    return f
}

// `CjFile.cpp:176-196`: the C++ loader treats any of these as fatal for the image.
public const CJ_GCFLAGS_OK: Int32 = 0i32
public const CJ_GCFLAGS_ERR_NO_SAFEPOINT_OR_BARRIER: Int32 = 1i32
public const CJ_GCFLAGS_ERR_BAD_STACK_PTR_MAP: Int32 = 2i32
public const CJ_GCFLAGS_ERR_BAD_STACK_GROW: Int32 = 3i32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjGcFlagsCheck(f: CjGcFlags): Int32 {
    if (f.withSafepoint != 1u8 || f.withBarrier != 1u8) {
        return CJ_GCFLAGS_ERR_NO_SAFEPOINT_OR_BARRIER
    }
    if (f.hasStackPointerMap > 1u8) {
        return CJ_GCFLAGS_ERR_BAD_STACK_PTR_MAP
    }
    if (f.stackGrowConfig > 1u8) {
        return CJ_GCFLAGS_ERR_BAD_STACK_GROW
    }
    return CJ_GCFLAGS_OK
}

// Decodes one `CompactFuncMapEntryV3` at `entryAddr` into absolute `(startPC, descriptor)`.
// Both displacements are signed and relative to the record itself (`CjFileMeta.h:61-65`,
// `ElfUnloadQuiescence.cpp:1201-1207`). Returns (0, 0) for the all-zero padding record.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjCompactFuncMapDecode(entryAddr: UInt64): CjTableRange {
    let startRel = Int64(Int32(rawReadU32(entryAddr)))
    let descRel = Int64(Int32(rawReadU32(entryAddr + 4u64)))
    if (startRel == 0 && descRel == 0) {
        return CjTableRange()
    }
    return CjTableRange.make(entryAddr + UInt64(startRel), entryAddr + UInt64(descRel))
}

// ---------------------------------------------------------------------------
// Scalar-Register Freestanding Leaf Queries for `CjFile.cpp`
// (Zero struct-return / `.ti` dependencies across x86_64 and AArch64)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderTableBegin(hdr: UInt64, idx: Int64): UInt64 {
    if (hdr == 0u64 || idx < 0 || idx >= CJ_TABLE_COUNT) {
        return 0u64
    }
    return rawReadU64(hdr + CJ_HDR_OFF_TABLES + UInt64(idx) * CJ_TABLE_RANGE_BYTES)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderTableSize(hdr: UInt64, idx: Int64): UInt32 {
    if (hdr == 0u64 || idx < 0 || idx >= CJ_TABLE_COUNT) {
        return 0u32
    }
    let p = hdr + CJ_HDR_OFF_TABLES + UInt64(idx) * CJ_TABLE_RANGE_BYTES
    let b = rawReadU64(p)
    let e = rawReadU64(p + 8u64)
    if (b != 0u64 && e > b) {
        return UInt32(e - b)
    }
    return 0u32
}

// Packs `CJGCFlagsTable` (`CjFile.cpp:18-25`) into a single 32-bit word:
//   bits [0..7]   = withSafepoint
//   bits [8..15]  = withBarrier
//   bits [16..23] = hasStackPointerMap
//   bits [24..31] = stackGrowConfig
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderReadGcFlagsPacked(hdr: UInt64): UInt32 {
    let b = cjHeaderTableBegin(hdr, CJ_TABLE_GC_FLAGS)
    let sz = cjHeaderTableSize(hdr, CJ_TABLE_GC_FLAGS)
    if (b == 0u64 || sz < 4u32) {
        return 0u32
    }
    return UInt32(rawReadU8(b)) |
        (UInt32(rawReadU8(b + 1u64)) << 8) |
        (UInt32(rawReadU8(b + 2u64)) << 16) |
        (UInt32(rawReadU8(b + 3u64)) << 24)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderValidateGcFlags(hdr: UInt64): Int32 {
    let packed = cjHeaderReadGcFlagsPacked(hdr)
    let withSafepoint = UInt8(packed & 0xFFu32)
    let withBarrier = UInt8((packed >> 8) & 0xFFu32)
    let hasStackPointerMap = UInt8((packed >> 16) & 0xFFu32)
    let stackGrowConfig = UInt8((packed >> 24) & 0xFFu32)
    if (withSafepoint != 1u8 || withBarrier != 1u8) {
        return CJ_GCFLAGS_ERR_NO_SAFEPOINT_OR_BARRIER
    }
    if (hasStackPointerMap > 1u8) {
        return CJ_GCFLAGS_ERR_BAD_STACK_PTR_MAP
    }
    if (stackGrowConfig > 1u8) {
        return CJ_GCFLAGS_ERR_BAD_STACK_GROW
    }
    return CJ_GCFLAGS_OK
}

// `CjFile.cpp:233-243` (`CJFile::GetSDKVersion`): returns the NUL-terminated SDK
// version pointer stored at `*header->sdkVersion.begin`, or null if absent/invalid.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjHeaderSdkVersionCStr(hdr: UInt64): CPointer<UInt8> {
    if (!cjHeaderIsValid(hdr)) {
        return CPointer<UInt8>()
    }
    let p = hdr + CJ_HDR_OFF_SDK_VERSION
    let b = rawReadU64(p)
    let e = rawReadU64(p + 8u64)
    if (b == 0u64 || e <= b || (e - b) < 8u64) {
        return CPointer<UInt8>()
    }
    let cstrAddr = rawReadU64(b)
    if (cstrAddr == 0u64) {
        return CPointer<UInt8>()
    }
    return unsafe { CPointer<UInt8>() + Int64(cstrAddr) }
}

// `CJFileMeta` (`CjFileMeta.h`): `{ U32 totalSize; T* basePtr }` per table, then flags, package info,
// GC roots and type extensions. Offsets are locked by `static_assert` in `CjFile.cpp`.
const CJ_META_OFF_STACK_MAP: UInt64 = 0u64
const CJ_META_OFF_TYPE_INFO: UInt64 = 16u64
const CJ_META_OFF_FUNC_DESC: UInt64 = 32u64
const CJ_META_OFF_GLOBAL_INIT_FUNC: UInt64 = 48u64
const CJ_META_OFF_GC_TIB: UInt64 = 64u64
const CJ_META_OFF_EXTENSION_DATA: UInt64 = 80u64
const CJ_META_OFF_INNER_TY_EXTENSION: UInt64 = 96u64
const CJ_META_OFF_OUTER_TY_EXTENSION: UInt64 = 112u64
const CJ_META_OFF_STATIC_GI: UInt64 = 128u64
const CJ_META_OFF_GC_FLAGS: UInt64 = 144u64
const CJ_META_OFF_PACKAGE_INFO: UInt64 = 152u64
const CJ_META_OFF_GC_ROOTS_ADDR: UInt64 = 168u64
const CJ_META_OFF_GC_ROOT_SIZE: UInt64 = 176u64
const CJ_META_OFF_TYPE_EXT: UInt64 = 184u64
const CJ_META_TABLE_OFF_BASE: UInt64 = 8u64
const CJ_GC_ROOT_BYTES: UInt32 = 8u32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func cjFileMetaPutTable(hdr: UInt64, idx: Int64, dst: UInt64): Unit {
    rawWriteU32(dst, cjHeaderTableSize(hdr, idx))
    rawWriteU64(dst + CJ_META_TABLE_OFF_BASE, cjHeaderTableBegin(hdr, idx))
}

// Fill the C++ `CJFileMeta` at `meta` from the V2 header at `hdr`. Returns 1.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjFileMetaLoad(hdr: UInt64, meta: UInt64): UInt64 {
    cjFileMetaPutTable(hdr, CJ_TABLE_STACK_MAP, meta + CJ_META_OFF_STACK_MAP)
    cjFileMetaPutTable(hdr, CJ_TABLE_TYPE_INFO, meta + CJ_META_OFF_TYPE_INFO)
    cjFileMetaPutTable(hdr, CJ_TABLE_FUNC_DESC, meta + CJ_META_OFF_FUNC_DESC)
    cjFileMetaPutTable(hdr, CJ_TABLE_GLOBAL_INIT_FUNC, meta + CJ_META_OFF_GLOBAL_INIT_FUNC)
    cjFileMetaPutTable(hdr, CJ_TABLE_GC_TIB, meta + CJ_META_OFF_GC_TIB)
    cjFileMetaPutTable(hdr, CJ_TABLE_EXTENSION_DATA, meta + CJ_META_OFF_EXTENSION_DATA)
    cjFileMetaPutTable(hdr, CJ_TABLE_INNER_TYPE_EXTENSIONS, meta + CJ_META_OFF_INNER_TY_EXTENSION)
    cjFileMetaPutTable(hdr, CJ_TABLE_OUTER_TYPE_EXTENSIONS, meta + CJ_META_OFF_OUTER_TY_EXTENSION)
    cjFileMetaPutTable(hdr, CJ_TABLE_STATIC_GI, meta + CJ_META_OFF_STATIC_GI)
    cjFileMetaPutTable(hdr, CJ_TABLE_PACKINFO, meta + CJ_META_OFF_PACKAGE_INFO)
    cjFileMetaPutTable(hdr, CJ_TABLE_TYPE_EXT, meta + CJ_META_OFF_TYPE_EXT)
    rawWriteU32(meta + CJ_META_OFF_GC_FLAGS, cjHeaderReadGcFlagsPacked(hdr))
    rawWriteU64(meta + CJ_META_OFF_GC_ROOTS_ADDR, cjHeaderTableBegin(hdr, CJ_TABLE_GC_ROOT))
    rawWriteU32(meta + CJ_META_OFF_GC_ROOT_SIZE, cjHeaderTableSize(hdr, CJ_TABLE_GC_ROOT) / CJ_GC_ROOT_BYTES)
    return 1u64
}

// Write the `{ begin, end }` ranges the header occupies (header, SDK version, each non-empty table) to
// `sections`, which has room for `CJ_TABLE_COUNT + 2` ranges. Returns the number written.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjFileRecordMetaSections(hdr: UInt64, sections: UInt64): UInt64 {
    rawWriteU64(sections, hdr)
    rawWriteU64(sections + 8u64, hdr + CJ_HDR_SIZE_V2)
    var n = 1u64
    let sdk = cjHeaderSdkVersion(hdr)
    if (sdk.size() != 0u64) {
        rawWriteU64(sections + n * CJ_TABLE_RANGE_BYTES, sdk.begin)
        rawWriteU64(sections + n * CJ_TABLE_RANGE_BYTES + 8u64, sdk.end)
        n = n + 1u64
    }
    var i: Int64 = 0
    while (i < CJ_TABLE_COUNT) {
        let t = cjHeaderTable(hdr, i)
        if (t.size() != 0u64) {
            rawWriteU64(sections + n * CJ_TABLE_RANGE_BYTES, t.begin)
            rawWriteU64(sections + n * CJ_TABLE_RANGE_BYTES + 8u64, t.end)
            n = n + 1u64
        }
        i = i + 1
    }
    return n
}

// 1 when `addr` lies in one of the `count` ranges written by `cjFileRecordMetaSections`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjFileMetaSectionsContain(sections: UInt64, count: UInt64, addr: UInt64): UInt32 {
    var i = 0u64
    while (i < count) {
        let p = sections + i * CJ_TABLE_RANGE_BYTES
        if (rawReadU64(p) <= addr && addr < rawReadU64(p + 8u64)) {
            return 1u32
        }
        i = i + 1u64
    }
    return 0u32
}
