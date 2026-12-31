package rt_asm

@FastNative
foreign func cj_sched_set_hooks(table: UInt64): Unit
@FastNative
foreign func cj_api_set_hooks(table: UInt64): Unit
@FastNative
foreign func cj_api_hook_call(index: UInt64, a: UInt64, b: UInt64, c: UInt64, d: UInt64): UInt64

@C
func probeHook3(a: UInt64, b: UInt64, c: UInt64): UInt64 {
    return (a << 40) | (b << 16) | c
}

@C
func probeHook4(a: UInt64, b: UInt64, c: UInt64, d: UInt64): UInt64 {
    return (a << 48) | (b << 32) | (c << 16) | d
}

@C
func atomicsAndHooks(): Int32 {
    let base = UInt64(asmRtRootSlot(0u64).toUIntNative())
    if ((base & 63u64) != 0u64) { return 1i32 }
    var i = 0u64
    while (i < 16u64) {
        let slot = asmRtRootSlot(i)
        if (UInt64(slot.toUIntNative()) != base + (i % 8u64) * 8u64 ||
            asmAtomicLoadU64(slot, 2i32) != 0u64) { return 2i32 }
        i++
    }

    let p = asmRtRootSlot(0u64)
    let q = CPointer<UInt32>(asmRtRootSlot(1u64))
    asmAtomicStoreU64(p, 0xffffffffffffffffu64, 5i32)
    asmAtomicStoreU32(q, 0xffffffffu32, 3i32)
    if (asmAtomicFetchAddU64(p, 2u64) != 0xffffffffffffffffu64 ||
        asmAtomicFetchAddU32(q, 2u32) != 0xffffffffu32) { return 3i32 }
    if (asmAtomicCasU64(p, 0u64, 7u64) != 1u64 || asmAtomicCasU32(q, 0u32, 7u32) != 1u32 ||
        asmAtomicCasU64(p, 1u64, 3u64) != 1u64 || asmAtomicCasU32(q, 1u32, 3u32) != 1u32) { return 4i32 }
    if (asmAtomicFetchOrU64(p, 0x8000000000000000u64) != 3u64 ||
        asmAtomicFetchOrU32(q, 0x80000000u32) != 3u32) { return 5i32 }
    if (asmAtomicFetchAndU64(p, 2u64) != 0x8000000000000003u64 ||
        asmAtomicFetchAndU32(q, 2u32) != 0x80000003u32) { return 6i32 }
    if (asmAtomicXchgU64(p, 0u64) != 2u64 || asmAtomicXchgU32(q, 0u32) != 2u32 ||
        asmAtomicLoadU64(p, 5i32) != 0u64 || asmAtomicLoadU32(q, 2i32) != 0u32) { return 7i32 }

    let fn3: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = probeHook3
    let fn4: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64> = probeHook4
    let addr3 = UInt64(CPointer<Unit>(fn3).toUIntNative())
    let addr4 = UInt64(CPointer<Unit>(fn4).toUIntNative())
    if (asmCallFn3(0u64, 1u64, 2u64, 3u64) != 0u64 ||
        asmCallFn3(addr3, 1u64, 2u64, 3u64) != 0x10000020003u64) { return 8i32 }

    // Use distinct table bases and nonzero indices to catch crossed hooks.
    unsafe {
        asmRtRootSlot(1u64).write(addr3)
        asmRtRootSlot(3u64).write(addr4)
        asmRtRootSlot(6u64).write(addr4)
        asmSetSyncHookTable(base)
        cj_sched_set_hooks(base + 16u64)
        cj_api_set_hooks(base + 32u64)
        if (asmSyncHookCall(1u64, 1u64, 2u64, 3u64) != 0x10000020003u64) { return 9i32 }
        if (asmSchedHookCall(1u64, 1u64, 2u64, 3u64, 4u64) != 0x1000200030004u64) { return 10i32 }
        if (cj_api_hook_call(2u64, 5u64, 6u64, 7u64, 8u64) != 0x5000600070008u64 ||
            cj_api_hook_call(0u64, 1u64, 2u64, 3u64, 4u64) != 0u64) { return 11i32 }
        asmSetSyncHookTable(0u64)
        cj_sched_set_hooks(0u64)
        cj_api_set_hooks(0u64)
    }
    if (asmSyncHookCall(1u64, 1u64, 2u64, 3u64) != 0u64) { return 12i32 }
    return 0i32
}
