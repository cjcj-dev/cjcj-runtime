// Layer 1c (`rt_loader`) — Pure-Cangjie TypeInfoManager, VMT Update, Generic Instantiation,
// Interface Enumeration & Qualified-Name Lookup.
//
// Pure-Cangjie replacements for:
//   - `CompilerCalls.cpp:1692-1820, 2127-2136, 2314-2417, 2982-3030`
//   - `TypeInfoManager.cpp` (generic TypeInfo creation, fast-map caching, UUID assignment,
//      field layout, GCTib construction, ReflectInfo/EnumInfo cloning)
//   - `ObjectModel/MClass.cpp:751-859` (`TryUpdateExtensionData` / `CJ_MCC_UpdateVMT`)
//   - `Loader/CjFileLoader/CjFileLoader.cpp:1206-1244` (`GetNumOfInterface` / `GetInterface`)
//
// Zero managed heap allocation, zero libc, zero `CJ_MCC_C2NStub`, zero division traps.

package rt_loader

import rt_asm.{asmCallFn3}
import rt_sys.{sysSchedYield, sysCarrierTid, sysMunmap}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicFetchAddU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    atomicFetchAddU64,
    atomicFetchSubU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU32,
    rawWriteU64,
    rawMemCopy,
    rawMemZero
}

// `TypeTemplate` extra offsets (`MClass.h:1063-1084`)
const TT_OFF_FIELD_NUM: UInt64 = 10u64
const TT_OFF_TYPE_ARGS_NUM: UInt64 = 12u64
const TT_OFF_FIELD_FNS: UInt64 = 16u64
const TT_OFF_SUPER_FN: UInt64 = 24u64
const TT_OFF_VALID_INHERIT_NUM: UInt64 = 56u64

// `GenericTypeInfo` extra offsets (`MClass.h:1382-1404`)
const GTI_OFF_ARGS_NUM: UInt64 = 9u64

// `ReflectInfo` / `EnumInfo` extra offsets (`MClass.h:941-1011`)
const RI_OFF_ANNOTATION_METHOD: UInt64 = 24u64
const RI_OFF_DECLARING_GTI: UInt64 = 32u64
const EI_OFF_ANNOTATION_METHOD: UInt64 = 24u64
const EI_OFF_DECLARING_GTI: UInt64 = 32u64
const EI_MODIFIER_PARSED: UInt32 = 0x0080_0000u32
const EI_MODIFIER_PARSING: UInt32 = 0x0100_0000u32

// `ExtensionData` flag bits (`ExtensionData.h:50-75`)
const ED_FLAG_DIRECT: UInt8 = 0x80u8
const ED_FLAG_LOCK_BIT: UInt32 = 0x0000_0400u32       // bit 2 of byte@5 = bit 10 of u32@4
const ED_FLAG_UPDATED_BITS: UInt32 = 0x0000_0600u32   // bits 1&2 of byte@5 = bits 9&10 of u32@4

// `CJFuture::SYNC_OBJECT_SIZE - 8` (`TypeInfoManager.cpp:1787`)
const TIM_SYNC_PAYLOAD_BYTES: UInt32 = 160u32

// Power-of-two capacities for off-heap TypeInfoManager tables.
// `TIM_OFF_DESCS` starts at `TIM_INIT_DESCS` and grows dynamically on demand.
const TIM_FAST_MAP_CAP: UInt64 = 131072u64
const TIM_DESC_BUCKETS: UInt64 = 256u64
const TIM_INIT_DESCS: UInt64 = 8192u64
const TIM_MAX_STATIC_TIS: UInt64 = 262144u64
const TIM_MAX_TTS: UInt64 = 16384u64
const TIM_MAX_OUTER_EXTS: UInt64 = 4096u64

// TypeInfoManager state slab header offsets (160B; TIM_OFF_READERS = 152 in type_lookup_cache.cj).
const TIM_OFF_LOCK: UInt64 = 0u64
const TIM_OFF_TI_UUID: UInt64 = 8u64
const TIM_OFF_TT_UUID: UInt64 = 12u64
const TIM_OFF_ANY_TI: UInt64 = 16u64
const TIM_OFF_OBJ_TI: UInt64 = 24u64
const TIM_OFF_FAST_MAP: UInt64 = 32u64     // 16B: activeTable@0, generation@8 (matches `type_info_fast_map.cj`)
const TIM_OFF_FAST_TABLE: UInt64 = 48u64   // 24B: capacity@0, size@8, slots@16
const TIM_OFF_DESCS: UInt64 = 72u64
const TIM_OFF_DESC_COUNT: UInt64 = 80u64
const TIM_OFF_TI_LIST: UInt64 = 88u64
const TIM_OFF_TI_COUNT: UInt64 = 96u64
const TIM_OFF_TT_LIST: UInt64 = 104u64
const TIM_OFF_TT_COUNT: UInt64 = 112u64
const TIM_OFF_EXT_LIST: UInt64 = 120u64
const TIM_OFF_EXT_COUNT: UInt64 = 128u64
const TIM_OFF_BUILD_OWNER: UInt64 = 136u64
const TIM_OFF_DESC_CAP: UInt64 = 144u64
const TIM_HDR_BYTES: UInt64 = 160u64

// Off-heap `GenericTiDesc` record (64B).
const GTD_OFF_HASH: UInt64 = 0u64
const GTD_OFF_TT_UUID: UInt64 = 4u64
const GTD_OFF_ARG_SIZE: UInt64 = 8u64
const GTD_OFF_STATUS: UInt64 = 12u64       // 0=none, 1=initing, 2=inited, 3=retiring
const GTD_OFF_TT: UInt64 = 16u64
const GTD_OFF_TYPE_INFO: UInt64 = 24u64
const GTD_OFF_ARGS: UInt64 = 32u64         // UInt64* array of TypeInfo*
const GTD_OFF_ARG_UUIDS: UInt64 = 40u64    // UInt32* array of arg UUIDs
const GTD_OFF_PENDING_UUID: UInt64 = 48u64
const GTD_BYTES: UInt64 = 64u64

// The bucket is fixed at publication, even if a previously unresolved
// target gains a UUID later. Each outer-extension slab has a 32-byte header
// `{cap, totalBytes, nextRetired, pad}` immediately preceding `list` so
// lock-free readers acquire `(list, cap)` atomically in one pointer load.
// Each bucket holds `cap/4096` summary words followed by `cap/64` bit-words.
const OEXT_OFF_HDR: UInt64 = 0u64
const OEXT_OFF_ED: UInt64 = 8u64
const OEXT_OFF_BUCKET: UInt64 = 16u64
const OEXT_BYTES: UInt64 = 24u64
const OEXT_BUCKETS = 256u64
const OEXT_FALLBACK = OEXT_BUCKETS * 2u64
const OEXT_SLAB_HDR_BYTES: UInt64 = 32u64

// TypeInfo / TypeTemplate catalog entry `{ hdr: UInt64, ptr: UInt64 }` (16B).
const CAT_OFF_HDR: UInt64 = 0u64
const CAT_OFF_PTR: UInt64 = 8u64
const CAT_BYTES: UInt64 = 16u64

