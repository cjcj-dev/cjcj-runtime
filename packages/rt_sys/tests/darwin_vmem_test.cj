// Linked only by run_darwin_vmem.sh. Exercise Darwin virtual memory wrappers
// against recording mmap/munmap/mprotect/madvise functions on arm64 (16 KiB)
// and x86_64 (4 KiB) targets.
package darwin_vmem_test

import rt_sys.{
    DARWIN_DEFAULT_PAGE_SIZE,
    DARWIN_VM_TAG_CANGJIE_HEAP,
    VMEM_PROT_NONE,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    VMEM_MAP_FIXED,
    VMEM_MAP_NORESERVE,
    VMEM_MADV_FREE,
    VMEM_MADV_FREE_REUSABLE,
    darwinVmMakeTag,
    vmemReserve,
    vmemReserveTagged,
    vmemCommitAnon,
    vmemCommitReserved,
    vmemDiscardPages,
    vmemUncommitReserved,
    vmemGuardPages,
    vmemRelease
}

var mmapCalls: Int32 = 0i32
var lastMmapAddr: UInt64 = 0u64
var lastMmapLen: UInt64 = 0u64
var lastMmapProt: Int32 = 0i32
var lastMmapFlags: Int32 = 0i32
var lastMmapFd: Int32 = 0i32
var lastMmapOff: Int64 = 0i64
var mmapRet: UInt64 = 0x1000_0000u64
var mmapFail: Bool = false

var munmapCalls: Int32 = 0i32
var lastMunmapAddr: UInt64 = 0u64
var lastMunmapLen: UInt64 = 0u64

var mprotectCalls: Int32 = 0i32
var lastMprotectAddr: UInt64 = 0u64
var lastMprotectLen: UInt64 = 0u64
var lastMprotectProt: Int32 = 0i32
var mprotectFail: Bool = false

var madviseCalls: Int32 = 0i32
var lastMadviseAddr: UInt64 = 0u64
var lastMadviseLen: UInt64 = 0u64
var lastMadviseAdvice: Int32 = 0i32
var madviseFailFirst: Bool = false

var errCode: Int32 = 22i32

@C func __error(): CPointer<Int32> { return unsafe { CPointer<Int32>(inout errCode) } }

@C
@OverflowWrapping
func mmap(addr: UInt64, length: UIntNative, prot: Int32, flags: Int32, fd: Int32, off: IntNative): UInt64 {
    mmapCalls += 1i32
    lastMmapAddr = addr
    lastMmapLen = UInt64(length)
    lastMmapProt = prot
    lastMmapFlags = flags
    lastMmapFd = fd
    lastMmapOff = Int64(off)
    if (mmapFail) { return !0u64 }
    return mmapRet
}

@C
@OverflowWrapping
func munmap(addr: UInt64, length: UIntNative): Int32 {
    munmapCalls += 1i32
    lastMunmapAddr = addr
    lastMunmapLen = UInt64(length)
    return 0i32
}

@C
@OverflowWrapping
func mprotect(addr: UInt64, length: UIntNative, prot: Int32): Int32 {
    mprotectCalls += 1i32
    lastMprotectAddr = addr
    lastMprotectLen = UInt64(length)
    lastMprotectProt = prot
    return if (mprotectFail) { -1i32 } else { 0i32 }
}

@C
@OverflowWrapping
func madvise(addr: UInt64, length: UIntNative, advice: Int32): Int32 {
    madviseCalls += 1i32
    lastMadviseAddr = addr
    lastMadviseLen = UInt64(length)
    lastMadviseAdvice = advice
    if (madviseFailFirst && madviseCalls == 1i32) { return -1i32 }
    return 0i32
}

