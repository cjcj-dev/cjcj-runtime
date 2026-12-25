// Layer 1c (`rt_loader`) — Unmangled `@C` ABI exports (`CJCJ_MRT_*` prefix for Stage-B
// host-runtime coexistence; renamed to `MRT_*` / `CJ_MRT_*` via objcopy at native cutover).
//
// C++ anchors:
//   - `CangjieRuntime.cpp:45-55` (`MRT_LibraryOnLoad`)
//   - `CangjieRuntime.cpp:91-98` (`MRT_LibraryUnLoad`)
//   - `Loader/ElfUnloadQuiescence.cpp` (`FindFunctionDescriptor`)

package rt_loader

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_LibraryOnLoad(address: UInt64, enableGC: Bool): Unit {
    let _ = enableGC
    if (address == 0u64) {
        return
    }
    let _ = loaderRegisterImage(address)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_LibraryUnLoad(address: UInt64): Unit {
    if (address == 0u64) {
        return
    }
    let _ = loaderUnregisterImage(address)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_FindFuncDesc(pc: UInt64): UInt64 {
    return loaderFindFuncDesc(pc)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_FindFuncStart(pc: UInt64): UInt64 {
    return loaderFindFuncStart(pc)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_GetLiveImageCount(): UInt64 {
    return loaderLiveImageCount()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_IsStaticTypeInfo(addr: UInt64): Bool {
    return loaderIsStaticTypeInfo(addr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_LocateMainMetadataHeader(scratch: UInt64): UInt64 {
    return elfLocateMainMetadataHeader(scratch)
}