// Fast-map `Entry` size (`type_info_fast_map.cj`: 56B).
const TIM_FAST_ENTRY_BYTES: UInt64 = 56u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timLockPtr(mgr: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(mgr + TIM_OFF_LOCK)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timU32Ptr(addr: UInt64): CPointer<UInt32> {
    return unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timU64Ptr(addr: UInt64): CPointer<UInt64> {
    return unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timWriteU16LE(addr: UInt64, v: UInt16): Unit {
    rawWriteU8(addr, UInt8(v & 0xFFu16))
    rawWriteU8(addr + 1u64, UInt8((v >> 8) & 0xFFu16))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timCopyBytes(dst: UInt64, src: UInt64, len: UInt64): Unit {
    var i = 0u64
    while (i + 8u64 <= len) {
        rawWriteU64(dst + i, rawReadU64(src + i))
        i = i + 8u64
    }
    while (i < len) {
        rawWriteU8(dst + i, rawReadU8(src + i))
        i = i + 1u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timManagerPeek(): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(timU64Ptr(reg + REG_OFF_TI_MGR))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timManager(): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = timU64Ptr(reg + REG_OFF_TI_MGR)
    let cur = atomicLoadAcquireU64(slotPtr)
    if (cur != 0u64) {
        return cur
    }
    let fastSlotsBytes = TIM_FAST_MAP_CAP * 8u64
    let tisBytes = TIM_MAX_STATIC_TIS * CAT_BYTES
    let ttsBytes = TIM_MAX_TTS * CAT_BYTES
    let totalBytes = TIM_HDR_BYTES + fastSlotsBytes + tisBytes + ttsBytes
    let mem = anonMap(totalBytes)
    if (mem == 0u64) {
        return 0u64
    }
    let descsBytes = TIM_INIT_DESCS * GTD_BYTES
    let descs = anonMap(descsBytes)
    if (descs == 0u64) {
        let _ = sysMunmap(mem, pageRound(totalBytes))
        return 0u64
    }
    let exts = timAllocOuterSlab(TIM_MAX_OUTER_EXTS)
    if (exts == 0u64) {
        let _ = sysMunmap(descs, pageRound(descsBytes))
        let _ = sysMunmap(mem, pageRound(totalBytes))
        return 0u64
    }
    futexMutexInit(timLockPtr(mem))
    rawWriteU32(mem + TIM_OFF_TI_UUID, 1u32)
    rawWriteU32(mem + TIM_OFF_TT_UUID, 1u32)
    let fastSlots = mem + TIM_HDR_BYTES
    let tis = fastSlots + fastSlotsBytes
    let tts = tis + tisBytes
    // Wire `GenericTiDescFastMap` & its initial `Table` matching `type_info_fast_map.cj`.
    let tableAddr = mem + TIM_OFF_FAST_TABLE
    rawWriteU64(tableAddr + TFM_TABLE_OFF_CAPACITY, TIM_FAST_MAP_CAP)
    rawWriteU64(tableAddr + TFM_TABLE_OFF_SIZE, 0u64)
    rawWriteU64(tableAddr + TFM_TABLE_OFF_SLOTS, fastSlots)
    rawWriteU64(mem + TIM_OFF_FAST_MAP + TFM_MAP_OFF_ACTIVE_TABLE, tableAddr)
    rawWriteU64(mem + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION, 1u64)
    rawWriteU64(mem + TIM_OFF_DESCS, descs)
    rawWriteU64(mem + TIM_OFF_DESC_CAP, TIM_INIT_DESCS)
    rawWriteU64(mem + TIM_OFF_TI_LIST, tis)
    rawWriteU64(mem + TIM_OFF_TT_LIST, tts)
    atomicStoreReleaseU64(timU64Ptr(mem + TIM_OFF_EXT_LIST), exts)
    let prev = atomicCasValU64(slotPtr, 0u64, mem)
    if (prev == 0u64) {
        return mem
    }
    let extSlab = exts - OEXT_SLAB_HDR_BYTES
    let _ = sysMunmap(extSlab, pageRound(rawReadU64(extSlab + 8u64)))
    let _ = sysMunmap(descs, pageRound(descsBytes))
    let _ = sysMunmap(mem, pageRound(totalBytes))
    return prev
}

// Doubles the writer-owned `TIM_OFF_DESCS` table under `timLockPtr(mgr)`.
// Only the lock holder accesses `TIM_OFF_DESCS`, so copying and unmapping the
// previous buffer is safe as long as recursive builders re-read `TIM_OFF_DESCS`
// after reacquiring the lock.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timGrowDescsLocked(mgr: UInt64): UInt64 {
    let oldCap = rawReadU64(mgr + TIM_OFF_DESC_CAP)
    let newCap = oldCap * 2u64
    if (oldCap == 0u64 || newCap <= oldCap) {
        return 0u64
    }
    let oldBytes = oldCap * GTD_BYTES
    let newBytes = newCap * GTD_BYTES
    if (newBytes / GTD_BYTES != newCap) {
        return 0u64
    }
    let newBuf = anonMap(newBytes)
    if (newBuf == 0u64) {
        return 0u64
    }
    let oldBuf = rawReadU64(mgr + TIM_OFF_DESCS)
    let count = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    if (count > 0u64 && oldBuf != 0u64) {
        timCopyBytes(newBuf, oldBuf, count * GTD_BYTES)
    }
    rawWriteU64(mgr + TIM_OFF_DESCS, newBuf)
    rawWriteU64(mgr + TIM_OFF_DESC_CAP, newCap)
    if (oldBuf != 0u64) {
        let _ = sysMunmap(oldBuf, pageRound(oldBytes))
    }
    return newBuf
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timNextTiUuid(mgr: UInt64): UInt32 {
    return atomicFetchAddU32(timU32Ptr(mgr + TIM_OFF_TI_UUID), 1u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timGetOrAssignTtUuid(mgr: UInt64, tt: UInt64): UInt32 {
    if (tt == 0u64) {
        return 0u32
    }
    // The template ID shares a word with the immutable argument count.
    // Serialize writers under the manager lock and publish both bytes at once.
    let word = timU32Ptr(tt + TT_OFF_TYPE_ARGS_NUM)
    let before = atomicLoadAcquireU32(word)
    let existing = before >> 16u32
    if (existing != 0u32) {
        return existing
    }
    let counter = timU32Ptr(mgr + TIM_OFF_TT_UUID)
    while (true) {
        let id = atomicLoadAcquireU32(counter)
        if (id >= 0xFFFFu32) {
            return 0u32
        }
        if (atomicCasValU32(counter, id, id + 1u32) == id) {
            atomicStoreReleaseU32(word, before | (id << 16u32))
            return id
        }
    }
    return 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timTiUuid(ti: UInt64): UInt32 {
    return ptrAtomicLoad<UInt32>(timU32Ptr(ti + TI_OFF_UUID), 2i32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timEnsureTiUuid(mgr: UInt64, ti: UInt64): UInt32 {
    if (ti == 0u64) {
        return 0u32
    }
    let existing = timTiUuid(ti)
    if (existing != 0u32) {
        return existing
    }
    let id = timNextTiUuid(mgr)
    let prev = atomicCasValU32(timU32Ptr(ti + TI_OFF_UUID), 0u32, id)
    return if (prev == 0u32) { id } else { prev }
}

// Recursive keys need an identity before the superclass is ready. The
// builder can use the reserved ID under the manager lock. Only completion
// publishes it at TypeInfo+24 (the IsSuperReady acquire/release pair).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timArgumentIdLocked(mgr: UInt64, ti: UInt64): UInt32 {
    if (ti == 0u64) { return 0u32 }
    let id = timTiUuid(ti)
    if (id != 0u32) { return id }
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    var i = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    while (i != 0u64) {
        i -= 1u64
        let desc = descs + i * GTD_BYTES
        if (rawReadU64(desc + GTD_OFF_TYPE_INFO) == ti) {
            return rawReadU32(desc + GTD_OFF_PENDING_UUID)
        }
    }
    return timEnsureTiUuid(mgr, ti)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timExecGenericFn(fnAddr: UInt64, argSize: UInt32, args: UInt64): UInt64 {
    if (fnAddr == 0u64) {
        return 0u64
    }
    let hook = loaderGetRuntimeHook(LOADER_HOOK_EXEC_GENERIC_FN)
    if (hook != 0u64) {
        return asmCallFn3(hook, fnAddr, UInt64(argSize), args)
    }
    return asmCallFn3(fnAddr, UInt64(argSize), args, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timRecordTiLocked(mgr: UInt64, hdr: UInt64, ti: UInt64): Unit {
    if (ti == 0u64) {
        return
    }
    // Compiled dispatch reads vExtensionDataStart directly, including on
    // frontend specializations of generic types (CjFileLoader::ParseTypeInfo).
    let source = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (hdr != 0u64 && source != 0u64 && (tiTypeArgCount(ti) > 0u64 || kind == XM_KIND_RAWARRAY ||
        kind == XM_KIND_VARRAY || kind == XM_KIND_CPOINTER)) {
        // A frontend specialization can arrive with only the template's
        // reflection data. Bind a private copy before publishing the TI.
        // Enum templates use a different layout (EnumInfo).
        if (!omIsEnumKind(kind) && rawReadU64(ti + TI_OFF_REFLECT) == 0u64) {
            timCopyReflectInfo(source, ti)
        }
        atomicStoreReleaseU64(timU64Ptr(ti + TI_OFF_VEXT), rawReadU64(source + TT_OFF_VEXT))
    }
    let _ = timEnsureTiUuid(mgr, ti)
    if (rawReadU64(mgr + TIM_OFF_ANY_TI) == 0u64 && tiIsAny(ti)) {
        rawWriteU64(mgr + TIM_OFF_ANY_TI, ti)
    }
    if (rawReadU64(mgr + TIM_OFF_OBJ_TI) == 0u64 && tiIsObject(ti)) {
        rawWriteU64(mgr + TIM_OFF_OBJ_TI, ti)
    }
    let list = rawReadU64(mgr + TIM_OFF_TI_LIST)
    let count = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    var i = 0u64
    var freeIdx = TIM_MAX_STATIC_TIS
    while (i < count) {
        let e = list + i * CAT_BYTES
        let p = rawReadU64(e + CAT_OFF_PTR)
        if (p == ti) {
            return
        }
        if (p == 0u64 && freeIdx == TIM_MAX_STATIC_TIS) {
            freeIdx = i
        }
        i = i + 1u64
    }
    var idx = freeIdx
    if (idx == TIM_MAX_STATIC_TIS) {
        if (count >= TIM_MAX_STATIC_TIS) { // BOUNDED_CACHE_OK: 262144-slot name catalog; exact lookups fall back to loaderFindRecordByName
            return
        }
        idx = count
    }
    let dst = list + idx * CAT_BYTES
    rawWriteU64(dst + CAT_OFF_HDR, hdr)
    atomicStoreReleaseU64(timU64Ptr(dst + CAT_OFF_PTR), ti)
    if (idx == count) { atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_TI_COUNT), count + 1u64) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timRecordTtLocked(mgr: UInt64, hdr: UInt64, tt: UInt64): Unit {
    if (tt == 0u64) {
        return
    }
    let _ = timGetOrAssignTtUuid(mgr, tt)
    let list = rawReadU64(mgr + TIM_OFF_TT_LIST)
    let count = rawReadU64(mgr + TIM_OFF_TT_COUNT)
    var i = 0u64
    var freeIdx = TIM_MAX_TTS
    while (i < count) {
        let e = list + i * CAT_BYTES
        let p = rawReadU64(e + CAT_OFF_PTR)
        if (p == tt) {
            return
        }
        if (p == 0u64 && freeIdx == TIM_MAX_TTS) {
            freeIdx = i
        }
        i = i + 1u64
    }
    var idx = freeIdx
    if (idx == TIM_MAX_TTS) {
        if (count >= TIM_MAX_TTS) { // BOUNDED_CACHE_OK: 16384-slot template catalog; exact lookups fall back to loaderFindRecordByName
            return
        }
        idx = count
    }
    let dst = list + idx * CAT_BYTES
    rawWriteU64(dst + CAT_OFF_HDR, hdr)
    atomicStoreReleaseU64(timU64Ptr(dst + CAT_OFF_PTR), tt)
    if (idx == count) { atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_TT_COUNT), count + 1u64) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timAllocOuterSlab(cap: UInt64): UInt64 {
    if (cap < 4096u64 || (cap & 4095u64) != 0u64) {
        return 0u64
    }
    let bucketBytes = ((cap >> 12u64) + (cap >> 6u64)) * 8u64
    let entriesBytes = cap * OEXT_BYTES
    if (entriesBytes / OEXT_BYTES != cap) {
        return 0u64
    }
    let totalBytes = OEXT_SLAB_HDR_BYTES + entriesBytes + (OEXT_FALLBACK + 1u64) * bucketBytes
    if (totalBytes < entriesBytes) {
        return 0u64
    }
    let slab = anonMap(totalBytes)
    if (slab == 0u64) {
        return 0u64
    }
    rawWriteU64(slab, cap)
    rawWriteU64(slab + 8u64, totalBytes)
    rawWriteU64(slab + 16u64, 0u64)
    return slab + OEXT_SLAB_HDR_BYTES
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterBucket(list: UInt64, cap: UInt64, uuid: UInt32, template: Bool): UInt64 {
    let base = if (template) { OEXT_BUCKETS } else { 0u64 }
    let key = if (uuid == 0u32) { OEXT_FALLBACK } else { base + (UInt64(uuid) & (OEXT_BUCKETS - 1u64)) }
    let bucketBytes = ((cap >> 12u64) + (cap >> 6u64)) * 8u64
    return list + cap * OEXT_BYTES + key * bucketBytes
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timTemplateUuid(tt: UInt64): UInt32 {
    if (tt == 0u64) { return 0u32 }
    return atomicLoadAcquireU32(timU32Ptr(tt + TT_OFF_TYPE_ARGS_NUM)) >> 16u32
}

// Writers hold the manager lock. Readers may observe a stale bit, but
// always acquire the catalog slot and recheck its target before use.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterBit(bucket: UInt64, cap: UInt64, idx: UInt64, add: Bool): Unit {
    let sumWords = cap >> 12u64
    let group = idx >> 6u64
    let sumIdx = group >> 6u64
    let sumBit = 1u64 << (group & 63u64)
    let word = bucket + (sumWords + group) * 8u64
    let bit = 1u64 << (idx & 63u64)
    let bits = timAcquire(word)
    let updated = if (add) { bits | bit } else { bits & !bit }
    atomicStoreReleaseU64(timU64Ptr(word), updated)
    let sumAddr = bucket + sumIdx * 8u64
    let groups = timAcquire(sumAddr)
    atomicStoreReleaseU64(timU64Ptr(sumAddr), if (updated == 0u64) { groups & !sumBit } else { groups | sumBit })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timPublishOuter(list: UInt64, cap: UInt64, idx: UInt64, hdr: UInt64, ed: UInt64): Unit {
    if (ed == 0u64) { return }
    let target = rawReadU64(ed + ED_OFF_TARGET)
    let template = rawReadU32(ed + ED_OFF_ARG_NUM) != 0u32
    let uuid = if (template) { timTemplateUuid(target) }
        else if (target != 0u64) { timTiUuid(target) } else { 0u32 }
    let bucket = timOuterBucket(list, cap, uuid, template)
    let dst = list + idx * OEXT_BYTES
    rawWriteU64(dst + OEXT_OFF_HDR, hdr)
    rawWriteU64(dst + OEXT_OFF_BUCKET, bucket)
    atomicStoreReleaseU64(timU64Ptr(dst + OEXT_OFF_ED), ed)
    timOuterBit(bucket, cap, idx, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGrowOuterLocked(mgr: UInt64, retiredHead: CPointer<UInt64>): UInt64 {
    let oldList = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    if (oldList == 0u64) { return 0u64 }
    let oldSlab = oldList - OEXT_SLAB_HDR_BYTES
    let oldCap = rawReadU64(oldSlab)
    let newCap = oldCap * 2u64
    if (oldCap == 0u64 || newCap <= oldCap) { return 0u64 }
    let newList = timAllocOuterSlab(newCap)
    if (newList == 0u64) { return 0u64 }
    let count = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    var i = 0u64
    while (i < count) {
        let e = oldList + i * OEXT_BYTES
        let ed = rawReadU64(e + OEXT_OFF_ED)
        if (ed != 0u64) {
            timPublishOuter(newList, newCap, i, rawReadU64(e + OEXT_OFF_HDR), ed)
        }
        i += 1u64
    }
    atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_EXT_LIST), newList)
    rawWriteU64(oldSlab + 16u64, unsafe { retiredHead.read() })
    unsafe { retiredHead.write(oldSlab) }
    return newList
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timReleaseRetiredOuterSlabs(mgr: UInt64, retiredHead: UInt64): Unit {
    if (retiredHead == 0u64) { return }
    if (atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 0u64) != 0u64) {
        while (timAcquire(mgr + TIM_OFF_READERS) != 0u64) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
        }
    }
    var slab = retiredHead
    while (slab != 0u64) {
        let next = rawReadU64(slab + 16u64)
        let bytes = rawReadU64(slab + 8u64)
        let _ = sysMunmap(slab, pageRound(bytes))
        slab = next
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timRecordOuterLocked(mgr: UInt64, hdr: UInt64, ed: UInt64, retiredHead: CPointer<UInt64>): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    var list = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    if (list == 0u64) {
        return 0u64
    }
    var cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
    let count = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    var i = 0u64
    var freeIdx = cap
    while (i < count) {
        let e = list + i * OEXT_BYTES
        let cur = rawReadU64(e + OEXT_OFF_ED)
        if (cur == ed) {
            return 1u64
        }
        if (cur == 0u64 && freeIdx == cap) {
            freeIdx = i
        }
        i = i + 1u64
    }
    var idx = freeIdx
    if (idx == cap) {
        if (count >= cap) {
            let grown = timGrowOuterLocked(mgr, retiredHead)
            if (grown == 0u64) {
                return 0u64
            }
            list = grown
            cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
        }
        idx = count
    }
    timPublishOuter(list, cap, idx, hdr, ed)
    if (idx == count) { atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_EXT_COUNT), count + 1u64) }
    return 2u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderTimRegisterOuterExtension(hdr: UInt64, ed: UInt64): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    let mgr = timManager()
    if (mgr == 0u64) {
        return 0u64
    }
    var retiredHead = 0u64
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    let status = timRecordOuterLocked(mgr, hdr, ed, unsafe { CPointer<UInt64>(inout retiredHead) })
    if (status == 2u64) {
        timInvalidate()
    }
    futexMutexUnlock(lock)
    timReleaseRetiredOuterSlabs(mgr, retiredHead)
    return if (status != 0u64) { 1u64 } else { 0u64 }
}

// `CJFileLoader::ParseEnumCtor` (`CjFileLoader.cpp:255-281`): resolves compiler-emitted
// `*.Ctor_N.Fn` thunks in FE-emitted Enum TypeInfos into real constructor TypeInfo*.
// Runs outside `timLockPtr(mgr)` so generic ctor thunks may call `CJ_MCC_GetOrCreateTypeInfo`.
// Uses `EI_MODIFIER_PARSING` CAS ownership (non-generic) and `TI_OFF_REFLECT` CAS
// publication (generic) so concurrent callers never double-execute a rewritten slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timParseStaticEnumCtor(ti: UInt64): Unit {
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return
    }
    let source = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    if (source != 0u64) {
        let curEi = atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
        if (curEi == 0u64 || (atomicLoadAcquireU32(timU32Ptr(curEi + EI_OFF_MODIFIER)) & EI_MODIFIER_PARSED) == 0u32) {
            timParseEnumInfo(source, UInt32(tiTypeArgCount(ti)), rawReadU64(ti + TI_OFF_TYPE_ARGS), ti)
        }
        return
    }
    let ei = atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
    if (ei == 0u64) {
        return
    }
    let modPtr = timU32Ptr(ei + EI_OFF_MODIFIER)
    while (true) {
        let mod = atomicLoadAcquireU32(modPtr)
        if ((mod & (OM_MODIFIER_ENUM_CTOR | EI_MODIFIER_PARSED)) != 0u32) {
            return
        }
        if ((mod & EI_MODIFIER_PARSING) != 0u32) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
            continue
        }
        if (atomicCasValU32(modPtr, mod, mod | EI_MODIFIER_PARSING) == mod) {
            let ctorNum = UInt64(rawReadU32(ei + EI_OFF_CTOR_CNT))
            let ctors = dataRefOffset64(ei + EI_OFF_CTORS)
            if (ctorNum > 0u64 && ctors != 0u64) {
                let argSize = UInt32(tiTypeArgCount(ti))
                let typeArgs = rawReadU64(ti + TI_OFF_TYPE_ARGS)
                var idx = 0u64
                while (idx < ctorNum) {
                    let ctor = ctors + idx * ENUM_CTOR_INFO_BYTES
                    let fnAddr = rawReadU64(ctor + XM_ECI_OFF_TYPE_INFO)
                    if (fnAddr != 0u64) {
                        rawWriteU64(ctor + XM_ECI_OFF_TYPE_INFO, timExecGenericFn(fnAddr, argSize, typeArgs))
                    }
                    idx = idx + 1u64
                }
            }
            atomicStoreReleaseU32(modPtr, (mod & !EI_MODIFIER_PARSING) | EI_MODIFIER_PARSED)
            return
        }
    }
}

// Fast-path acquire check + lazy parse barrier so direct-symbol callers reaching
// a static enum TypeInfo before loaderIndexImageMetadata finishes never read a raw thunk.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func xmEnumInfoParsed(ti: UInt64): UInt64 {
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u64
    }
    let ei = atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
    if (ei != 0u64) {
        let mod = atomicLoadAcquireU32(timU32Ptr(ei + EI_OFF_MODIFIER))
        if ((mod & (EI_MODIFIER_PARSED | OM_MODIFIER_ENUM_CTOR)) != 0u32) {
            return ei
        }
        if ((mod & EI_MODIFIER_PARSING) != 0u32 || loaderIsStaticTypeInfo(ti) ||
            rawReadU64(ti + TI_OFF_SOURCE_GENERIC) != 0u64) {
            timParseStaticEnumCtor(ti)
            return atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
        }
        return ei
    }
    if (rawReadU64(ti + TI_OFF_SOURCE_GENERIC) != 0u64) {
        timParseStaticEnumCtor(ti)
        return atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
    }
    return 0u64
}

// Indexes all static TypeInfos, TypeTemplates, and OuterTypeExtensions from a loaded image.
// Static parent enum constructors are parsed lazily on first reflection access via
// `xmEnumInfoParsed(ti)` so image startup never eagerly materializes unused generic ctors.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIndexImageMetadata(hdr: UInt64): UInt64 {
    if (!cjHeaderIsValid(hdr)) {
        return 0u64
    }
    let mgr = timManager()
    if (mgr == 0u64) {
        return 0u64
    }
    var retiredHead = 0u64
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    let nTt = cjImageRecordCount(hdr, LOADER_KIND_TYPE_TEMPLATE)
    var i = 0u64
    while (i < nTt) {
        timRecordTtLocked(mgr, hdr, cjImageRecordAt(hdr, LOADER_KIND_TYPE_TEMPLATE, i))
        i = i + 1u64
    }
    let nTi = cjImageRecordCount(hdr, LOADER_KIND_TYPE_INFO)
    i = 0u64
    while (i < nTi) {
        timRecordTiLocked(mgr, hdr, cjImageRecordAt(hdr, LOADER_KIND_TYPE_INFO, i))
        i = i + 1u64
    }
    let outerRange = cjHeaderTable(hdr, CJ_TABLE_OUTER_TYPE_EXTENSIONS)
    let outerCnt = outerRange.size() >> 2u64
    i = 0u64
    while (i < outerCnt) {
        let slot = outerRange.begin + (i << 2u64)
        let rel = rawReadU32(slot)
        if (rel != 0u32) {
            let ed = extRelativeRef(slot)
            let _ = timRecordOuterLocked(mgr, hdr, ed, unsafe { CPointer<UInt64>(inout retiredHead) })
        }
        i = i + 1u64
    }
    timInvalidate()
    futexMutexUnlock(lock)
    timReleaseRetiredOuterSlabs(mgr, retiredHead)
    return nTi + nTt
}

// Only the writer uses GTDs. The fast map stores the finished TI, so the
// descriptor array can be compacted without moving reader-visible storage.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timMarkDependents(mgr: UInt64, removed: UInt64, template: Bool): Unit {
    if (removed == 0u64) { return }
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    let count = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    var i = 0u64
    while (i < count) {
        let d = descs + i * GTD_BYTES
        i += 1u64
        if (rawReadU32(d + GTD_OFF_STATUS) != 2u32) { continue }
        let ti = rawReadU64(d + GTD_OFF_TYPE_INFO)
        if (template) {
            if (rawReadU64(d + GTD_OFF_TT) != removed) { continue }
        } else if (rawReadU64(ti + TI_OFF_SUPER) != removed) {
            let args = rawReadU64(d + GTD_OFF_ARGS)
            let n = UInt64(rawReadU32(d + GTD_OFF_ARG_SIZE))
            var k = 0u64
            while (k < n && rawReadU64(args + k * 8u64) != removed) { k += 1u64 }
            if (k == n) {
                let fields = rawReadU64(ti + TI_OFF_FIELDS)
                let size = UInt64(readU16LE(ti + TI_OFF_FIELD_NUM))
                k = 0u64
                while (fields != 0u64 && k < size && rawReadU64(fields + k * 8u64) != removed) { k += 1u64 }
                if (fields == 0u64 || k == size) { continue }
            }
        }
        rawWriteU32(d + GTD_OFF_STATUS, 3u32)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timRetireGenerics(mgr: UInt64): Unit {
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    let count = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    let list = rawReadU64(mgr + TIM_OFF_TI_LIST)
    let n = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    // A nested instantiation can precede or follow its dependency.
    var changed = true
    while (changed) {
        changed = false
        var i = 0u64
        while (i < count) {
            let d = descs + i * GTD_BYTES
            i += 1u64
            if (rawReadU32(d + GTD_OFF_STATUS) != 3u32) { continue }
            changed = true
            rawWriteU32(d + GTD_OFF_STATUS, 0u32)
            let ti = rawReadU64(d + GTD_OFF_TYPE_INFO)
            timMarkDependents(mgr, ti, false)
            var j = 0u64
            while (j < n) {
                let ptr = list + j * CAT_BYTES + CAT_OFF_PTR
                if (rawReadU64(ptr) == ti) {
                    atomicStoreReleaseU64(timU64Ptr(ptr), 0u64)
                    break
                }
                j += 1u64
            }
        }
    }
    var kept = 0u64
    var i = 0u64
    while (i < count) {
        let d = descs + i * GTD_BYTES
        if (rawReadU32(d + GTD_OFF_STATUS) == 2u32) {
            if (i != kept) { timCopyBytes(descs + kept * GTD_BYTES, d, GTD_BYTES) }
            kept += 1u64
        }
        i += 1u64
    }
    rawWriteU64(mgr + TIM_OFF_DESC_COUNT, kept)
}

// Purges cached metadata entries belonging to `hdr` and invalidates the generic fast map.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPurgeImageMetadata(hdr: UInt64): UInt64 {
    let mgr = timManagerPeek()
    if (mgr == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    // A recursive builder keeps GTD pointers while it runs callbacks.
    while (timAcquire(mgr + TIM_OFF_BUILD_OWNER) != 0u64) {
        futexMutexUnlock(lock)
        let (safeIn, safeTok) = loaderEnterSafe()
        sysSchedYield()
        loaderLeaveSafe(safeIn, safeTok)
        futexMutexLock(lock)
    }
    let tiList = rawReadU64(mgr + TIM_OFF_TI_LIST)
    let tiCnt = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    var i = 0u64
    while (i < tiCnt) {
        let e = tiList + i * CAT_BYTES
        if (rawReadU64(e + CAT_OFF_HDR) == hdr) {
            let ti = rawReadU64(e + CAT_OFF_PTR)
            timMarkDependents(mgr, ti, false)
            if (rawReadU64(mgr + TIM_OFF_ANY_TI) == ti) { rawWriteU64(mgr + TIM_OFF_ANY_TI, 0u64) }
            if (rawReadU64(mgr + TIM_OFF_OBJ_TI) == ti) { rawWriteU64(mgr + TIM_OFF_OBJ_TI, 0u64) }
            rawWriteU64(e + CAT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + CAT_OFF_PTR), 0u64)
        }
        i = i + 1u64
    }
    let ttList = rawReadU64(mgr + TIM_OFF_TT_LIST)
    let ttCnt = rawReadU64(mgr + TIM_OFF_TT_COUNT)
    i = 0u64
    while (i < ttCnt) {
        let e = ttList + i * CAT_BYTES
        if (rawReadU64(e + CAT_OFF_HDR) == hdr) {
            timMarkDependents(mgr, rawReadU64(e + CAT_OFF_PTR), true)
            rawWriteU64(e + CAT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + CAT_OFF_PTR), 0u64)
        }
        i = i + 1u64
    }
    timRetireGenerics(mgr)
    let extList = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    let extCap = if (extList != 0u64) { rawReadU64(extList - OEXT_SLAB_HDR_BYTES) } else { 0u64 }
    let extCnt = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    i = 0u64
    while (i < extCnt && extList != 0u64) {
        let e = extList + i * OEXT_BYTES
        if (rawReadU64(e + OEXT_OFF_HDR) == hdr) {
            rawWriteU64(e + OEXT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + OEXT_OFF_ED), 0u64)
            timOuterBit(rawReadU64(e + OEXT_OFF_BUCKET), extCap, i, false)
        }
        i = i + 1u64
    }
    // Invalidate fast map slots & bump generation.
    let tableAddr = mgr + TIM_OFF_FAST_TABLE
    let slots = rawReadU64(tableAddr + TFM_TABLE_OFF_SLOTS)
    let cap = rawReadU64(tableAddr + TFM_TABLE_OFF_CAPACITY)
    i = 0u64
    while (i < cap) {
        atomicStoreReleaseU64(timU64Ptr(slots + i * 8u64), 0u64)
        i += 1u64
    }
    rawWriteU64(tableAddr + TFM_TABLE_OFF_SIZE, 0u64)
    let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION), 1u64)
    timInvalidate()
    futexMutexUnlock(lock)
    // Readers that followed an image pointer before detachment must finish
    // before dlclose. Never wait with the manager lock held across callbacks.
    // The RMW orders detachment before every later reader increment.
    if (atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 0u64) != 0u64) {
        while (timAcquire(mgr + TIM_OFF_READERS) != 0u64) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
        }
    }
    return 1u64
}

