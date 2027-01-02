// Qualified and mangled name lookup for TypeInfos and TypeTemplates.

package rt_loader

import rt_sys.sysMunmap
import rt_mem.{
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicStoreReleaseU64,
    atomicFetchAddU64,
    atomicFetchSubU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU64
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

@FastNative
foreign func strlen(name: CPointer<UInt8>): UIntNative

// TypeInfo and TypeTemplate both start with an immutable name pointer.
// Hash only selects a chain; equal names keep their original slot order.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timNameBucket(links: UInt64, cap: UInt64, name: UInt64): UInt64 {
    var hash = 2166136261u32
    if (name != 0u64) {
        let end = name + UInt64(unsafe { strlen(CPointer<UInt8>() + Int64(name)) })
        var p = name
        // Names need not be aligned. Hash complete words without reading
        // past the terminator, then mix high bits into the directory index.
        while (p + 4u64 <= end) {
            let word = UInt32(rawReadU8(p)) | (UInt32(rawReadU8(p + 1u64)) << 8u32) |
                (UInt32(rawReadU8(p + 2u64)) << 16u32) | (UInt32(rawReadU8(p + 3u64)) << 24u32)
            hash = (hash ^ word) * 16777619u32
            p += 4u64
        }
        while (p < end) {
            hash = (hash ^ UInt32(rawReadU8(p))) * 16777619u32
            p += 1u64
        }
        hash = hash ^ (hash >> 16u32)
    }
    let mask = cap / CAT_LINKS_PER_LINE - 1u64
    return links + (cap + (UInt64(hash) & mask)) * CAT_LINK_BYTES
}

// Writers hold the manager lock. The first free slot can precede an
// existing entry, so check the entire chain for duplicate pointers.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCatalogInsert(list: UInt64, cap: UInt64, countAddr: UInt64, hdr: UInt64, record: UInt64): Unit {
    let links = list + cap * CAT_BYTES
    let free = list + timCatalogFreeOffset(cap)
    let idx = rawReadU64(free)
    if (idx >= cap) { return } // BOUNDED_CACHE_OK: loaderFindRecordByName searches uncatalogued images.
    var link = timNameBucket(links, cap, rawReadU64(record))
    var insert = link
    var next = UInt64(rawReadU32(link))
    while (next != 0u64) {
        let i = next - 1u64
        if (rawReadU64(list + i * CAT_BYTES + CAT_OFF_PTR) == record) { return }
        link = links + i * CAT_LINK_BYTES
        if (i < idx) { insert = link }
        next = UInt64(rawReadU32(link))
    }
    let dst = list + idx * CAT_BYTES
    rawWriteU64(dst + CAT_OFF_HDR, hdr)
    atomicStoreReleaseU32(timU32Ptr(links + idx * CAT_LINK_BYTES), rawReadU32(insert))
    atomicStoreReleaseU64(timU64Ptr(dst + CAT_OFF_PTR), record)
    atomicStoreReleaseU32(timU32Ptr(insert), UInt32(idx + 1u64))
    let count = rawReadU64(countAddr)
    if (idx == count) { atomicStoreReleaseU64(timU64Ptr(countAddr), count + 1u64) }
    var hole = idx + 1u64
    while (hole < count && rawReadU64(list + hole * CAT_BYTES + CAT_OFF_PTR) != 0u64) { hole += 1u64 }
    rawWriteU64(free, hole)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCatalogRemove(list: UInt64, cap: UInt64, idx: UInt64): Unit {
    let entry = list + idx * CAT_BYTES
    let record = rawReadU64(entry + CAT_OFF_PTR)
    if (record == 0u64) { return }
    let links = list + cap * CAT_BYTES
    var link = timNameBucket(links, cap, rawReadU64(record))
    var next = UInt64(rawReadU32(link))
    while (next != 0u64 && next <= idx) {
        link = links + (next - 1u64) * CAT_LINK_BYTES
        next = UInt64(rawReadU32(link))
    }
    // Keep the removed entry's successor intact for readers already there.
    atomicStoreReleaseU32(timU32Ptr(link), rawReadU32(links + idx * CAT_LINK_BYTES))
    atomicStoreReleaseU64(timU64Ptr(entry + CAT_OFF_PTR), 0u64)
    rawWriteU64(entry + CAT_OFF_HDR, 0u64)
    let free = list + timCatalogFreeOffset(cap)
    if (idx < rawReadU64(free)) { rawWriteU64(free, idx) }
}

@FastNative
foreign func strcmp(lhs: CPointer<UInt8>, rhs: CPointer<UInt8>): Int32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCatalogLookup(list: UInt64, cap: UInt64, name: UInt64): UInt64 {
    let links = list + cap * CAT_BYTES
    let head = timNameBucket(links, cap, name)
    // Purge bumps the epoch before a slot can join a different chain.
    // The reader pin keeps old strings alive until validation completes.
    while (true) {
        let epoch = timEpoch()
        var next = UInt64(atomicLoadAcquireU32(timU32Ptr(head)))
        var found = 0u64
        while (next != 0u64) {
            let idx = next - 1u64
            let record = timAcquire(list + idx * CAT_BYTES + CAT_OFF_PTR)
            if (record != 0u64) {
                let key = rawReadU64(record)
                if (key != 0u64 && unsafe { strcmp(CPointer<UInt8>() + Int64(key), CPointer<UInt8>() + Int64(name)) } == 0i32) {
                    found = record
                    break
                }
            }
            next = UInt64(atomicLoadAcquireU32(timU32Ptr(links + idx * CAT_LINK_BYTES)))
        }
        if (timEpoch() == epoch) { return found }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindExactName(name: UInt64, template: Bool): UInt64 {
    if (name == 0u64 || rawReadU8(name) == 0u8) { return 0u64 }
    let mgr = timManagerPeek()
    var found = 0u64
    if (mgr != 0u64) {
        let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
        found = if (template) {
            timCatalogLookup(rawReadU64(mgr + TIM_OFF_TT_LIST), TIM_MAX_TTS, name)
        } else {
            timCatalogLookup(rawReadU64(mgr + TIM_OFF_TI_LIST), TIM_MAX_STATIC_TIS, name)
        }
    }
    if (found == 0u64) {
        let reg = loaderRegistryPeek()
        if (reg != 0u64) {
            var len = 0u64
            while (rawReadU8(name + len) != 0u8 && len < 65536u64) {
                len = len + 1u64
            }
            let kind = if (template) { LOADER_KIND_TYPE_TEMPLATE } else { LOADER_KIND_TYPE_INFO }
            found = loaderFindRecordByName(kind, unsafe { CPointer<UInt8>() + Int64(name) }, Int64(len))
        }
    }
    if (mgr != 0u64) {
        let _ = atomicFetchSubU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64)
    }
    return found
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindTypeInfoByExactName(name: UInt64): UInt64 {
    return timFindExactName(name, false)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindTypeTemplateByExactName(name: UInt64): UInt64 {
    return timFindExactName(name, true)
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