func reset(): Unit {
    mmapCalls = 0i32
    lastMmapAddr = 0u64
    lastMmapLen = 0u64
    lastMmapProt = 0i32
    lastMmapFlags = 0i32
    lastMmapFd = 0i32
    lastMmapOff = 0i64
    mmapRet = 0x1000_0000u64
    mmapFail = false
    munmapCalls = 0i32
    lastMunmapAddr = 0u64
    lastMunmapLen = 0u64
    mprotectCalls = 0i32
    lastMprotectAddr = 0u64
    lastMprotectLen = 0u64
    lastMprotectProt = 0i32
    mprotectFail = false
    madviseCalls = 0i32
    lastMadviseAddr = 0u64
    lastMadviseLen = 0u64
    lastMadviseAdvice = 0i32
    madviseFailFirst = false
}

@When[arch == "aarch64"]
const EXPECTED_PAGE_SIZE: UInt64 = 16384u64
@When[arch == "x86_64"]
const EXPECTED_PAGE_SIZE: UInt64 = 4096u64

@C
@OverflowWrapping
public func cjDarwinVmemTest(): Int32 {
    let pg = DARWIN_DEFAULT_PAGE_SIZE
    if (pg != EXPECTED_PAGE_SIZE) { return 1i32 }
    let base: UInt64 = 0x1000_0000u64
    let heapTag = darwinVmMakeTag(DARWIN_VM_TAG_CANGJIE_HEAP)

    // 1. vmemReserve / vmemReserveTagged: rounds up to hardware page size, rejects 0 and overflow.
    reset()
    if (vmemReserve(0u64, 4096u64) != base) { return 10i32 }
    if (mmapCalls != 1i32 || lastMmapLen != pg || lastMmapProt != VMEM_PROT_NONE ||
        lastMmapFlags != (VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE) ||
        lastMmapFd != heapTag) { return 11i32 }

    reset()
    if (vmemReserveTagged(0u64, pg + 1u64, 0i32) != base) { return 12i32 }
    if (mmapCalls != 1i32 || lastMmapLen != pg * 2u64 || lastMmapFd != -1i32) { return 13i32 }

    reset()
    if (vmemReserve(0u64, 0u64) != 0u64 || vmemReserve(0u64, !0u64) != 0u64 ||
        vmemReserve(!0u64 - pg + 1u64, pg * 2u64) != 0u64) { return 14i32 }
    if (mmapCalls != 0i32) { return 15i32 }

    reset()
    mmapRet = base + pg * 4u64
    if (vmemReserve(base, 4096u64) != 0u64) { return 16i32 }
    if (mmapCalls != 1i32 || munmapCalls != 1i32 ||
        lastMunmapAddr != base + pg * 4u64 || lastMunmapLen != pg) { return 17i32 }

    // 2. vmemCommitAnon: rounds up to hardware page size, rejects 0 and overflow.
    reset()
    if (vmemCommitAnon(4096u64) != base) { return 20i32 }
    if (mmapCalls != 1i32 || lastMmapLen != pg || lastMmapProt != VMEM_PROT_RW ||
        lastMmapFlags != (VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS) || lastMmapFd != -1i32) { return 21i32 }
    reset()
    if (vmemCommitAnon(0u64) != 0u64 || vmemCommitAnon(!0u64) != 0u64) { return 22i32 }
    if (mmapCalls != 0i32) { return 23i32 }

    // 3. vmemCommitReserved: rounds up sizeBytes, checks 0 and overflow, keeps mprotect fallback.
    reset()
    if (!vmemCommitReserved(base, 4096u64)) { return 30i32 }
    if (mmapCalls != 1i32 || mprotectCalls != 0i32 || lastMmapAddr != base || lastMmapLen != pg ||
        lastMmapProt != VMEM_PROT_RW ||
        lastMmapFlags != (VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS) ||
        lastMmapFd != heapTag) { return 31i32 }

    reset()
    mmapFail = true
    if (!vmemCommitReserved(base, pg + 1u64)) { return 32i32 }
    if (mmapCalls != 1i32 || mprotectCalls != 1i32 ||
        lastMmapLen != pg * 2u64 || lastMprotectAddr != base ||
        lastMprotectLen != pg * 2u64 || lastMprotectProt != VMEM_PROT_RW) { return 33i32 }

    reset()
    if (vmemCommitReserved(0u64, pg) || vmemCommitReserved(base, 0u64) ||
        vmemCommitReserved(base, !0u64) ||
        vmemCommitReserved(!0u64 - pg + 1u64, pg * 2u64)) { return 34i32 }
    if (mmapCalls != 0i32 || mprotectCalls != 0i32) { return 35i32 }

    // 4. vmemUncommitReserved: rounds up sizeBytes, checks 0 and overflow.
    reset()
    if (!vmemUncommitReserved(base, 4096u64)) { return 40i32 }
    if (mmapCalls != 1i32 || lastMmapAddr != base || lastMmapLen != pg ||
        lastMmapProt != VMEM_PROT_NONE ||
        lastMmapFlags != (VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE) ||
        lastMmapFd != heapTag) { return 41i32 }

    reset()
    if (!vmemUncommitReserved(base, pg + 1u64)) { return 42i32 }
    if (mmapCalls != 1i32 || lastMmapLen != pg * 2u64) { return 43i32 }

    reset()
    if (vmemUncommitReserved(0u64, pg) || vmemUncommitReserved(base, 0u64) ||
        vmemUncommitReserved(base, !0u64) ||
        vmemUncommitReserved(!0u64 - pg + 1u64, pg * 2u64)) { return 44i32 }
    if (mmapCalls != 0i32) { return 45i32 }

    // 5. vmemDiscardPages: rounds up sizeBytes (critical for MADV_FREE_REUSABLE on 16 KiB Apple Silicon).
    reset()
    if (!vmemDiscardPages(base, 4096u64)) { return 50i32 }
    if (madviseCalls != 1i32 || lastMadviseAddr != base || lastMadviseLen != pg ||
        lastMadviseAdvice != VMEM_MADV_FREE_REUSABLE) { return 51i32 }

    reset()
    madviseFailFirst = true
    if (!vmemDiscardPages(base, pg + 1u64)) { return 52i32 }
    if (madviseCalls != 2i32 || lastMadviseAddr != base || lastMadviseLen != pg * 2u64 ||
        lastMadviseAdvice != VMEM_MADV_FREE) { return 53i32 }

    reset()
    if (vmemDiscardPages(0u64, pg) || vmemDiscardPages(base, 0u64) ||
        vmemDiscardPages(base, !0u64) ||
        vmemDiscardPages(!0u64 - pg + 1u64, pg * 2u64)) { return 54i32 }
    if (madviseCalls != 0i32) { return 55i32 }

    // 6. vmemGuardPages: rejects 0 and overflow and rounds up sizeBytes.
    reset()
    if (vmemGuardPages(0u64, 0u64) || vmemGuardPages(0u64, pg) || vmemGuardPages(base, 0u64) ||
        vmemGuardPages(base, !0u64) ||
        vmemGuardPages(!0u64 - pg + 1u64, pg * 2u64)) { return 60i32 }
    if (mprotectCalls != 0i32) { return 61i32 }

    reset()
    if (!vmemGuardPages(base, 4096u64)) { return 62i32 }
    if (mprotectCalls != 1i32 || lastMprotectAddr != base || lastMprotectLen != pg ||
        lastMprotectProt != VMEM_PROT_NONE) { return 63i32 }

    // 7. vmemRelease: rejects 0 and overflow and aligns sizeBytes to match vmemReserve/vmemCommitAnon.
    reset()
    if (!vmemRelease(base, 4096u64)) { return 70i32 }
    if (munmapCalls != 1i32 || lastMunmapAddr != base || lastMunmapLen != pg) { return 71i32 }

    reset()
    if (vmemRelease(0u64, pg) || vmemRelease(base, 0u64) ||
        vmemRelease(base, !0u64) ||
        vmemRelease(!0u64 - pg + 1u64, pg * 2u64)) { return 72i32 }
    if (munmapCalls != 0i32) { return 73i32 }

    return 0i32
}
