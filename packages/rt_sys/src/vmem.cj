// Layer 0b (`rt_sys`) — Virtual & Physical Memory PAL (`mmap`/`mprotect`/`madvise`/`memfd`)
//
// Feeds:
//   - L1 `rt_mem` off-heap `MmapBumpArena` & `MmapSlabAllocator`
//   - L2 `rt_zgc` `ZVirtualMemoryManager` & `ZPhysicalMemoryBacking`
//     (`zVirtualMemoryManager_posix.cpp:23-51`, `zPhysicalMemoryBacking_linux.cpp:49-104`)
//   - L3 `rt_sched` 256 KiB `StableStack` allocation & `PROT_NONE` redzone guard pages

package rt_sys

// Protection flags (`<sys/mman.h>`)
public const VMEM_PROT_NONE: Int32 = 0x0i32
public const VMEM_PROT_READ: Int32 = 0x1i32
public const VMEM_PROT_WRITE: Int32 = 0x2i32
public const VMEM_PROT_EXEC: Int32 = 0x4i32
public const VMEM_PROT_RW: Int32 = 0x3i32

// Linux mapping flags (`<bits/mman-linux.h>`)
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_SHARED: Int32 = 0x01i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_PRIVATE: Int32 = 0x02i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_FIXED: Int32 = 0x10i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_ANONYMOUS: Int32 = 0x20i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_NORESERVE: Int32 = 0x4000i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_HUGETLB: Int32 = 0x40000i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_FIXED_NOREPLACE: Int32 = 0x100000i32

// Darwin / Windows PAL reference flags (used by Darwin/Win64 target backends)
public const DARWIN_MAP_ANON: Int32 = 0x1000i32
public const DARWIN_VM_TAG_CANGJIE_HEAP: Int32 = 246i32 // Base/SysCall.h:49 (`VM_MAKE_TAG(246)`)
public const WIN_MEM_COMMIT: UInt32 = 0x00001000u32
public const WIN_MEM_RESERVE: UInt32 = 0x00002000u32
public const WIN_MEM_REPLACE_PLACEHOLDER: UInt32 = 0x00004000u32
public const WIN_MEM_RESERVE_PLACEHOLDER: UInt32 = 0x00040000u32

// `madvise(2)` advice constants (`zPhysicalMemoryBacking_linux.cpp:98-103`)
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_NORMAL: Int32 = 0i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_DONTNEED: Int32 = 4i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_FREE: Int32 = 8i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_HUGEPAGE: Int32 = 14i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_NOHUGEPAGE: Int32 = 15i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_POPULATE_WRITE: Int32 = 23i32
@When[os == "Linux" || env == "ohos"]
public const VMEM_MADV_COLLAPSE: Int32 = 25i32

// `memfd_create(2)` & `fallocate(2)` flags (`zPhysicalMemoryBacking_linux.cpp:50-71`)
public const VMEM_MFD_CLOEXEC: UInt32 = 0x0001u32
public const VMEM_MFD_HUGETLB: UInt32 = 0x0004u32
public const VMEM_MFD_HUGE_2MB: UInt32 = 0x54000000u32
public const VMEM_FALLOC_FL_KEEP_SIZE: Int32 = 0x01i32
public const VMEM_FALLOC_FL_PUNCH_HOLE: Int32 = 0x02i32

public const SYS_DEFAULT_PAGE_SIZE: UInt64 = 4096u64

// =============================================================================
// Raw Syscall Wrappers (Zero libc, Zero C2NStub)
// =============================================================================

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMmap(
    addrHint: UInt64,
    length: UInt64,
    prot: Int32,
    flags: Int32,
    fd: Int32,
    offset: UInt64
): SysResult {
    return sysSyscall6(
        SYS_NR_MMAP,
        Int64(addrHint),
        Int64(length),
        Int64(prot),
        Int64(flags),
        Int64(fd),
        Int64(offset)
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    return sysSyscall2(SYS_NR_MUNMAP, Int64(addr), Int64(length))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    return sysSyscall3(SYS_NR_MPROTECT, Int64(addr), Int64(length), Int64(prot))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    return sysSyscall3(SYS_NR_MADVISE, Int64(addr), Int64(length), Int64(advice))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMemfdCreate(nameCStr: CPointer<UInt8>, flags: UInt32): SysResult {
    return sysSyscall2(SYS_NR_MEMFD_CREATE, Int64(nameCStr.toUIntNative()), Int64(flags))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFallocate(fd: Int32, mode: Int32, offset: UInt64, length: UInt64): SysResult {
    return sysSyscall4(SYS_NR_FALLOCATE, Int64(fd), Int64(mode), Int64(offset), Int64(length))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClose(fd: Int32): SysResult {
    return sysSyscall1(SYS_NR_CLOSE, Int64(fd))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysRead(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    return sysSyscall3(SYS_NR_READ, Int64(fd), Int64(buf.toUIntNative()), Int64(count))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    return sysSyscall3(SYS_NR_WRITE, Int64(fd), Int64(buf.toUIntNative()), Int64(count))
}

// =============================================================================
// High-Level Cross-OS Virtual Memory PAL (`vmem*`)
// =============================================================================

// Reserves address space without committing physical pages (`PROT_NONE | MAP_NORESERVE`).
// Returns 0 on failure.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    var flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    if (addrHint != 0u64) {
        flags = flags | VMEM_MAP_FIXED_NOREPLACE
    }
    let res = sysMmap(addrHint, sizeBytes, VMEM_PROT_NONE, flags, -1i32, 0u64)
    if (res.isErr()) {
        return 0u64
    }
    let got = res.valU64()
    if (addrHint != 0u64 && got != addrHint) {
        let _ = sysMunmap(got, sizeBytes)
        return 0u64
    }
    return got
}

// Allocates and commits anonymous read-write pages directly from the OS kernel.
// Returns 0 on failure.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    let res = sysMmap(
        0u64,
        sizeBytes,
        VMEM_PROT_RW,
        VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS,
        -1i32,
        0u64
    )
    if (res.isErr()) {
        return 0u64
    }
    return res.valU64()
}

// Commits a previously reserved range in place (`mprotect(PROT_READ | PROT_WRITE)`).
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_RW).isOk()
}

// Releases physical backing pages while keeping virtual reservation (`MADV_DONTNEED`).
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMadvise(addr, sizeBytes, VMEM_MADV_DONTNEED).isOk()
}

// Marks a page range inaccessible (`PROT_NONE`) for CJThread stack guard / safepoint pages.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_NONE).isOk()
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) {
        return false
    }
    return sysMunmap(addr, sizeBytes).isOk()
}
