// Qualified and mangled name lookup for TypeInfos and TypeTemplates.

package rt_loader

import rt_sys.sysMunmap
import rt_mem.{
    atomicLoadAcquireU64,
    atomicFetchAddU64,
    atomicFetchSubU64,
    rawReadU8,
    rawReadU64,
    rawWriteU8
}

// Copies `src` into `dst` (max `cap` bytes including NUL) and replaces the last
// `.` before `<`, `,`, `>`, or `\0` with `:` (`CompilerCalls.cpp:1675-1690`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timNormalizeQualifiedName(src: UInt64, dst: UInt64, cap: UInt64): UInt64 {
    if (src == 0u64 || dst == 0u64 || cap == 0u64) {
        return 0u64
    }
    var len = 0u64
    while (len + 1u64 < cap) {
        let c = rawReadU8(src + len)
        rawWriteU8(dst + len, c)
        if (c == 0u8) {
            break
        }
        len = len + 1u64
    }
    rawWriteU8(dst + len, 0u8)
    var p1 = 0u64
    var p2 = 0u64
    while (p2 < len) {
        let c = rawReadU8(dst + p2)
        if (c == XM_CH_DOT) {
            p1 = p2
        }
        let next = rawReadU8(dst + p2 + 1u64)
        if ((c == XM_CH_LT || c == XM_CH_COMMA || c == XM_CH_GT || next == 0u8) &&
            rawReadU8(dst + p1) == XM_CH_DOT) {
            rawWriteU8(dst + p1, XM_CH_COLON)
            p1 = p2
        }
        p2 = p2 + 1u64
    }
    return len
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timFindTypeInfoByExactName(name: UInt64): UInt64 {
    if (name == 0u64 || rawReadU8(name) == 0u8) {
        return 0u64
    }
    // Pin TIM_OFF_READERS so concurrent loaderPurgeImageMetadata cannot release
    // image-backed TI_OFF_NAME strings while this lookup is reading them.
    let mgr = timManagerPeek()
    if (mgr != 0u64) {
        let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
    }
    var found = 0u64
    if (mgr != 0u64) {
        let list = rawReadU64(mgr + TIM_OFF_TI_LIST)
        let cnt = atomicLoadAcquireU64(timU64Ptr(mgr + TIM_OFF_TI_COUNT))
        var i = 0u64
        while (i < cnt) {
            let ti = atomicLoadAcquireU64(timU64Ptr(list + i * CAT_BYTES + CAT_OFF_PTR))
            if (ti != 0u64 && omCStrEquals(rawReadU64(ti + TI_OFF_NAME), name)) {
                found = ti
                break
            }
            i = i + 1u64
        }
    }
    if (found == 0u64) {
        let reg = loaderRegistryPeek()
        if (reg != 0u64) {
            var len = 0u64
            while (rawReadU8(name + len) != 0u8 && len < 65536u64) {
                len = len + 1u64
            }
            found = loaderFindRecordByName(LOADER_KIND_TYPE_INFO, unsafe { CPointer<UInt8>() + Int64(name) }, Int64(len))
        }
    }
    if (mgr != 0u64) {
        let _ = atomicFetchSubU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
    }
    return found
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timFindTypeTemplateByExactName(name: UInt64): UInt64 {
    if (name == 0u64 || rawReadU8(name) == 0u8) {
        return 0u64
    }
    let mgr = timManagerPeek()
    if (mgr != 0u64) {
        let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
    }
    var found = 0u64
    if (mgr != 0u64) {
        let list = rawReadU64(mgr + TIM_OFF_TT_LIST)
        let cnt = atomicLoadAcquireU64(timU64Ptr(mgr + TIM_OFF_TT_COUNT))
        var i = 0u64
        while (i < cnt) {
            let tt = atomicLoadAcquireU64(timU64Ptr(list + i * CAT_BYTES + CAT_OFF_PTR))
            if (tt != 0u64 && omCStrEquals(rawReadU64(tt + TT_OFF_NAME), name)) {
                found = tt
                break
            }
            i = i + 1u64
        }
    }
    if (found == 0u64) {
        let reg = loaderRegistryPeek()
        if (reg != 0u64) {
            var len = 0u64
            while (rawReadU8(name + len) != 0u8 && len < 65536u64) {
                len = len + 1u64
            }
            found = loaderFindRecordByName(LOADER_KIND_TYPE_TEMPLATE, unsafe { CPointer<UInt8>() + Int64(name) }, Int64(len))
        }
    }
    if (mgr != 0u64) {
        let _ = atomicFetchSubU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
    }
    return found
}

// `CJ_MCC_getTypeByQualifiedName(qualifiedName)` (`CompilerCalls.cpp:1692-1700`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetTypeByQualifiedName(qualifiedName: UInt64): UInt64 {
    if (qualifiedName == 0u64 || rawReadU8(qualifiedName) == 0u8) {
        return 0u64
    }
    let direct = timFindTypeInfoByExactName(qualifiedName)
    if (direct != 0u64) {
        return direct
    }
    var nameLen = 0u64
    while (rawReadU8(qualifiedName + nameLen) != 0u8 && nameLen < 65536u64) {
        nameLen += 1u64
    }
    if (nameLen < 512u64) {
        var scratchBuf = VArray<UInt8, $512>(repeat: 0u8)
        let scratch = UInt64(unsafe { CPointer<UInt8>(inout scratchBuf).toUIntNative() })
        let _ = timNormalizeQualifiedName(qualifiedName, scratch, 512u64)
        return timFindTypeInfoByExactName(scratch)
    }
    let bufCap = nameLen + 1u64
    let tmp = anonMap(bufCap)
    if (tmp == 0u64) {
        return 0u64
    }
    let _ = timNormalizeQualifiedName(qualifiedName, tmp, bufCap)
    let found = timFindTypeInfoByExactName(tmp)
    let _ = sysMunmap(tmp, pageRound(bufCap))
    return found
}

// `CJ_MCC_GetTypeByMangledName(mangledName)` (`CompilerCalls.cpp:1702-1708`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetTypeByMangledName(mangledName: UInt64): UInt64 {
    return timFindTypeInfoByExactName(mangledName)
}

// `CJ_MCC_GetTypeTemplate(name)` (`CompilerCalls.cpp:1710-1717`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetTypeTemplate(name: UInt64): UInt64 {
    if (name == 0u64 || rawReadU8(name) == 0u8) {
        return 0u64
    }
    let direct = timFindTypeTemplateByExactName(name)
    if (direct != 0u64) {
        return direct
    }
    var nameLen = 0u64
    while (rawReadU8(name + nameLen) != 0u8 && nameLen < 65536u64) {
        nameLen += 1u64
    }
    if (nameLen < 512u64) {
        var scratchBuf = VArray<UInt8, $512>(repeat: 0u8)
        let scratch = UInt64(unsafe { CPointer<UInt8>(inout scratchBuf).toUIntNative() })
        let _ = timNormalizeQualifiedName(name, scratch, 512u64)
        return timFindTypeTemplateByExactName(scratch)
    }
    let bufCap = nameLen + 1u64
    let tmp = anonMap(bufCap)
    if (tmp == 0u64) {
        return 0u64
    }
    let _ = timNormalizeQualifiedName(name, tmp, bufCap)
    let found = timFindTypeTemplateByExactName(tmp)
    let _ = sysMunmap(tmp, pageRound(bufCap))
    return found
}