// ---------------------------------------------------------------------------
// Generic TypeInfo Creation (`CJ_MCC_GetOrCreateTypeInfo` & `ForReflect`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timCopyReflectInfo(tt: UInt64, ti: UInt64): Unit {
    let ttRi = rawReadU64(tt + TT_OFF_REFLECT_INFO)
    if (ttRi == 0u64) {
        return
    }
    if (omTemplateReflectIsEnable(tt) == 0u32) {
        rawWriteU64(ti + TI_OFF_REFLECT, ttRi)
        return
    }
    let instF = UInt64(readU16LE(ttRi + RI_OFF_INST_FIELD_CNT))
    let statF = UInt64(readU16LE(ttRi + RI_OFF_STAT_FIELD_CNT))
    let instM = UInt64(rawReadU32(ttRi + RI_OFF_INST_METHOD_CNT))
    let statM = UInt64(rawReadU32(ttRi + RI_OFF_STAT_METHOD_CNT))
    let riBytes = RI_OFF_BASE + (instF + statF + instM + statM) * 8u64
    let dstRi = loaderArenaAlloc(riBytes)
    if (dstRi == 0u64) {
        return
    }
    timCopyBytes(dstRi, ttRi, riBytes)
    let _ = omReflectSetFieldNames(dstRi, dataRefOffset64(ttRi + RI_OFF_FIELD_NAMES))
    rawWriteU64(dstRi + RI_OFF_DECLARING_GTI, rawReadU64(ttRi + RI_OFF_DECLARING_GTI))
    var idx = 0u32
    while (UInt64(idx) < instM) {
        let srcMi = omReflectGetInstanceMethodInfo(ttRi, idx)
        if (srcMi != 0u64) {
            let dstMi = loaderArenaAlloc(TL_MI_BYTES)
            if (dstMi != 0u64) {
                let _ = tiMethodInfoCopy(dstMi, srcMi, ti)
                let pCnt = UInt64(readU16LE(srcMi + MI_OFF_ACTUAL_PARAM_CNT))
                if (pCnt > 0u64) {
                    let pBuf = loaderArenaAlloc(pCnt * TL_PI_BYTES)
                    if (pBuf != 0u64) {
                        let _ = tiParameterInfosCopy(dstMi, srcMi, pBuf)
                    }
                }
                let _ = omReflectSetInstanceMethodInfo(dstRi, idx, dstMi)
            }
        }
        idx = idx + 1u32
    }
    idx = 0u32
    while (UInt64(idx) < statM) {
        let srcMi = omReflectGetStaticMethodInfo(ttRi, idx)
        if (srcMi != 0u64) {
            let dstMi = loaderArenaAlloc(TL_MI_BYTES)
            if (dstMi != 0u64) {
                let _ = tiMethodInfoCopy(dstMi, srcMi, ti)
                let pCnt = UInt64(readU16LE(srcMi + MI_OFF_ACTUAL_PARAM_CNT))
                if (pCnt > 0u64) {
                    let pBuf = loaderArenaAlloc(pCnt * TL_PI_BYTES)
                    if (pBuf != 0u64) {
                        let _ = tiParameterInfosCopy(dstMi, srcMi, pBuf)
                    }
                }
                let _ = omReflectSetStaticMethodInfo(dstRi, idx, dstMi)
            }
        }
        idx = idx + 1u32
    }
    rawWriteU64(ti + TI_OFF_REFLECT, dstRi)
}

