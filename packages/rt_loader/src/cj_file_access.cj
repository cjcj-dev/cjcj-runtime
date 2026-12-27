// Layer 1c (`rt_loader`) — Pure-Cangjie `CJFile` table accessors, global initializer list and stack
// configuration merge.
//
// Live replacements for C++ code in `Loader/BinaryFile/CjFile/CjFile.cpp`. The accessors are bound to the
// C++ member symbols (`CJCJ_SELFHOST_RT_LOADER_LAYOUT_BINDINGS`) and take the `CJFile` object; the other
// functions are called by name (`CJCJ_SELFHOST_RT_LOADER_LAYOUT_LEAVES`).

package rt_loader

import rt_mem.{rawReadU32, rawReadU64, rawWriteU64}

// `CJFile::cJFileMeta`, locked by a `static_assert` in `CjFile.cpp`.
const CJ_FILE_OFF_META: UInt64 = 448u64

// Result of `cjFileMergeConfig` when two files disagree.
const CJ_CONFIG_CONFLICT: UInt32 = 0xFFFF_FFFFu32

// `CJFile::GetPackageInfoBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFilePackageInfoBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_PACKAGE_INFO + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetPackageInfoTotalSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFilePackageInfoSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_PACKAGE_INFO)
}

// `CJFile::GetExtensionDataBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileExtensionDataBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_EXTENSION_DATA + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetExtensionDataSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileExtensionDataSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_EXTENSION_DATA)
}

// `CJFile::GetInnerTypeExtensionsBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileInnerTypeExtensionsBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_INNER_TY_EXTENSION + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetInnerTypeExtensionsSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileInnerTypeExtensionsSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_INNER_TY_EXTENSION)
}

// `CJFile::GetOuterTypeExtensionsBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileOuterTypeExtensionsBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_OUTER_TY_EXTENSION + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetOuterTypeExtensionsSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileOuterTypeExtensionsSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_OUTER_TY_EXTENSION)
}

// `CJFile::GetStaticGIBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileStaticGIBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_STATIC_GI + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetStaticGISize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileStaticGISize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_STATIC_GI)
}

// `CJFile::GetTypeInfoBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileTypeInfoBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_TYPE_INFO + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetTypeInfoTotalSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileTypeInfoSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_TYPE_INFO)
}

// `CJFile::GetTypeExtBase`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileTypeExtBase(self: UInt64): UInt64 {
    return rawReadU64(self + CJ_FILE_OFF_META + CJ_META_OFF_TYPE_EXT + CJ_META_TABLE_OFF_BASE)
}

// `CJFile::GetTypeExtTotalSize`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileTypeExtSize(self: UInt64): UInt32 {
    return rawReadU32(self + CJ_FILE_OFF_META + CJ_META_OFF_TYPE_EXT)
}

// Number of global initializers the `CJFileMeta` at `meta` lists.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileGlobalInitCount(meta: UInt64): UInt32 {
    return rawReadU32(meta + CJ_META_OFF_GLOBAL_INIT_FUNC) >> 3
}

// `CJFile::GetGlobalInitFunc`: copy the initializers to `out`. Returns how many precede the first null one.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileGlobalInitCopy(meta: UInt64, out: UInt64): UInt32 {
    let count = cjFileGlobalInitCount(meta)
    let table = rawReadU64(meta + CJ_META_OFF_GLOBAL_INIT_FUNC + CJ_META_TABLE_OFF_BASE)
    var idx = 0u32
    while (idx < count) {
        let entry = rawReadU64(omSlot(table, UInt64(idx)))
        if (entry == 0u64) {
            return idx
        }
        rawWriteU64(omSlot(out, UInt64(idx)), entry)
        idx = idx + 1u32
    }
    return count
}

// `CJFile::LoadCJFileMeta`: merge a file's 0/1 configuration `flag` into the process-wide setting
// `current`. The setting is `undef`, `off` or `off + 1` (on). Returns the new setting, or
// `CJ_CONFIG_CONFLICT` when an earlier file chose the other value.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjFileMergeConfig(current: UInt32, flag: UInt32, undef: UInt32, off: UInt32): UInt32 {
    var wanted = off
    if (flag != 0u32) {
        wanted = off + 1u32
    }
    if (current != undef && current != wanted) {
        return CJ_CONFIG_CONFLICT
    }
    return wanted
}

// ---------------------------------------------------------------------------
// Format-Agnostic Binary Header Sniffing & Descriptor Builders
// (Shared across ELF64 Linux/Android/OHOS, Mach-O 64 Darwin/iOS, PE32+ Windows)
// ---------------------------------------------------------------------------

const IMG_MAGIC_ELF: UInt32 = 0x464C457Fu32       // "\x7fELF"
const IMG_MAGIC_MACHO64_LE: UInt32 = 0xFEEDFACFu32
const IMG_MAGIC_MACHO64_BE: UInt32 = 0xCFFAEDFEu32
const IMG_MAGIC_DOS_MZ: UInt32 = 0x00005A4Du32    // "MZ" in low 16 bits
const IMG_MAGIC_PE_SIG: UInt32 = 0x00004550u32    // "PE\0\0"

// Inspects an in-memory binary image header and identifies its container format.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderDetectImageFormat(base: UInt64, size: UInt64): UInt32 {
    if (base == 0u64 || size < 64u64) {
        return IMAGE_FORMAT_UNKNOWN
    }
    let m0 = rawReadU32(base)
    if (m0 == IMG_MAGIC_ELF) {
        return IMAGE_FORMAT_ELF64
    }
    if (m0 == IMG_MAGIC_MACHO64_LE || m0 == IMG_MAGIC_MACHO64_BE) {
        return IMAGE_FORMAT_MACHO64
    }
    if ((m0 & 0xFFFFu32) == IMG_MAGIC_DOS_MZ) {
        let peOff = UInt64(rawReadU32(base + 60u64))
        if (peOff + 4u64 <= size && rawReadU32(base + peOff) == IMG_MAGIC_PE_SIG) {
            return IMAGE_FORMAT_PE32PLUS
        }
    }
    return IMAGE_FORMAT_UNKNOWN
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cjSectionRangeValid(sec: ParsedImageSection): Bool {
    return sec.found && sec.addr != 0u64 && sec.size != 0u64
}

// Builds a `ParsedImageDesc` from an already-relocated `CJFileHeaderV2` address
// for any binary container format (ELF64 / Mach-O 64 / PE32+).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjFileDescFromHeader(
    hdr: UInt64,
    format: UInt32,
    imageBase: UInt64,
    loadBias: UInt64
): ParsedImageDesc {
    var d = ParsedImageDesc()
    d.format = format
    d.imageBase = imageBase
    d.loadBias = loadBias
    d.metadataHeader = hdr
    if (cjHeaderIsValid(hdr)) {
        d.metaBegin = hdr
        d.metaEnd = hdr + CJ_HDR_SIZE_V2
    }
    return d
}
