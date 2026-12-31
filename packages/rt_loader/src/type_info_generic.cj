// Generic TypeInfo creation, reflection metadata and enum constructor resolution.

package rt_loader

import rt_sys.sysSchedYield
import rt_mem.{
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU32,
    rawWriteU64,
    rawMemCopy,
    rawMemZero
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