// `TypeInfoManager::ParseEnumInfo` (`TypeInfoManager.cpp:1590-1695`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timParseEnumInfo(tt: UInt64, argSize: UInt32, args: UInt64, ti: UInt64): Unit {
    let curEi = atomicLoadAcquireU64(timU64Ptr(ti + TI_OFF_REFLECT))
    if (curEi != 0u64 && (atomicLoadAcquireU32(timU32Ptr(curEi + EI_OFF_MODIFIER)) & EI_MODIFIER_PARSED) != 0u32) {
        return
    }
    let ttEi = rawReadU64(tt + TT_OFF_REFLECT_INFO)
    if (ttEi == 0u64 || omTemplateIsEnumCtor(tt) != 0u32) {
        return
    }
    let ctorNum = UInt64(rawReadU32(ttEi + EI_OFF_CTOR_CNT))
    let srcCtors = dataRefOffset64(ttEi + EI_OFF_CTORS)
    if (omTemplateReflectIsEnable(tt) == 0u32) {
        let dbg = loaderArenaAlloc(16u64)
        if (dbg == 0u64) {
            return
        }
        timCopyBytes(dbg, ttEi, 16u64)
        if (ctorNum > 0u64 && srcCtors != 0u64) {
            let ctorsCopy = loaderArenaAlloc(ctorNum * ENUM_CTOR_INFO_BYTES)
            if (ctorsCopy != 0u64) {
                timCopyBytes(ctorsCopy, srcCtors, ctorNum * ENUM_CTOR_INFO_BYTES)
                let _ = omEnumDebugSetEnumCtors(dbg, ctorsCopy)
                var idx = 0u64
                while (idx < ctorNum) {
                    let srcC = srcCtors + idx * ENUM_CTOR_INFO_BYTES
                    let dstC = ctorsCopy + idx * ENUM_CTOR_INFO_BYTES
                    omSetRef(dstC, dataRefOffset64(srcC))
                    let fnAddr = rawReadU64(dstC + XM_ECI_OFF_TYPE_INFO)
                    if (fnAddr != 0u64) {
                        rawWriteU64(dstC + XM_ECI_OFF_TYPE_INFO, timExecGenericFn(fnAddr, argSize, args))
                    }
                    idx = idx + 1u64
                }
            }
        }
        rawWriteU32(dbg + EI_OFF_MODIFIER, rawReadU32(dbg + EI_OFF_MODIFIER) | EI_MODIFIER_PARSED)
        let _ = atomicCasValU64(timU64Ptr(ti + TI_OFF_REFLECT), curEi, dbg)
        return
    }
    let instM = UInt64(rawReadU32(ttEi + EI_OFF_INST_METHOD_CNT))
    let statM = UInt64(rawReadU32(ttEi + EI_OFF_STAT_METHOD_CNT))
    var eiBytes = EI_OFF_BASE + (instM + statM) * 8u64
    if (omEnumGetReflectVersion(ttEi) >= 2u32) {
        eiBytes = eiBytes + ctorNum * 8u64
    }
    let dstEi = loaderArenaAlloc(eiBytes)
    if (dstEi == 0u64) {
        return
    }
    timCopyBytes(dstEi, ttEi, eiBytes)
    if (ctorNum > 0u64 && srcCtors != 0u64) {
        let ctorsCopy = loaderArenaAlloc(ctorNum * ENUM_CTOR_INFO_BYTES)
        if (ctorsCopy != 0u64) {
            timCopyBytes(ctorsCopy, srcCtors, ctorNum * ENUM_CTOR_INFO_BYTES)
            let _ = omEnumDebugSetEnumCtors(dstEi, ctorsCopy)
            var idx = 0u64
            while (idx < ctorNum) {
                let srcC = srcCtors + idx * ENUM_CTOR_INFO_BYTES
                let dstC = ctorsCopy + idx * ENUM_CTOR_INFO_BYTES
                omSetRef(dstC, dataRefOffset64(srcC))
                let fnAddr = rawReadU64(dstC + XM_ECI_OFF_TYPE_INFO)
                if (fnAddr != 0u64) {
                    rawWriteU64(dstC + XM_ECI_OFF_TYPE_INFO, timExecGenericFn(fnAddr, argSize, args))
                }
                idx = idx + 1u64
            }
        }
    }
    if (omEnumGetReflectVersion(ttEi) != 0u32) {
        rawWriteU64(dstEi + EI_OFF_DECLARING_GTI, rawReadU64(ttEi + EI_OFF_DECLARING_GTI))
        var idx = 0u32
        while (UInt64(idx) < instM) {
            let srcMi = omEnumGetInstanceMethodInfo(ttEi, idx)
            if (srcMi != 0u64) {
                let dstMi = loaderArenaAlloc(TL_MI_BYTES)
                if (dstMi != 0u64) {
                    let _ = tiMethodInfoCopy(dstMi, srcMi, ti)
                    let pCnt = UInt64(readU16LE(srcMi + MI_OFF_ACTUAL_PARAM_CNT))
                    if (pCnt > 0u64) {
                        let pBuf = loaderArenaAlloc(pCnt * TL_PI_BYTES)
                        if (pBuf != 0u64) {
                            let _ = tiParameterInfosCopy(dstMi, srcMi, pBuf)
                        }
                    }
                    let _ = omEnumSetInstanceMethodInfo(dstEi, idx, dstMi)
                }
            }
            idx = idx + 1u32
        }
        idx = 0u32
        while (UInt64(idx) < statM) {
            let srcMi = omEnumGetStaticMethodInfo(ttEi, idx)
            if (srcMi != 0u64) {
                let dstMi = loaderArenaAlloc(TL_MI_BYTES)
                if (dstMi != 0u64) {
                    let _ = tiMethodInfoCopy(dstMi, srcMi, ti)
                    let pCnt = UInt64(readU16LE(srcMi + MI_OFF_ACTUAL_PARAM_CNT))
                    if (pCnt > 0u64) {
                        let pBuf = loaderArenaAlloc(pCnt * TL_PI_BYTES)
                        if (pBuf != 0u64) {
                            let _ = tiParameterInfosCopy(dstMi, srcMi, pBuf)
                        }
                    }
                    let _ = omEnumSetStaticMethodInfo(dstEi, idx, dstMi)
                }
            }
            idx = idx + 1u32
        }
    }
    rawWriteU32(dstEi + EI_OFF_MODIFIER, rawReadU32(dstEi + EI_OFF_MODIFIER) | EI_MODIFIER_PARSED)
    let _ = atomicCasValU64(timU64Ptr(ti + TI_OFF_REFLECT), curEi, dstEi)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timCalculateGcTib(ti: UInt64): Bool {
    let slots = tiGcTibSlots(ti)
    if (slots < 64u32) {
        let scratch = loaderArenaAlloc(8u64)
        if (scratch == 0u64) {
            return false
        }
        rawWriteU64(scratch, 0u64)
        if (tiGcTibBuild(ti, scratch) != 0u64) { return false }
        let bits = rawReadU64(scratch)
        rawWriteU64(ti + TI_OFF_GCTIB, bits | (1u64 << 63u64))
        return true
    }
    let numBytes = (UInt64(slots) + 7u64) >> 3u64
    let stdGcTib = loaderArenaAlloc(4u64 + numBytes)
    if (stdGcTib == 0u64) {
        return false
    }
    rawWriteU32(stdGcTib, UInt32(numBytes))
    if (tiGcTibBuild(ti, stdGcTib + 4u64) != 0u64) { return false }
    rawWriteU64(ti + TI_OFF_GCTIB, stdGcTib)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timBuildNewTypeInfo(tt: UInt64, argSize: UInt32, args: UInt64, shell: UInt64): UInt64 {
    let ti = if (shell != 0u64) { shell } else { loaderArenaAlloc(TYPE_INFO_BYTES) }
    if (ti == 0u64) {
        return 0u64
    }
    rawMemZero(ti, TYPE_INFO_BYTES)
    // Build canonical instantiation name via `tiNameBuild`.
    let nameLen = tiNameBuild(tt, argSize, args, 0u64)
    let nameBuf = loaderArenaAlloc(nameLen + 1u64)
    if (nameBuf == 0u64) {
        return 0u64
    }
    let _ = tiNameBuild(tt, argSize, args, nameBuf)
    rawWriteU8(nameBuf + nameLen, 0u8)
    rawWriteU64(ti + TI_OFF_NAME, nameBuf)

    let kindByte = rawReadU8(tt + OM_TT_OFF_TYPE)
    let kindI8 = Int8(kindByte)
    rawWriteU8(ti + TI_OFF_TYPE, kindByte)
    rawWriteU8(ti + TI_OFF_FLAG, rawReadU8(tt + TT_OFF_FLAG))
    timWriteU16LE(ti + TI_OFF_VALID_INHERIT_NUM, readU16LE(tt + TT_OFF_VALID_INHERIT_NUM))
    rawWriteU64(ti + TI_OFF_VEXT, rawReadU64(tt + TT_OFF_VEXT))
    rawWriteU64(ti + TI_OFF_SOURCE_GENERIC, tt)

    if (argSize > 0u32) {
        let argsBytes = UInt64(argSize) * 8u64
        let argsCopy = loaderArenaAlloc(argsBytes)
        if (argsCopy == 0u64) {
            return 0u64
        }
        timCopyBytes(argsCopy, args, argsBytes)
        rawWriteU64(ti + TI_OFF_TYPE_ARGS, argsCopy)
    }

    var fieldNum = readU16LE(tt + TT_OFF_FIELD_NUM)
    var typeArgNum = readU16LE(tt + TT_OFF_TYPE_ARGS_NUM)
    if (kindByte == XM_KIND_CFUNC) {
        typeArgNum = UInt16(argSize)
    } else if (kindByte == TL_KIND_TUPLE || kindI8 == META_KIND_FUNC || kindByte == XM_KIND_RAWARRAY) {
        fieldNum = UInt16(argSize)
        typeArgNum = UInt16(argSize)
    }
    timWriteU16LE(ti + TI_OFF_FIELD_NUM, fieldNum)
    rawWriteU8(ti + TI_OFF_TYPE_ARGS_NUM, UInt8(typeArgNum))

    if (kindByte == XM_KIND_RAWARRAY || kindByte == XM_KIND_CPOINTER) {
        if (argSize > 0u32) {
            rawWriteU64(ti + XM_TI_OFF_COMPONENT, rawReadU64(args))
        }
        rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, 8u32)
        rawWriteU8(ti + TI_OFF_ALIGN, 8u8)
    } else if (kindByte == XM_KIND_CFUNC) {
        rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, 8u32)
        rawWriteU8(ti + TI_OFF_ALIGN, 8u8)
    } else {
        let fnCount = UInt64(fieldNum)
        if (fnCount > 0u64) {
            let offsets = loaderArenaAlloc(fnCount * 4u64)
            let fields = loaderArenaAlloc(fnCount * 8u64)
            if (offsets == 0u64 || fields == 0u64) {
                return 0u64
            }
            rawMemZero(offsets, fnCount * 4u64)
            rawMemZero(fields, fnCount * 8u64)
            rawWriteU64(ti + TI_OFF_FIELD_OFFSETS, offsets)
            rawWriteU64(ti + TI_OFF_FIELDS, fields)
        }
        let state = loaderArenaAlloc(16u64)
        if (state == 0u64) { return 0u64 }
        rawWriteU32(state + TL_STATE_OFF_OFFSET, 0u32)
        rawWriteU32(state + TL_STATE_OFF_ALIGN, 1u32)
        rawWriteU32(state + TL_STATE_OFF_HAS_REF, 0u32)
        if (kindByte == TL_KIND_TUPLE || kindI8 == META_KIND_FUNC) {
            if (tiLayoutArgs(state, ti, argSize, args) != 0u64) { return 0u64 }
        } else {
            let fieldFns = rawReadU64(tt + TT_OFF_FIELD_FNS)
            if (fnCount != 0u64 && fieldFns == 0u64) { return 0u64 }
            var fIdx = 0u32
            while (UInt64(fIdx) < fnCount) {
                let fnPtr = rawReadU64(fieldFns + UInt64(fIdx) * 8u64)
                let fieldTi = timExecGenericFn(fnPtr, argSize, args)
                if (fieldTi == 0u64 || tiLayoutAdd(state, ti, fIdx, fieldTi) != 0u64) { return 0u64 }
                fIdx = fIdx + 1u32
            }
        }
        if (tiLayoutFinish(state, ti, TIM_SYNC_PAYLOAD_BYTES) != 0u64 || !timCalculateGcTib(ti)) {
            return 0u64
        }
        let superFn = rawReadU64(tt + TT_OFF_SUPER_FN)
        if (superFn != 0u64) {
            let sup = timExecGenericFn(superFn, argSize, args)
            rawWriteU64(ti + TI_OFF_SUPER, sup)
        }
        if (omIsEnumKind(kindByte)) {
            timParseEnumInfo(tt, argSize, args, ti)
        } else {
            timCopyReflectInfo(tt, ti)
        }
    }

    return ti
}

