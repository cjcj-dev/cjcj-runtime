// TypeInfoManager storage, descriptor growth, UUIDs and static type catalogs.

package rt_loader

import rt_asm.asmCallFn3
import rt_sys.sysMunmap
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicFetchAddU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU32,
    rawWriteU64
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
