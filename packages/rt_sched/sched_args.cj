// Bounded command-line storage for lock-free readers.

package rt_sched

import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_mem.{
    rawReadU8,
    rawWriteU8,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    rawMemCopy,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64
}

// Bounded CLI argv copy limits
const SCHED_CMD_ARGS_MAX: UInt64 = 65536u64
const SCHED_CMD_ARG_MAX_BYTES: UInt64 = 1024u64 * 1024u64
const SCHED_CMD_TOTAL_MAX_BYTES: UInt64 = 16u64 * 1024u64 * 1024u64
const SCHED_U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// CLI args deep-copy storage
// Each command-line slab begins with a 16-byte header (`nextRetired@0`, `allocBytes@8`)
// followed by the `argv` pointer table returned to lock-free readers. Retired slabs remain
// mapped on `g_rtCmdRetiredHead` until runtime teardown (`schedLiveFreeCommandLineArgs`) so
// concurrent `schedLiveGetCommandLineArgs` readers never dereference an unmapped region.
const SCHED_CMD_SLAB_HDR_BYTES: UInt64 = 16u64
public var g_rtCmdLock: UInt32 = 0u32
public var g_rtCmdArgc: UInt32 = 0u32
public var g_rtCmdArgvPtr: UInt64 = 0u64
public var g_rtCmdSlabAddr: UInt64 = 0u64
public var g_rtCmdSlabBytes: UInt64 = 0u64
public var g_rtCmdRetiredHead: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCStrLenBounded(cstr: UInt64, maxLen: UInt64): UInt64 {
    if (cstr == 0u64) { return 0u64 }
    if (maxLen >= SCHED_U64_MAX || cstr > SCHED_U64_MAX - maxLen) {
        return SCHED_U64_MAX
    }
    var n: UInt64 = 0u64
    while (n < maxLen) {
        if (rawReadU8(cstr + n) == 0u8) { return n }
        n = n + 1u64
    }
    if (rawReadU8(cstr + n) == 0u8) { return n }
    return maxLen + 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetCJCommandLineArgs(argc: Int32, argv: UInt64): Int32 {
    if (argc <= 0i32 || argv == 0u64) {
        let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
        spinLockAddr(lockAddr)
        let oldAddr = g_rtCmdSlabAddr
        g_rtCmdArgc = 0u32
        g_rtCmdSlabAddr = 0u64
        g_rtCmdSlabBytes = 0u64
        memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, 0u64, MEMORY_ORDER_RELEASE)
        if (oldAddr != 0u64) {
            rawWriteU64(oldAddr, g_rtCmdRetiredHead)
            g_rtCmdRetiredHead = oldAddr
        }
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    let n = UInt64(argc)
    if (n > SCHED_CMD_ARGS_MAX) { return SCHED_RT_E_ARGS }
    let ptrTableBytes = (n + 1u64) * 8u64
    var strTotal: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = schedCStrLenBounded(sPtr, SCHED_CMD_ARG_MAX_BYTES)
        if (sLen > SCHED_CMD_ARG_MAX_BYTES || sLen >= SCHED_U64_MAX) {
            return SCHED_RT_E_ARGS
        }
        let sBytes = sLen + 1u64
        if (strTotal > SCHED_CMD_TOTAL_MAX_BYTES - sBytes) { return SCHED_RT_E_ARGS }
        strTotal = strTotal + sBytes
        i = i + 1u64
    }
    if (SCHED_CMD_SLAB_HDR_BYTES > SCHED_CMD_TOTAL_MAX_BYTES - strTotal) { return SCHED_RT_E_ARGS }
    if (ptrTableBytes > SCHED_CMD_TOTAL_MAX_BYTES - SCHED_CMD_SLAB_HDR_BYTES - strTotal) { return SCHED_RT_E_ARGS }
    let rawTotal = SCHED_CMD_SLAB_HDR_BYTES + ptrTableBytes + strTotal
    let allocBytes = (rawTotal + 4095u64) & (!4095u64)
    if (allocBytes == 0u64 || allocBytes > SCHED_CMD_TOTAL_MAX_BYTES) { return SCHED_RT_E_ARGS }
    let slab = vmemCommitAnon(allocBytes)
    if (slab == 0u64) { return SCHED_RT_E_FAILED }
    rawWriteU64(slab, 0u64)
    rawWriteU64(slab + 8u64, allocBytes)
    let buf = slab + SCHED_CMD_SLAB_HDR_BYTES
    rawMemZero(buf, ptrTableBytes)
    var cursor = buf + ptrTableBytes
    let slabEnd = slab + allocBytes
    i = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = schedCStrLenBounded(sPtr, SCHED_CMD_ARG_MAX_BYTES)
        if (sLen > SCHED_CMD_ARG_MAX_BYTES || sLen >= SCHED_U64_MAX || sLen + 1u64 > slabEnd - cursor) {
            let _ = vmemRelease(slab, allocBytes)
            return SCHED_RT_E_ARGS
        }
        rawWriteU64(buf + i * 8u64, cursor)
        if (sLen > 0u64) {
            rawMemCopy(cursor, sPtr, sLen)
        }
        rawWriteU8(cursor + sLen, 0u8)
        cursor = cursor + sLen + 1u64
        i = i + 1u64
    }
    rawWriteU64(buf + n * 8u64, 0u64)

    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let oldAddr = g_rtCmdSlabAddr
    g_rtCmdArgc = UInt32(argc)
    g_rtCmdSlabAddr = slab
    g_rtCmdSlabBytes = allocBytes
    memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, buf, MEMORY_ORDER_RELEASE)
    if (oldAddr != 0u64) {
        rawWriteU64(oldAddr, g_rtCmdRetiredHead)
        g_rtCmdRetiredHead = oldAddr
    }
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// `CJ_MRT_SetCommandLineArgs` (`CjScheduler.cpp:747-751`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetCommandLineArgs(argc: Int32, argv: UInt64): UInt64 {
    let _ = schedLiveSetCJCommandLineArgs(argc, argv)
    return 0u64
}

// `CJ_MRT_GetCommandLineArgs` (`CjScheduler.cpp:753-756`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCommandLineArgs(): UInt64 {
    return memLdU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCommandLineArgCount(): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let cnt = Int32(g_rtCmdArgc)
    spinUnlockAddr(lockAddr)
    return cnt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFreeCommandLineArgs(): UInt64 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let activeAddr = g_rtCmdSlabAddr
    var retired = g_rtCmdRetiredHead
    g_rtCmdArgc = 0u32
    g_rtCmdSlabAddr = 0u64
    g_rtCmdSlabBytes = 0u64
    g_rtCmdRetiredHead = 0u64
    memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, 0u64, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    if (activeAddr != 0u64) {
        let activeBytes = rawReadU64(activeAddr + 8u64)
        if (activeBytes != 0u64) {
            let _ = vmemRelease(activeAddr, activeBytes)
        }
    }
    while (retired != 0u64) {
        let next = rawReadU64(retired)
        let bytes = rawReadU64(retired + 8u64)
        if (bytes != 0u64) {
            let _ = vmemRelease(retired, bytes)
        }
        retired = next
    }
    return 0u64
}