// `CJ_MCC_GetOrCreateTypeInfo(typeTemplate, argSize, typeArgs[]) -> TypeInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetOrCreateTypeInfo(tt: UInt64, argSize: UInt32, typeArgs: UInt64): UInt64 {
    // A single cache line covers the common arities. The sentinel is
    // not a valid TypeInfo address and distinguishes [a] from [a, null].
    if (typeArgs != 0u64 && (argSize == 1u32 || argSize == 2u32)) {
        let a = unsafe { timU64Ptr(typeArgs).read() }
        let b = if (argSize == 2u32) { unsafe { timU64Ptr(typeArgs + 8u64).read() } } else { !0u64 }
        let hash = timShortHash(tt, a, b)
        let epoch = timEpoch()
        var probe = 0u64
        while (probe < TIM_PROBES) {
            let slot = timGenericSlot(hash + probe * 64u64)
            if (timAcquire(slot) != epoch) { break }
            if (timMatch(slot, tt, a) && timAcquire(slot + 32u64) == b) {
                let result = timAcquire(slot + 24u64)
                if (timAcquire(slot) == epoch) { return result }
                break
            }
            probe += 1u64
        }
    }
    return timGenericMiss(tt, argSize, typeArgs)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGenericMiss(tt: UInt64, argSize: UInt32, typeArgs: UInt64): UInt64 {
    if (tt == 0u64 || (argSize > 0u32 && typeArgs == 0u64)) { return 0u64 }
    // Validate before hashing, allocating a descriptor or narrowing either
    // count. VArray's argSize describes its length, not its generic arity.
    let kind = rawReadU8(tt + OM_TT_OFF_TYPE)
    let variadic = kind == XM_KIND_CFUNC || kind == TL_KIND_TUPLE ||
        Int8(kind) == META_KIND_FUNC || kind == XM_KIND_RAWARRAY
    if (argSize > 255u32 || (!variadic && readU16LE(tt + TT_OFF_TYPE_ARGS_NUM) > 255u16)) { return 0u64 }
    let mgr = timManager()
    if (mgr == 0u64) { return 0u64 }
    let epoch = timEpoch()
    let genAddr = mgr + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION
    let genBefore = timAcquire(genAddr)
    let existing = timGenericLookup(mgr, tt, argSize, typeArgs)
    if (existing != 0u64 && timAcquire(genAddr) == genBefore) {
        timRememberGeneric(epoch, tt, argSize, typeArgs, existing)
        return existing
    }
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    // A recursive layout callback may use its own unfinished shell. Other
    // threads must wait for the entire graph (including mutual recursion)
    // before reading instance sizes, field offsets or GC bitmaps.
    let tid = piCurrentThreadId()
    while (rawReadU64(mgr + TIM_OFF_BUILD_OWNER) != 0u64 && rawReadU64(mgr + TIM_OFF_BUILD_OWNER) != tid) {
        futexMutexUnlock(lock)
        let (safeIn, safeTok) = loaderEnterSafe()
        let _ = sysSchedYield()
        loaderLeaveSafe(safeIn, safeTok)
        futexMutexLock(lock)
    }
    // A competing creator may have published while we waited.
    let hit = timGenericLookup(mgr, tt, argSize, typeArgs)
    if (hit != 0u64) {
        futexMutexUnlock(lock)
        return hit
    }
    let generation = timAcquire(mgr + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION)
    let nested = rawReadU64(mgr + TIM_OFF_BUILD_OWNER) == tid
    let ttUuid = timGetOrAssignTtUuid(mgr, tt)
    var stackUuids = VArray<UInt32, $256>(repeat: 0u32)
    let uuidsBuf = if (argSize > 0u32) {
        UInt64(unsafe { CPointer<UInt32>(inout stackUuids).toUIntNative() })
    } else {
        0u64
    }
    var i = 0u32
    while (i < argSize) {
        let argTi = rawReadU64(typeArgs + UInt64(i) * 8u64)
        let u = timArgumentIdLocked(mgr, argTi)
        rawWriteU32(uuidsBuf + UInt64(i) * 4u64, u)
        i = i + 1u32
    }
    let keyHash = tiKeyHash(ttUuid, uuidsBuf, argSize)
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    let descCnt = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    var foundDesc = 0u64
    var dIdx = 0u64
    while (dIdx < descCnt) {
        let d = descs + dIdx * GTD_BYTES
        if (rawReadU32(d + GTD_OFF_STATUS) != 0u32 &&
            rawReadU64(d + GTD_OFF_TYPE_INFO) != 0u64 &&
            rawReadU64(d + GTD_OFF_TT) == tt &&
            rawReadU32(d + GTD_OFF_HASH) == keyHash &&
            rawReadU32(d + GTD_OFF_TT_UUID) == ttUuid &&
            rawReadU32(d + GTD_OFF_ARG_SIZE) == argSize &&
            tiKeyIdsEqual(rawReadU64(d + GTD_OFF_ARG_UUIDS), uuidsBuf, argSize) != 0u32) {
            foundDesc = d
            break
        }
        dIdx = dIdx + 1u64
    }
    // An image may already own the specialization. Preserve its identity
    // across compiler callbacks, subtype checks and direct dispatch.
    var resultTi = 0u64
    if (foundDesc == 0u64 && argSize != 0u32) {
        let list = rawReadU64(mgr + TIM_OFF_TI_LIST)
        let count = rawReadU64(mgr + TIM_OFF_TI_COUNT)
        var idx = 0u64
        while (idx < count && resultTi == 0u64) {
            let e = list + idx * CAT_BYTES
            let ti = rawReadU64(e + CAT_OFF_PTR)
            if (ti != 0u64 && rawReadU64(ti + TI_OFF_SOURCE_GENERIC) == tt &&
                tiTypeArgCount(ti) == UInt64(argSize) && rawReadU64(ti + TI_OFF_TYPE_ARGS) != 0u64) {
                var k = 0u64
                while (k < UInt64(argSize) && tiTypeArg(ti, k) == rawReadU64(typeArgs + k * 8u64)) {
                    k += 1u64
                }
                if (k == UInt64(argSize)) {
                    resultTi = ti
                }
            }
            idx += 1u64
        }
    }
    if (foundDesc != 0u64) {
        resultTi = rawReadU64(foundDesc + GTD_OFF_TYPE_INFO)
    } else if (resultTi == 0u64) {
        var activeDescs = descs
        if (descCnt >= rawReadU64(mgr + TIM_OFF_DESC_CAP)) {
            activeDescs = timGrowDescsLocked(mgr)
            if (activeDescs == 0u64) {
                futexMutexUnlock(lock)
                return 0u64
            }
        }
        // Type-info construction can recursively request another generic
        // descriptor through the compiler callback.  Do not hold the manager
        // mutex across that callback: publish an initializing descriptor before
        // releasing it, so recursive requests reuse the same TypeInfo shell.
        let shell = loaderArenaAlloc(TYPE_INFO_BYTES)
        if (shell == 0u64) {
            futexMutexUnlock(lock)
            return 0u64
        }
        var persistedUuids = 0u64
        if (argSize > 0u32) {
            let uuidBytes = UInt64(argSize) * 4u64
            persistedUuids = loaderArenaAlloc(uuidBytes)
            if (persistedUuids == 0u64) {
                futexMutexUnlock(lock)
                return 0u64
            }
            rawMemCopy(persistedUuids, uuidsBuf, uuidBytes)
        }
        rawMemZero(shell, TYPE_INFO_BYTES)
        foundDesc = activeDescs + descCnt * GTD_BYTES
        rawMemZero(foundDesc, GTD_BYTES)
        rawWriteU32(foundDesc + GTD_OFF_HASH, keyHash)
        rawWriteU32(foundDesc + GTD_OFF_TT_UUID, ttUuid)
        rawWriteU32(foundDesc + GTD_OFF_ARG_SIZE, argSize)
        rawWriteU32(foundDesc + GTD_OFF_STATUS, 1u32)
        rawWriteU64(foundDesc + GTD_OFF_TT, tt)
        rawWriteU64(foundDesc + GTD_OFF_TYPE_INFO, shell)
        rawWriteU32(foundDesc + GTD_OFF_PENDING_UUID, timNextTiUuid(mgr))
        rawWriteU64(foundDesc + GTD_OFF_ARG_UUIDS, persistedUuids)
        rawWriteU64(mgr + TIM_OFF_DESC_COUNT, descCnt + 1u64)
        atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_BUILD_OWNER), tid)
        futexMutexUnlock(lock)
        resultTi = timBuildNewTypeInfo(tt, argSize, typeArgs, shell)
        futexMutexLock(lock)
        // Re-read TIM_OFF_DESCS: a nested recursive instantiation may have grown
        // and relocated the descriptor array while the lock was released.
        let curDescs = rawReadU64(mgr + TIM_OFF_DESCS)
        let curDesc = curDescs + descCnt * GTD_BYTES
        if (resultTi != 0u64) {
            rawWriteU32(curDesc + GTD_OFF_STATUS, 2u32)
            rawWriteU64(curDesc + GTD_OFF_TYPE_INFO, resultTi)
            rawWriteU64(curDesc + GTD_OFF_ARGS, rawReadU64(resultTi + TI_OFF_TYPE_ARGS))
        } else {
            // Only this builder can append descriptors. Discard the entire
            // unpublished suffix, including children pointing back to shell.
            rawWriteU64(mgr + TIM_OFF_DESC_COUNT, descCnt)
        }
        // The name catalog has lock-free readers too. A completed nested
        // descriptor can still refer back to an unfinished enclosing shell.
        if (!nested) {
            var idx = descCnt
            let end = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
            while (idx < end) {
                let d = curDescs + idx * GTD_BYTES
                let complete = rawReadU64(d + GTD_OFF_TYPE_INFO)
                if (complete != 0u64) {
                    atomicStoreReleaseU32(timU32Ptr(complete + TI_OFF_UUID), rawReadU32(d + GTD_OFF_PENDING_UUID))
                }
                idx += 1u64
            }
            atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_BUILD_OWNER), 0u64)
            idx = descCnt
            while (idx < end) {
                timRecordTiLocked(mgr, 0u64, rawReadU64(curDescs + idx * GTD_BYTES + GTD_OFF_TYPE_INFO))
                idx += 1u64
            }
        }
    }

    // Recursive callbacks may have dropped the lock. Never republish a
    // stale image identity or let a partially constructed graph escape.
    if (!nested && resultTi != 0u64 && generation == timAcquire(mgr + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION)) {
        timGenericInsert(mgr, tt, argSize, typeArgs, resultTi)
        timRememberGeneric(epoch, tt, argSize, typeArgs, resultTi)
    }
    futexMutexUnlock(lock)
    return resultTi
}

