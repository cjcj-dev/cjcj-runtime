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