// Helper: resolves a `GenericTypeInfo` against a `CJArray` of concrete type args
// (`CompilerCalls.cpp:1719-1759`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timResolveGenericTypeFromArgs(gti: UInt64, dataBase: UInt64, argLen: UInt64, declaringGti: UInt64): UInt64 {
    if (gti == 0u64) {
        return 0u64
    }
    let kind = Int8(rawReadU8(gti + GTI_OFF_TYPE))
    if (kind == META_KIND_GENERIC_TI) {
        if (declaringGti != 0u64) {
            let declArgs = rawReadU64(declaringGti + GTI_OFF_ARGS_OR_CONSTRAINTS)
            var i = 0u64
            while (i < argLen && declArgs != 0u64) {
                if (rawReadU64(declArgs + i * 8u64) == gti) {
                    return rawReadU64(dataBase + i * 8u64)
                }
                i = i + 1u64
            }
        }
        return 0u64
    }
    if (kind != META_KIND_GENERIC_CUSTOM) {
        return gti
    }
    let len = UInt64(rawReadU8(gti + GTI_OFF_ARGS_NUM))
    if (len == 0u64 || len > 256u64) {
        return 0u64
    }
    var tmpArr = VArray<UInt64, $256>(repeat: 0u64)
    let tmp = UInt64(unsafe { CPointer<UInt64>(inout tmpArr).toUIntNative() })
    let gArgs = rawReadU64(gti + GTI_OFF_ARGS_OR_CONSTRAINTS)
    var i = 0u64
    while (i < len) {
        let sub = rawReadU64(gArgs + i * 8u64)
        let resolved = timResolveGenericTypeFromArgs(sub, dataBase, argLen, declaringGti)
        if (resolved == 0u64) {
            return 0u64
        }
        rawWriteU64(tmp + i * 8u64, resolved)
        i = i + 1u64
    }
    return loaderGetOrCreateTypeInfo(rawReadU64(gti + GTI_OFF_SOURCE_GENERIC), UInt32(len), tmp)
}

// `CJ_MCC_GetOrCreateTypeInfoForReflect(tt, args: CJArray*) -> TypeInfo*`
// (`CompilerCalls.cpp:1775-1820`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetOrCreateTypeInfoForReflect(tt: UInt64, args: UInt64): UInt64 {
    if (tt == 0u64 || args == 0u64) {
        return 0u64
    }
    let rawPtr = refReadOop(args, args)
    let start = rawReadU64(args + 8u64)
    let len = rawReadU64(args + 16u64)
    if (rawPtr == 0u64 || len == 0u64 || len > 255u64 ||
        miArrayViewInBounds(start, len, rawReadU64(rawPtr + 8u64)) == 0u32) { return 0u64 }
    let kind = rawReadU8(tt + OM_TT_OFF_TYPE)
    if (kind == XM_KIND_RAWARRAY || kind == XM_KIND_VARRAY || kind == XM_KIND_CPOINTER) {
        if (len != 1u64) { return 0u64 }
    } else if (UInt64(readU16LE(tt + TT_OFF_TYPE_ARGS_NUM)) != len) {
        return 0u64
    }
    let ri = rawReadU64(tt + TT_OFF_REFLECT_INFO)
    if (ri == 0u64) { return 0u64 }
    let declGti = rawReadU64(ri + RI_OFF_DECLARING_GTI)
    if (declGti == 0u64 || UInt64(rawReadU8(declGti + GTI_OFF_ARGS_NUM)) < len) { return 0u64 }
    let gArgs = rawReadU64(declGti + GTI_OFF_ARGS_OR_CONSTRAINTS)
    if (gArgs == 0u64) { return 0u64 }
    let dataBase = rawPtr + 16u64 + start * 8u64
    var idx = 0u64
    while (idx < len) {
        let actualTi = rawReadU64(dataBase + idx * 8u64)
        let paramGti = rawReadU64(gArgs + idx * 8u64)
        if (actualTi == 0u64 || tiIsGeneric(actualTi) || paramGti == 0u64) { return 0u64 }
        let cCnt = UInt64(rawReadU32(paramGti + GTI_OFF_CONSTRAINT_NUM))
        let cArr = rawReadU64(paramGti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        if (cCnt != 0u64 && cArr == 0u64) { return 0u64 }
        var cIdx = 0u64
        while (cIdx < cCnt) {
            var cTi = rawReadU64(cArr + cIdx * 8u64)
            if (cTi != 0u64 && tiIsGeneric(cTi)) {
                cTi = timResolveGenericTypeFromArgs(cTi, dataBase, len, declGti)
            }
            if (!timSatisfiesConstraint(actualTi, cTi)) { return 0u64 }
            cIdx += 1u64
        }
        idx += 1u64
    }
    return loaderGetOrCreateTypeInfo(tt, UInt32(len), dataBase)
}

// ---------------------------------------------------------------------------
// VMT / ExtensionData Update & Dynamic Interface Dispatch
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func edResolveInterface(ed: UInt64, ti: UInt64): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    if (rawReadU8(ed + ED_OFF_INTERFACE_TYPE_INFO_FLAG) != 0u8) {
        return rawReadU64(ed + ED_OFF_INTERFACE_TYPE_INFO)
    }
    let fnAddr = rawReadU64(ed + ED_OFF_INTERFACE_TYPE_INFO)
    if (fnAddr == 0u64 || ti == 0u64) {
        return 0u64
    }
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind == XM_KIND_CPOINTER || kind == XM_KIND_RAWARRAY) {
        return timExecGenericFn(fnAddr, 1u32, ti + XM_TI_OFF_COMPONENT)
    }
    return timExecGenericFn(fnAddr, UInt32(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM)), rawReadU64(ti + TI_OFF_TYPE_ARGS))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func edMatchesWhere(ed: UInt64, ti: UInt64): Bool {
    let whereFn = rawReadU64(ed + ED_OFF_WHERE_COND_FN)
    if (whereFn == 0u64) {
        return true
    }
    if (ti == 0u64) {
        return false
    }
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    let res = if (kind == XM_KIND_CPOINTER || kind == XM_KIND_RAWARRAY) {
        timExecGenericFn(whereFn, 1u32, ti + XM_TI_OFF_COMPONENT)
    } else {
        timExecGenericFn(whereFn, UInt32(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM)), rawReadU64(ti + TI_OFF_TYPE_ARGS))
    }
    return (res & 1u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func edTargetMatchesTi(ed: UInt64, ti: UInt64): Bool {
    if (ed == 0u64 || ti == 0u64) {
        return false
    }
    let target = rawReadU64(ed + ED_OFF_TARGET)
    if (rawReadU32(ed + ED_OFF_ARG_NUM) == 0u32) {
        if (target == ti) {
            return true
        }
        let u1 = timTiUuid(ti)
        let u2 = if (target != 0u64) { timTiUuid(target) } else { 0u32 }
        return u1 != 0u32 && u1 == u2
    }
    let src = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    if (src == 0u64 || target == 0u64) {
        return false
    }
    if (src == target) {
        return true
    }
    let u1 = timTemplateUuid(src)
    let u2 = timTemplateUuid(target)
    return u1 != 0u32 && u1 == u2
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timSameType(a: UInt64, b: UInt64): Bool {
    if (a == 0u64 || b == 0u64) { return false }
    if (a == b) { return true }
    let uuid = timTiUuid(a)
    if (uuid != 0u32 && uuid == timTiUuid(b)) { return true }
    // Separately linked images emit private copies of closed generic
    // specializations. Their local UUIDs differ even for the same template.
    let tt = rawReadU64(a + TI_OFF_SOURCE_GENERIC)
    return tt != 0u64 && tt == rawReadU64(b + TI_OFF_SOURCE_GENERIC) &&
        typeInfoNameSame(rawReadU64(a + TI_OFF_NAME), rawReadU64(b + TI_OFF_NAME))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindExtensionDataAny(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    if (ti == 0u64 || itf == 0u64) { return 0u64 }
    // Fast direct lookup on `ti` itself first (never walk into superclasses
    // before checking conditional/dynamic/outer extensions on `ti`).
    let direct = findDirectExtensionData(ti, itf)
    if (direct != 0u64 || tiIsGeneric(ti)) {
        return direct
    }
    // Check dynamic/generic ExtensionData entries on hierarchy `vExtensionDataStart`.
    var cur = ti
    var hops = 0u64
    while (cur != 0u64 && hops < 65536u64) {
        let entries = tiVExtensionDataStart(cur)
        // validInheritNum bounds the superclass prefix only. Interface
        // records follow it until the target changes (ResolveInnerExtensionDefs).
        var i = 0u64
        while (entries != 0u64) {
            let ed = rawReadU64(entries + i * 8u64)
            if (ed == 0u64 || !edTargetMatchesTi(ed, cur)) {
                break
            }
            let fixed = extensionInterfaceType(ed)
            if (fixed != 0u64 && fixed != itf && !timSameType(fixed, itf)) {
                i = i + 1u64
                continue
            }
            if (rawReadU64(ed + ED_OFF_WHERE_COND_FN) != 0u64) { unsafe { unstable.write(1u64) } }
            if (edMatchesWhere(ed, cur)) {
                let edItf = if (fixed != 0u64) { fixed } else { edResolveInterface(ed, cur) }
                if (edItf == itf || timSameType(edItf, itf)) {
                    return ed
                }
            }
            i = i + 1u64
        }
        let outer = timFindOuterExtension(cur, itf, unstable)
        if (outer != 0u64) { return outer }
        cur = rawReadU64(cur + TI_OFF_SUPER)
        hops = hops + 1u64
    }
    return 0u64
}

// Index of the lowest set bit in a nonempty word.
@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFirstBit(bits: UInt64): UInt64 {
    let low = bits & (0u64 - bits)
    var bit = 0u64
    if ((low & 0xffff_ffff_0000_0000u64) != 0u64) { bit += 32u64 }
    if ((low & 0xffff_0000_ffff_0000u64) != 0u64) { bit += 16u64 }
    if ((low & 0xff00_ff00_ff00_ff00u64) != 0u64) { bit += 8u64 }
    if ((low & 0xf0f0_f0f0_f0f0_f0f0u64) != 0u64) { bit += 4u64 }
    if ((low & 0xcccc_cccc_cccc_ccccu64) != 0u64) { bit += 2u64 }
    if ((low & 0xaaaa_aaaa_aaaa_aaaau64) != 0u64) { bit += 1u64 }
    return bit
}

// Merge concrete, generic template and unresolved candidates by original
// slot number, including holes reused after unload. No callback runs under
// the writer lock, and the caller's reader pin protects the acquired ED.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindOuterExtension(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    let mgr = timManagerPeek()
    if (mgr == 0u64) { return 0u64 }
    let list = timAcquire(mgr + TIM_OFF_EXT_LIST)
    if (list == 0u64) { return 0u64 }
    let cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
    let sumWords = cap >> 12u64
    let exact = timOuterBucket(list, cap, timTiUuid(ti), false)
    let generic = timOuterBucket(list, cap, timTemplateUuid(rawReadU64(ti + TI_OFF_SOURCE_GENERIC)), true)
    let fallback = timOuterBucket(list, cap, 0u32, false)
    var s = 0u64
    while (s < sumWords) {
        let sOff = s * 8u64
        var groups = timAcquire(exact + sOff) | timAcquire(generic + sOff) | timAcquire(fallback + sOff)
        while (groups != 0u64) {
            let gBit = timFirstBit(groups)
            groups = groups & (groups - 1u64)
            let group = s * 64u64 + gBit
            let off = (sumWords + group) * 8u64
            var bits = timAcquire(exact + off) | timAcquire(generic + off) | timAcquire(fallback + off)
            while (bits != 0u64) {
                let i = group * 64u64 + timFirstBit(bits)
                bits = bits & (bits - 1u64)
                let ed = timAcquire(list + i * OEXT_BYTES + OEXT_OFF_ED)
                if (!edTargetMatchesTi(ed, ti)) { continue }
                let fixed = extensionInterfaceType(ed)
                if (fixed != 0u64 && fixed != itf && !timSameType(fixed, itf)) { continue }
                if (rawReadU64(ed + ED_OFF_WHERE_COND_FN) != 0u64) { unsafe { unstable.write(1u64) } }
                if (!edMatchesWhere(ed, ti)) { continue }
                let edItf = if (fixed != 0u64) { fixed } else { edResolveInterface(ed, ti) }
                if (edItf == itf || timSameType(edItf, itf)) { return ed }
            }
        }
        s += 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func edIsUpdated(ed: UInt64): Bool {
    return (atomicLoadAcquireU32(timU32Ptr(ed + 4u64)) & ED_FLAG_UPDATED_BITS) == ED_FLAG_UPDATED_BITS
}

// `CJ_MCC_UpdateVMT(ti, itf, extensionData)` (`MClass.cpp:751-859`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderUpdateVMT(ti: UInt64, itf: UInt64, ed: UInt64): UInt64 {
    if (ti == 0u64 || itf == 0u64 || ed == 0u64) {
        return 0u64
    }
    if (edIsUpdated(ed)) {
        return 1u64
    }
    let selfUuid = timTiUuid(ti)
    let itfUuid = timTiUuid(itf)
    if (selfUuid != 0u32 && selfUuid == itfUuid) {
        return 1u64
    }
    let itfVext = tiVExtensionDataStart(itf)
    if (itfVext == 0u64) {
        return 0u64
    }
    let itfExt = if (tiIsInterface(itf)) {
        rawReadU64(itfVext)
    } else {
        let vn = tiValidInheritNum(itf)
        if (vn > 0u64) { rawReadU64(itfVext + (vn - 1u64) * 8u64) } else { 0u64 }
    }
    if (itfExt == 0u64) {
        return 0u64
    }
    let itfFtSize = UInt64(readU16LE(itfExt + ED_OFF_FUNC_TABLE_SIZE))
    let wordPtr = timU32Ptr(ed + 4u64)
    while (!edIsUpdated(ed)) {
        let cur = atomicLoadAcquireU32(wordPtr)
        if ((cur & ED_FLAG_UPDATED_BITS) == ED_FLAG_UPDATED_BITS) {
            return 1u64
        }
        if ((cur & ED_FLAG_LOCK_BIT) != 0u32) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
            continue
        }
        let locked = (cur & !ED_FLAG_UPDATED_BITS) | ED_FLAG_LOCK_BIT
        if (atomicCasValU32(wordPtr, cur, locked) != cur) {
            continue
        }
        let ftSize = UInt64(locked >> 16u32)
        var publish = locked
        if (ftSize < itfFtSize) {
            var source = itfExt
            let sup = rawReadU64(ti + TI_OFF_SUPER)
            if (sup != 0u64) {
                let mgr = timManagerPeek()
                if (mgr != 0u64) { let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64) }
                var ignored = 0u64
                let supEd = timFindExtensionDataAny(sup, itf, unsafe { CPointer<UInt64>(inout ignored) })
                if (supEd != 0u64 && supEd != ed) {
                    if (!edIsUpdated(supEd)) {
                        let _ = loaderUpdateVMT(sup, itf, supEd)
                    }
                    if (UInt64(readU16LE(supEd + ED_OFF_FUNC_TABLE_SIZE)) >= itfFtSize) {
                        source = supEd
                    }
                }
                if (mgr != 0u64) { let _ = atomicFetchSubU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64) }
            }
            let hasOuterFast = (rawReadU8(ed + ED_OFF_FLAG) & ED_FLAG_OUTER_TI_FAST_PATH) != 0u8
            let tableBytes = itfFtSize * 8u64
            let allocBytes = if (hasOuterFast) { tableBytes * 2u64 } else { tableBytes }
            let newFt = loaderArenaAlloc(allocBytes)
            if (newFt == 0u64) {
                atomicStoreReleaseU32(wordPtr, cur)
                return 0u64
            } else {
                let oldFt = rawReadU64(ed + ED_OFF_FUNC_TABLE)
                let srcFt = rawReadU64(source + ED_OFF_FUNC_TABLE)
                if (ftSize > 0u64 && oldFt != 0u64) {
                    timCopyBytes(newFt, oldFt, ftSize * 8u64)
                }
                if (srcFt != 0u64) {
                    timCopyBytes(newFt + ftSize * 8u64, srcFt + ftSize * 8u64, (itfFtSize - ftSize) * 8u64)
                }
                if (hasOuterFast) {
                    let newOuter = newFt + tableBytes
                    if (ftSize > 0u64 && oldFt != 0u64) {
                        timCopyBytes(newOuter, oldFt + ftSize * 8u64, ftSize * 8u64)
                    }
                    rawMemZero(newOuter + ftSize * 8u64, (itfFtSize - ftSize) * 8u64)
                }
                rawWriteU64(ed + ED_OFF_FUNC_TABLE, newFt)
                publish = (locked & 0xffffu32) | (UInt32(itfFtSize) << 16u32)
            }
        }
        // Release-publish updated flag (bits 1&2 = 11).
        atomicStoreReleaseU32(wordPtr, publish | ED_FLAG_UPDATED_BITS)
        return 1u64
    }
    return 1u64
}

// `CJ_MCC_GetMTable(ti, itf) -> FuncPtr*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetMTable(ti: UInt64, itf: UInt64): UInt64 {
    // No valid method has this index. Cache table-only calls without
    // evaluating an outer TypeInfo callback that the caller did not request.
    return loaderGetMTableAndOuterTI(ti, itf, !0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timDispatchEntry(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    let ed = timFindExtensionDataAny(ti, itf, unstable)
    if (ed != 0u64 && !edIsUpdated(ed) && loaderUpdateVMT(ti, itf, ed) == 0u64) {
        return 0u64
    }
    return ed
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func timIsSelf(ti: UInt64, itf: UInt64): Bool {
    if (ti == 0u64 || itf == 0u64) { return false }
    if (ti == itf) { return true }
    if (tiIsGeneric(ti) || tiIsGeneric(itf)) { return false }
    let id = timTiUuid(ti)
    return id != 0u32 && id == timTiUuid(itf)
}

// `CJ_MCC_GetMethodOuterTI(ti, itf, index) -> TypeInfo*`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderGetMethodOuterTI(ti: UInt64, itf: UInt64, index: UInt64): UInt64 {
    if (ti == itf) { return ti }
    var outer = 0u64
    let _ = loaderGetMTableAndOuterTI(ti, itf, index, unsafe { UInt64(CPointer<UInt64>(inout outer).toUIntNative()) })
    return outer
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterTI(ti: UInt64, itf: UInt64, index: UInt64, ed: UInt64, unstable: CPointer<UInt64>): UInt64 {
    if (ed == 0u64 || tiIsGeneric(ti)) { return 0u64 }
    let ftSize = UInt64(readU16LE(ed + ED_OFF_FUNC_TABLE_SIZE))
    if (index >= ftSize) {
        return 0u64
    }
    let ft = rawReadU64(ed + ED_OFF_FUNC_TABLE)
    if (ft == 0u64) {
        return 0u64
    }
    let entry = if ((rawReadU8(ed + ED_OFF_FLAG) & ED_FLAG_OUTER_TI_FAST_PATH) != 0u8) {
        rawReadU64(ft + ftSize * 8u64 + index * 8u64)
    } else { 0u64 }
    if (entry == 0u64) {
        let sup = rawReadU64(ti + TI_OFF_SUPER)
        if (sup != 0u64 && sup != ti) {
            let inherited = timDispatchEntry(sup, itf, unstable)
            if (inherited != 0u64 && index < UInt64(readU16LE(inherited + ED_OFF_FUNC_TABLE_SIZE))) {
                let parentFt = rawReadU64(inherited + ED_OFF_FUNC_TABLE)
                if (parentFt != 0u64 && rawReadU64(parentFt + index * 8u64) == rawReadU64(ft + index * 8u64)) {
                    if (timIsSelf(sup, itf)) { return sup }
                    return timOuterTI(sup, itf, index, inherited, unstable)
                }
            }
        }
        return ti
    }
    // Resolve the receiver superTi matching `ed`'s target. Both open generic
    // targets (`argNum > 0`) and closed generic instance targets (e.g.
    // `extend R<Int64> <: I`, where `InterfaceExtensionDef.cj` emits `argNum == 0`
    // while still populating outer slots with `GetOuterTiFn` callbacks) must invoke
    // `outerTiFunc(childTi)`; concrete non-generic targets return `entry` directly.
    var child = ti
    if (!edTargetMatchesTi(ed, child)) {
        var cur = rawReadU64(child + TI_OFF_SUPER)
        var hops = 0u64
        while (cur != 0u64 && cur != child && hops < 64u64) {
            if (edTargetMatchesTi(ed, cur) && edMatchesWhere(ed, cur)) {
                child = cur
                break
            }
            let next = rawReadU64(cur + TI_OFF_SUPER)
            if (next == cur) { break }
            cur = next
            hops += 1u64
        }
    }
    if (entry == 1u64 || (!tiIsGeneric(child) && !tiIsGenericInstance(child))) {
        return entry
    }
    // Generic or closed-generic-instance receiver: `OuterTiUnion.outerTiFunc(childTi)` (`ExtensionData.h:98`).
    return asmCallFn3(entry, child, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timDispatchMiss(ti: UInt64, itf: UInt64, index: UInt64, out: UInt64): UInt64 {
    let mgr = timManager()
    if (mgr == 0u64 || ti == 0u64 || itf == 0u64) {
        if (out != 0u64) { rawWriteU64(out, 0u64) }
        return 0u64
    }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let epoch = timEpoch()
    let ready = timCacheable(mgr, ti, itf)
    var dynamicWhere = 0u64
    let unstable = unsafe { CPointer<UInt64>(inout dynamicWhere) }
    let ed = timDispatchEntry(ti, itf, unstable)
    let table = if (ed == 0u64) { 0u64 } else { rawReadU64(ed + ED_OFF_FUNC_TABLE) }
    if (out != 0u64) {
        let outer = if (timIsSelf(ti, itf)) { ti } else { timOuterTI(ti, itf, index, ed, unstable) }
        rawWriteU64(out, outer)
        if (ready && dynamicWhere == 0u64 && table != 0u64 && outer != 0u64 && edIsUpdated(ed)) {
            timRemember(epoch, ti, itf, table, true, index, outer)
        }
    } else if (ready && dynamicWhere == 0u64 && table != 0u64 && edIsUpdated(ed)) {
        timRemember(epoch, ti, itf, table, true, index, 0u64)
    }
    let _ = atomicFetchSubU64(readers, 1u64)
    return table
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderIsSubType(ti: UInt64, target: UInt64): Bool {
    return timLookupSubtype(ti, target) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSubtypeMiss(ti: UInt64, target: UInt64): UInt32 {
    let mgr = timManager()
    if (mgr == 0u64) { return 0u32 }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let epoch = timEpoch()
    let ready = timCacheable(mgr, ti, target) && (tiIsInterface(target) || tiIsClass(target))
    var dynamicWhere = 0u64
    let unstable = unsafe { CPointer<UInt64>(inout dynamicWhere) }
    let result = timSubtypeSlow(ti, target, unstable)
    if (ready && dynamicWhere == 0u64) {
        timRemember(epoch, ti, target, UInt64(result), false, 0u64, 0u64)
    }
    let _ = atomicFetchSubU64(readers, 1u64)
    return result
}

// `CJ_MCC_IsTupleTypeOf(obj, typeInfo, targetTypeInfo) -> Bool` (`CompilerCalls.cpp:2350-2417`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderIsTupleTypeOfImpl(baseObj: UInt64, dataPtr: UInt64, typeInfo: UInt64, targetTypeInfo: UInt64): Bool {
    if (dataPtr == 0u64 || targetTypeInfo == 0u64 || !tiIsTuple(targetTypeInfo)) {
        return false
    }
    var ti = typeInfo
    var base = 0u64
    if (ti == 0u64) {
        ti = rawReadU64(dataPtr) & FI_HEADER_ADDRESS_MASK
        base = 8u64
    }
    if (ti == 0u64 || !tiIsTuple(ti)) {
        return false
    }
    let u1 = timTiUuid(ti)
    let u2 = timTiUuid(targetTypeInfo)
    if (ti == targetTypeInfo || (u1 != 0u32 && u1 == u2)) {
        return true
    }
    let fieldNum = UInt64(readU16LE(ti + TI_OFF_FIELD_NUM))
    if (fieldNum != UInt64(readU16LE(targetTypeInfo + TI_OFF_FIELD_NUM))) {
        return false
    }
    let offsets = rawReadU64(ti + TI_OFF_FIELD_OFFSETS)
    let fields = rawReadU64(ti + TI_OFF_FIELDS)
    let targetFields = rawReadU64(targetTypeInfo + TI_OFF_FIELDS)
    if (fieldNum > 0u64 && (offsets == 0u64 || fields == 0u64 || targetFields == 0u64)) {
        return false
    }
    var idx = 0u64
    while (idx < fieldNum) {
        let fieldTi = rawReadU64(fields + idx * 8u64)
        let targetFieldTi = rawReadU64(targetFields + idx * 8u64)
        if (fieldTi == 0u64 || targetFieldTi == 0u64) {
            return false
        }
        let off = UInt64(rawReadU32(offsets + idx * 4u64)) + base
        if (tlIsRef(targetFieldTi)) {
            if (!tiIsClass(fieldTi) && !tiIsInterface(fieldTi) && !tiIsFunc(fieldTi)) {
                return false
            }
            let slotAddr = dataPtr + off
            let oopHook = loaderGetRuntimeHook(LOADER_HOOK_OOP_LOAD)
            let curObj = if (oopHook != 0u64) {
                asmCallFn3(oopHook, baseObj, slotAddr, 0u64)
            } else {
                rawReadU64(slotAddr)
            }
            if (curObj == 0u64) {
                return false
            }
            let curTi = rawReadU64(curObj) & FI_HEADER_ADDRESS_MASK
            if (curTi == 0u64 || !loaderIsSubType(curTi, targetFieldTi)) {
                return false
            }
        } else if (tiIsTuple(targetFieldTi)) {
            if (!tiIsTuple(fieldTi) || !loaderIsTupleTypeOfImpl(baseObj, dataPtr + off, fieldTi, targetFieldTi)) {
                return false
            }
        } else if (!loaderIsSubType(fieldTi, targetFieldTi)) {
            return false
        }
        idx = idx + 1u64
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIsTupleTypeOf(obj: UInt64, typeInfo: UInt64, targetTypeInfo: UInt64): Bool {
    return loaderIsTupleTypeOfImpl(obj, obj, typeInfo, targetTypeInfo)
}

// ---------------------------------------------------------------------------
// Qualified-Name Normalization & TypeInfo / TypeTemplate Lookup
// ---------------------------------------------------------------------------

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

// ---------------------------------------------------------------------------
// Interface Enumeration (`CJ_MCC_GetNumOfInterface` / `CJ_MCC_GetInterface`)
// ---------------------------------------------------------------------------

// Walks all unique interfaces implemented by `ti` (or interface upper bounds for
// `GenericTypeInfo`), returning the count when `wantIdx == 0xFFFF_FFFF` or the
// `wantIdx`-th interface `TypeInfo*` otherwise (`CjFileLoader.cpp:1206-1244`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timEnumInterfaces(ti: UInt64, wantIdx: UInt32): UInt64 {
    let mgr = timManager()
    if (mgr == 0u64) { return 0u64 }
    // Match dispatch lookup's lifetime protocol. An extension callback
    // may re-enter the loader, so never hold the writer mutex here.
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let result = timEnumInterfacesImpl(ti, wantIdx)
    let _ = atomicFetchSubU64(readers, 1u64)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timEnumInterfacesImpl(ti: UInt64, wantIdx: UInt32): UInt64 {
    if (ti == 0u64) {
        return 0u64
    }
    if (tiIsGeneric(ti)) {
        if (tiType(ti) != TI_KIND_GENERIC_TI) {
            return 0u64
        }
        let cCnt = rawReadU32(ti + GTI_OFF_CONSTRAINT_NUM)
        let cArr = rawReadU64(ti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        var found = 0u32
        var i = 0u32
        while (i < cCnt && cArr != 0u64) {
            let c = rawReadU64(cArr + UInt64(i) * 8u64)
            if (tiIsInterface(c)) {
                if (wantIdx != 0xFFFF_FFFFu32 && found == wantIdx) {
                    return c
                }
                found = found + 1u32
            }
            i = i + 1u32
        }
        return if (wantIdx == 0xFFFF_FFFFu32) { UInt64(found) } else { 0u64 }
    }

    var seen = TimBoundList()
    var cur = ti
    var hops = 0u64
    while (cur != 0u64 && hops < 65536u64 && !seen.failed) {
        seen.addInner(cur)
        seen.addOuter(cur)
        cur = rawReadU64(cur + TI_OFF_SUPER)
        hops += 1u64
    }
    let result = if (seen.failed) { 0u64 } else if (wantIdx == 0xFFFF_FFFFu32) {
        seen.count
    } else if (UInt64(wantIdx) < seen.count) {
        rawReadU64(seen.data + UInt64(wantIdx) * 8u64)
    } else { 0u64 }
    seen.release()
    return result
}

// Temporary, deduplicated worklist. A fixed cap could silently discard a
// bound declaring a static member. Keep this off the permanent loader arena.
struct TimBoundList {
    var data = 0u64
    var count = 0u64
    var bytes = 0u64
    var failed = false

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    func release(): Unit {
        if (data != 0u64) { let _ = sysMunmap(data, bytes) }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func add(ti: UInt64): Unit {
        if (failed || ti == 0u64) { return }
        if (tiIsGeneric(ti)) { failed = true; return }
        let uuid = timTiUuid(ti)
        var i = 0u64
        while (i < count) {
            let other = rawReadU64(data + i * 8u64)
            if (other == ti || (uuid != 0u32 && timTiUuid(other) == uuid)) { return }
            i += 1u64
        }
        if (count * 8u64 == bytes) {
            let size = if (bytes == 0u64) { 4096u64 } else { bytes * 2u64 }
            let buf = anonMap(size)
            if (buf == 0u64) { failed = true; return }
            if (data != 0u64) {
                timCopyBytes(buf, data, bytes)
                release()
            }
            data = buf
            bytes = size
        }
        rawWriteU64(data + count * 8u64, ti)
        count += 1u64
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addExtension(ed: UInt64, ti: UInt64): Unit {
        if (edMatchesWhere(ed, ti)) {
            let itf = edResolveInterface(ed, ti)
            if (tiIsInterface(itf)) { add(itf) }
        }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addInner(ti: UInt64): Unit {
        let entries = tiVExtensionDataStart(ti)
        // validInheritNum covers only the prefix. Like subtype lookup,
        // stop at the first record belonging to another type.
        var i = 0u64
        while (entries != 0u64 && !failed) {
            let ed = rawReadU64(entries + i * 8u64)
            if (ed == 0u64 || !edTargetMatchesTi(ed, ti)) { break }
            addExtension(ed, ti)
            i += 1u64
        }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addOuter(ti: UInt64): Unit {
        let mgr = timManagerPeek()
        if (mgr == 0u64) { return }
        let list = timAcquire(mgr + TIM_OFF_EXT_LIST)
        if (list == 0u64) { return }
        let cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
        let n = timAcquire(mgr + TIM_OFF_EXT_COUNT)
        let limit = if (n < cap) { n } else { cap }
        var i = 0u64
        while (i < limit && !failed) {
            let ed = timAcquire(list + i * OEXT_BYTES + OEXT_OFF_ED)
            if (ed != 0u64 && edTargetMatchesTi(ed, ti)) { addExtension(ed, ti) }
            i += 1u64
        }
    }
}

// Nothing is bottom for ordinary subtype checks but has no static members.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSatisfiesConstraint(actual: UInt64, bound: UInt64): Bool {
    if (actual == 0u64 || bound == 0u64 || !loaderIsSubType(actual, bound)) { return false }
    if (tiType(actual) != TI_KIND_NOTHING || (!tiIsClass(bound) && !tiIsInterface(bound))) { return true }
    let mgr = timManager()
    if (mgr == 0u64) { return false }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    var bounds = TimBoundList()
    bounds.add(bound)
    var i = 0u64
    while (i < bounds.count && !bounds.failed) {
        let ti = rawReadU64(bounds.data + i * 8u64)
        if (!tiHasReflection(ti) || omTypeGetReflectInfo(ti) == 0u64 || omTypeGetNumOfStaticMethodInfos(ti) != 0u32) {
            break
        }
        bounds.add(rawReadU64(ti + TI_OFF_SUPER))
        bounds.addInner(ti)
        bounds.addOuter(ti)
        i += 1u64
    }
    bounds.release()
    let _ = atomicFetchSubU64(readers, 1u64)
    return !bounds.failed && i == bounds.count
}

// `CJ_MCC_GetNumOfInterface(ti) -> U32`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetNumOfInterface(ti: UInt64): UInt32 {
    return UInt32(timEnumInterfaces(ti, 0xFFFF_FFFFu32))
}

// `CJ_MCC_GetInterface(ti, idx) -> TypeInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetInterface(ti: UInt64, idx: UInt32): UInt64 {
    return timEnumInterfaces(ti, idx)
}
