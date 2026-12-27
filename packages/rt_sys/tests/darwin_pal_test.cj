// Host-Runnable Unit Test for Pure-Cangjie Darwin PAL & Mach-O 64-bit Image Loader
// (`packages/rt_loader/src/macho_image.cj` + `packages/rt_sys/src/platform_darwin.cj` constants).
//
// Constructs a real binary Mach-O 64-bit image in memory with:
//   - `__PAGEZERO` (`initprot = 0`, must NOT match `machoContainsAddr`)
//   - `__TEXT` (`initprot = RX`)
//   - `__DATA_CONST` (`__cjmetaheader`, `__cjmethodinfo`, `__cjstackmap`, `__cjgcflags`, `__cjfuncmap3`)
//   - `__CJ_METADATA` (`__cjtypeinfo`, `__cjtemplate`, `__cjfuncmap`, plus 16-char full-width name)
// Verifies slide-adjusted section lookup (both positive & negative slides), live `CJFileHeaderV2`
// registration via `machoRegisterFromMapping`, `loaderFindFuncDesc` PC binary search, and defensive
// rejection of malformed Mach-O buffers.

package darwin_pal_test

import rt_loader.*
import rt_mem.{rawWriteU8, rawWriteU32, rawWriteU64, rawMemZero}
import rt_sys.{
    sysMmap,
    sysMunmap,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    DARWIN_MAP_ANON,
    DARWIN_VM_TAG_CANGJIE_HEAP,
    DARWIN_UL_COMPARE_AND_WAIT,
    DARWIN_ULF_WAKE_ALL,
    DARWIN_ULF_NO_ERRNO,
    DARWIN_EVFILT_READ,
    DARWIN_EVFILT_WRITE,
    DARWIN_EV_ADD,
    DARWIN_EV_DELETE,
    DARWIN_EV_ENABLE,
    DARWIN_EV_CLEAR,
    KernelTimespec
}

var g_passed: Int64 = 0
var g_failed: Int64 = 0

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] darwin_pal_test: ${name}")
    }
}

func checkEqU64(name: String, actual: UInt64, expected: UInt64): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] darwin_pal_test: ${name}: expected 0x${expected}, got 0x${actual}")
    }
}

func writeFixed16(dst: UInt64, text: String): Unit {
    rawMemZero(dst, 16u64)
    let bytes = text.toArray()
    var i: Int64 = 0
    while (i < bytes.size && i < 16) {
        rawWriteU8(dst + UInt64(i), bytes[i])
        i = i + 1
    }
}

func writeSeg64(
    dst: UInt64,
    segName: String,
    vmaddr: UInt64,
    vmsize: UInt64,
    fileoff: UInt64,
    filesize: UInt64,
    maxprot: Int32,
    initprot: Int32,
    nsects: UInt32
): UInt64 {
    let cmdsize = UInt32(MACHO_SEG64_BYTES + UInt64(nsects) * MACHO_SECT64_BYTES)
    rawWriteU32(dst + MACHO_LC_OFF_CMD, MACHO_LC_SEGMENT_64)
    rawWriteU32(dst + MACHO_LC_OFF_CMDSIZE, cmdsize)
    writeFixed16(dst + MACHO_SEG64_OFF_SEGNAME, segName)
    rawWriteU64(dst + MACHO_SEG64_OFF_VMADDR, vmaddr)
    rawWriteU64(dst + MACHO_SEG64_OFF_VMSIZE, vmsize)
    rawWriteU64(dst + MACHO_SEG64_OFF_FILEOFF, fileoff)
    rawWriteU64(dst + MACHO_SEG64_OFF_FILESIZE, filesize)
    rawWriteU32(dst + MACHO_SEG64_OFF_MAXPROT, UInt32(maxprot))
    rawWriteU32(dst + MACHO_SEG64_OFF_INITPROT, UInt32(initprot))
    rawWriteU32(dst + MACHO_SEG64_OFF_NSECTS, nsects)
    rawWriteU32(dst + MACHO_SEG64_OFF_FLAGS, 0u32)
    return dst + MACHO_SEG64_BYTES
}

func writeSect64(
    dst: UInt64,
    sectName: String,
    segName: String,
    addr: UInt64,
    size: UInt64,
    offset: UInt32,
    align: UInt32,
    flags: UInt32
): UInt64 {
    rawMemZero(dst, MACHO_SECT64_BYTES)
    writeFixed16(dst + MACHO_SECT64_OFF_SECTNAME, sectName)
    writeFixed16(dst + MACHO_SECT64_OFF_SEGNAME, segName)
    rawWriteU64(dst + MACHO_SECT64_OFF_ADDR, addr)
    rawWriteU64(dst + MACHO_SECT64_OFF_SIZE, size)
    rawWriteU32(dst + MACHO_SECT64_OFF_OFFSET, offset)
    rawWriteU32(dst + MACHO_SECT64_OFF_ALIGN, align)
    rawWriteU32(dst + MACHO_SECT64_OFF_FLAGS, flags)
    return dst + MACHO_SECT64_BYTES
}

func findSegByString(m: MachoMapping, seg: String): MachoSegment {
    let bytes = seg.toArray()
    unsafe {
        let h = acquireArrayRawData(bytes)
        let res = machoFindSegment(m, h.pointer, bytes.size)
        releaseArrayRawData(h)
        return res
    }
}

func findSecByString(m: MachoMapping, seg: String, sect: String): MachoSection {
    let segB = seg.toArray()
    let secB = sect.toArray()
    unsafe {
        let hs = acquireArrayRawData(segB)
        let hc = acquireArrayRawData(secB)
        let res = machoFindSection(m, hs.pointer, segB.size, hc.pointer, secB.size)
        releaseArrayRawData(hc)
        releaseArrayRawData(hs)
        return res
    }
}

func testDarwinPalConstants(): Unit {
    check("DARWIN_MAP_ANON == 0x1000", DARWIN_MAP_ANON == 0x1000i32)
    check("DARWIN_VM_TAG_CANGJIE_HEAP == 246", DARWIN_VM_TAG_CANGJIE_HEAP == 246i32)
    check("DARWIN_UL_COMPARE_AND_WAIT == 1", DARWIN_UL_COMPARE_AND_WAIT == 1u32)
    check("DARWIN_ULF_WAKE_ALL == 0x100", DARWIN_ULF_WAKE_ALL == 0x00000100u32)
    check("DARWIN_ULF_NO_ERRNO == 0x01000000", DARWIN_ULF_NO_ERRNO == 0x01000000u32)
    check("DARWIN_EVFILT_READ == -1", DARWIN_EVFILT_READ == -1i16)
    check("DARWIN_EVFILT_WRITE == -2", DARWIN_EVFILT_WRITE == -2i16)
    check("DARWIN_EV_ADD == 1", DARWIN_EV_ADD == 0x0001u16)
    check("DARWIN_EV_DELETE == 2", DARWIN_EV_DELETE == 0x0002u16)
    check("DARWIN_EV_ENABLE == 4", DARWIN_EV_ENABLE == 0x0004u16)
    check("DARWIN_EV_CLEAR == 0x20", DARWIN_EV_CLEAR == 0x0020u16)

    let ts = KernelTimespec.fromNanos(2_500_000_123u64)
    check("KernelTimespec.tvSec == 2", ts.tvSec == 2i64)
    check("KernelTimespec.tvNsec == 500000123", ts.tvNsec == 500000123i64)
}

@OverflowWrapping
func testSyntheticMachOImageAndRegistry(): Unit {
    // Allocate a 16 KiB arena holding both the synthetic Mach-O 64-bit header/load commands
    // and live CJFileHeaderV2 + MFuncDesc + CompactFuncMapEntryV3 payloads.
    let arenaSize = 16384u64
    let r = sysMmap(0u64, arenaSize, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic Mach-O arena", r.isOk())
    if (r.isErr()) { return }
    let base = r.valU64()
    rawMemZero(base, arenaSize)

    // Choose a real non-zero ASLR slide so link-time addresses != runtime addresses!
    let slide: Int64 = 0x100000i64
    let hdrRuntimeAddr = base + 0x1000u64
    let funcDescRuntimeAddr = base + 0x1400u64
    let stackMapRuntimeAddr = base + 0x1500u64
    let gcFlagsRuntimeAddr = base + 0x1600u64
    let compactMapRuntimeAddr = base + 0x1700u64
    let typeInfoRuntimeAddr = base + 0x2000u64
    let templateRuntimeAddr = base + 0x2100u64
    let legacyMapRuntimeAddr = base + 0x2200u64
    let fakeCodeStart = base + 0x3000u64

    // Link-time VAs = runtimeAddr - slide
    let hdrLinkAddr = UInt64(Int64(hdrRuntimeAddr) - slide)
    let funcDescLinkAddr = UInt64(Int64(funcDescRuntimeAddr) - slide)
    let stackMapLinkAddr = UInt64(Int64(stackMapRuntimeAddr) - slide)
    let gcFlagsLinkAddr = UInt64(Int64(gcFlagsRuntimeAddr) - slide)
    let compactMapLinkAddr = UInt64(Int64(compactMapRuntimeAddr) - slide)
    let typeInfoLinkAddr = UInt64(Int64(typeInfoRuntimeAddr) - slide)
    let templateLinkAddr = UInt64(Int64(templateRuntimeAddr) - slide)
    let legacyMapLinkAddr = UInt64(Int64(legacyMapRuntimeAddr) - slide)
    let textLinkAddr = UInt64(Int64(fakeCodeStart) - slide)

    // Build 4 LC_SEGMENT_64 commands after the 32B mach_header_64:
    //   1. __PAGEZERO (0 sects, initprot = 0)
    //   2. __TEXT     (0 sects, initprot = RX)
    //   3. __DATA_CONST (5 sects: __cjmetaheader, __cjmethodinfo, __cjstackmap, __cjgcflags, __cjfuncmap3)
    //   4. __CJ_METADATA (4 sects: __cjtypeinfo, __cjtemplate, __cjfuncmap, __16char_secname)
    var cur = base + MACHO_HEADER64_BYTES
    cur = writeSeg64(cur, "__PAGEZERO", 0u64, 0x1_0000_0000u64, 0u64, 0u64, 0i32, 0i32, 0u32)
    cur = writeSeg64(cur, "__TEXT", textLinkAddr, 0x1000u64, 0x3000u64, 0x1000u64,
        MACHO_VM_PROT_READ | MACHO_VM_PROT_EXECUTE, MACHO_VM_PROT_READ | MACHO_VM_PROT_EXECUTE, 0u32)

    cur = writeSeg64(cur, "__DATA_CONST", hdrLinkAddr, 0x1000u64, 0x1000u64, 0x1000u64,
        MACHO_VM_PROT_READ | MACHO_VM_PROT_WRITE, MACHO_VM_PROT_READ, 5u32)
    cur = writeSect64(cur, "__cjmetaheader", "__DATA_CONST", hdrLinkAddr, 368u64, 0x1000u32, 4u32, 0u32)
    cur = writeSect64(cur, "__cjmethodinfo", "__DATA_CONST", funcDescLinkAddr, 64u64, 0x1400u32, 3u32, 0u32)
    cur = writeSect64(cur, "__cjstackmap",   "__DATA_CONST", stackMapLinkAddr, 32u64, 0x1500u32, 3u32, 0u32)
    cur = writeSect64(cur, "__cjgcflags",    "__DATA_CONST", gcFlagsLinkAddr,  4u64,  0x1600u32, 2u32, 0u32)
    cur = writeSect64(cur, "__cjfuncmap3",   "__DATA_CONST", compactMapLinkAddr, 8u64, 0x1700u32, 3u32, 0u32)

    cur = writeSeg64(cur, "__CJ_METADATA", typeInfoLinkAddr, 0x1000u64, 0x2000u64, 0x1000u64,
        MACHO_VM_PROT_READ | MACHO_VM_PROT_WRITE, MACHO_VM_PROT_READ, 4u32)
    cur = writeSect64(cur, "__cjtypeinfo",     "__CJ_METADATA", typeInfoLinkAddr, 128u64, 0x2000u32, 3u32, 0u32)
    cur = writeSect64(cur, "__cjtemplate",     "__CJ_METADATA", templateLinkAddr, 96u64,  0x2100u32, 3u32, 0u32)
    cur = writeSect64(cur, "__cjfuncmap",      "__CJ_METADATA", legacyMapLinkAddr, 16u64, 0x2200u32, 3u32, 0u32)
    cur = writeSect64(cur, "__16char_secname", "__CJ_METADATA", typeInfoLinkAddr + 0x400u64, 48u64, 0x2400u32, 4u32, 0u32)

    let sizeofcmds = UInt32(cur - (base + MACHO_HEADER64_BYTES))

    // Populate mach_header_64
    rawWriteU32(base + MACHO_HDR_OFF_MAGIC, MACHO_MH_MAGIC_64)
    rawWriteU32(base + MACHO_HDR_OFF_CPUTYPE, UInt32(MACHO_CPU_TYPE_ARM64))
    rawWriteU32(base + MACHO_HDR_OFF_CPUSUBTYPE, 0u32)
    rawWriteU32(base + MACHO_HDR_OFF_FILETYPE, MACHO_MH_EXECUTE)
    rawWriteU32(base + MACHO_HDR_OFF_NCMDS, 4u32)
    rawWriteU32(base + MACHO_HDR_OFF_SIZEOFCMDS, sizeofcmds)
    rawWriteU32(base + MACHO_HDR_OFF_FLAGS, 0x0020_0085u32)

    // Populate live CJFileHeaderV2 + MFuncDesc + GCFlags + CompactFuncMapEntryV3
    rawWriteU32(hdrRuntimeAddr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdrRuntimeAddr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(hdrRuntimeAddr + CJ_HDR_OFF_FLAGS, CJ_HEADER_FLAG_COMPACT_FUNC_MAP)
    let fdTbl = hdrRuntimeAddr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_FUNC_DESC) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(fdTbl, funcDescRuntimeAddr)
    rawWriteU64(fdTbl + 8u64, funcDescRuntimeAddr + 64u64)
    let gcTbl = hdrRuntimeAddr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GC_FLAGS) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(gcTbl, gcFlagsRuntimeAddr)
    rawWriteU64(gcTbl + 8u64, gcFlagsRuntimeAddr + 4u64)
    rawWriteU8(gcFlagsRuntimeAddr + 0u64, 1u8) // withSafepoint
    rawWriteU8(gcFlagsRuntimeAddr + 1u64, 1u8) // withBarrier
    rawWriteU8(gcFlagsRuntimeAddr + 2u64, 1u8) // hasStackPointerMap
    rawWriteU8(gcFlagsRuntimeAddr + 3u64, 0u8) // stackGrowConfig

    // MFuncDesc: codeSize = 0x80 at FUNC_DESC_OFF_CODE_SIZE
    rawWriteU32(funcDescRuntimeAddr + FUNC_DESC_OFF_CODE_SIZE, 0x80u32)

    // CompactFuncMapEntryV3 at compactMapRuntimeAddr: self-relative I32 (startRel, descRel)
    let startRel = Int32(Int64(fakeCodeStart) - Int64(compactMapRuntimeAddr))
    let descRel = Int32(Int64(funcDescRuntimeAddr) - Int64(compactMapRuntimeAddr))
    rawWriteU32(compactMapRuntimeAddr, UInt32(startRel))
    rawWriteU32(compactMapRuntimeAddr + 4u64, UInt32(descRel))
    // Trailing slot 1 (compact funcmap) at hdrRuntimeAddr + CJ_HDR_SIZE_V2 + 16
    let compactSlot = hdrRuntimeAddr + CJ_HDR_SIZE_V2 + UInt64(CJ_FUNC_MAP_SLOT_COMPACT) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(compactSlot, compactMapRuntimeAddr)
    rawWriteU64(compactSlot + 8u64, compactMapRuntimeAddr + 8u64)

    // --- Positive Verification ---
    let m = MachoMapping.make(base, arenaSize, slide)
    check("machoIsValid64 valid", machoIsValid64(m))
    check("machoCpuType == ARM64", machoCpuType(m) == MACHO_CPU_TYPE_ARM64)
    check("machoFileType == MH_EXECUTE", machoFileType(m) == MACHO_MH_EXECUTE)
    check("machoNumCmds == 4", machoNumCmds(m) == 4u32)

    // Segment lookup & slide application
    let segDataConst = findSegByString(m, "__DATA_CONST")
    check("found __DATA_CONST segment", segDataConst.found)
    checkEqU64("__DATA_CONST vmaddr", segDataConst.vmaddr, hdrLinkAddr)
    checkEqU64("__DATA_CONST runtimeAddr", segDataConst.runtimeAddr, hdrRuntimeAddr)
    check("nsects == 5", segDataConst.nsects == 5u32)

    let segMissing = findSegByString(m, "__NO_SUCH_SEG")
    check("missing segment not found", !segMissing.found)

    // Section lookups by kind (zero-scratch fast path)
    let secHdr = machoFindCjSectionByKind(m, MACHO_CJ_SEC_HEADER)
    check("found __cjmetaheader by kind", secHdr.found)
    checkEqU64("__cjmetaheader runtimeAddr", secHdr.runtimeAddr, hdrRuntimeAddr)
    checkEqU64("__cjmetaheader size", secHdr.size, 368u64)

    let secFd = machoFindCjSectionByKind(m, MACHO_CJ_SEC_FUNC_DESC)
    check("found __cjmethodinfo by kind", secFd.found)
    checkEqU64("__cjmethodinfo runtimeAddr", secFd.runtimeAddr, funcDescRuntimeAddr)

    let secSm = machoFindCjSectionByKind(m, MACHO_CJ_SEC_STACK_MAP)
    check("found __cjstackmap by kind", secSm.found)
    checkEqU64("__cjstackmap runtimeAddr", secSm.runtimeAddr, stackMapRuntimeAddr)

    let secTi = machoFindCjSectionByKind(m, MACHO_CJ_SEC_TYPE_INFO)
    check("found __cjtypeinfo by kind", secTi.found)
    checkEqU64("__cjtypeinfo runtimeAddr", secTi.runtimeAddr, typeInfoRuntimeAddr)

    let secTt = machoFindCjSectionByKind(m, MACHO_CJ_SEC_TYPE_TEMPLATE)
    check("found __cjtemplate by kind", secTt.found)
    checkEqU64("__cjtemplate runtimeAddr", secTt.runtimeAddr, templateRuntimeAddr)

    let secLeg = machoFindCjSectionByKind(m, MACHO_CJ_SEC_FUNC_MAP_LEGACY)
    check("found __cjfuncmap by kind", secLeg.found)
    checkEqU64("__cjfuncmap runtimeAddr", secLeg.runtimeAddr, legacyMapRuntimeAddr)

    let secCmp = machoFindCjSectionByKind(m, MACHO_CJ_SEC_FUNC_MAP_COMPACT)
    check("found __cjfuncmap3 by kind", secCmp.found)
    checkEqU64("__cjfuncmap3 runtimeAddr", secCmp.runtimeAddr, compactMapRuntimeAddr)

    // Full 16-byte non-NUL-terminated section name lookup
    let sec16 = findSecByString(m, "__CJ_METADATA", "__16char_secname")
    check("found 16-char full-width section name", sec16.found)
    checkEqU64("16-char section size == 48", sec16.size, 48u64)

    // Missing section returns found=false
    let secMiss = findSecByString(m, "__DATA_CONST", "__missing")
    check("missing section not found", !secMiss.found)

    // Address containment checks (slide-adjusted; __PAGEZERO with initprot=0 excluded)
    check("machoContainsAddr in __TEXT", machoContainsAddr(m, fakeCodeStart + 0x40u64))
    check("machoContainsAddr in __DATA_CONST", machoContainsAddr(m, hdrRuntimeAddr))
    check("machoContainsAddr rejects __PAGEZERO", !machoContainsAddr(m, 0x1000u64 + UInt64(slide)))
    check("machoContainsAddr rejects unmapped addr", !machoContainsAddr(m, base + 0x9000u64))

    // Negative slide test (verify signed arithmetic works when slide < 0)
    let negSlide: Int64 = -0x20000i64
    let mNeg = MachoMapping.make(base, arenaSize, negSlide)
    let secNeg = machoFindCjSectionByKind(mNeg, MACHO_CJ_SEC_HEADER)
    check("negative slide lookup found", secNeg.found)
    checkEqU64("negative slide runtimeAddr", secNeg.runtimeAddr, UInt64(Int64(hdrLinkAddr) + negSlide))

    // Live CJFileHeaderV2 discovery & registration into rt_loader image registry!
    checkEqU64("machoFindCjMetadataHeader == hdrRuntimeAddr", machoFindCjMetadataHeader(m), hdrRuntimeAddr)
    let slotIdx = machoRegisterFromMapping(m)
    check("machoRegisterFromMapping succeeded", slotIdx >= 0)
    checkEqU64("loaderLiveImageCount == 1", loaderLiveImageCount(), 1u64)
    checkEqU64("loaderFindFuncDesc(fakeCodeStart)", loaderFindFuncDesc(fakeCodeStart), funcDescRuntimeAddr)
    checkEqU64("loaderFindFuncDesc(fakeCodeStart+0x40)", loaderFindFuncDesc(fakeCodeStart + 0x40u64), funcDescRuntimeAddr)
    checkEqU64("loaderFindFuncDesc(past end) == 0", loaderFindFuncDesc(fakeCodeStart + 0x80u64), 0u64)
    check("loaderUnregisterImage succeeded", loaderUnregisterImage(hdrRuntimeAddr))
    checkEqU64("loaderLiveImageCount == 0 after unload", loaderLiveImageCount(), 0u64)
    checkEqU64("loaderFindFuncDesc == 0 after unload", loaderFindFuncDesc(fakeCodeStart), 0u64)

    // --- Negative / Malformed Buffer Controls ---
    check("null mapping rejected", !machoIsValid64(MachoMapping()))
    check("short mapping rejected", !machoIsValid64(MachoMapping.make(base, 16u64, 0i64)))
    check("truncated sizeofcmds rejected", !machoIsValid64(MachoMapping.make(base, 40u64, 0i64)))

    // Corrupt CJFileHeaderV2 magic inside __cjmetaheader -> rejected
    rawWriteU32(hdrRuntimeAddr + CJ_HDR_OFF_MAGIC, 0xBAD0_BEEFu32)
    checkEqU64("corrupt cjmetaheader rejected", machoFindCjMetadataHeader(m), 0u64)
    check("corrupt cjmetaheader register returns LOADER_ERR_BAD_HEADER",
        machoRegisterFromMapping(m) == LOADER_ERR_BAD_HEADER)

    // Corrupt Mach-O magic to CIGAM_64 -> rejected
    rawWriteU32(base + MACHO_HDR_OFF_MAGIC, MACHO_MH_CIGAM_64)
    check("MH_CIGAM_64 rejected", !machoIsValid64(m))
    check("MH_CIGAM_64 findSection not found", !machoFindCjSectionByKind(m, MACHO_CJ_SEC_HEADER).found)

    // Restore valid magic, inject cmdsize == 0 into load command 0 -> must terminate safely (no hang!)
    rawWriteU32(base + MACHO_HDR_OFF_MAGIC, MACHO_MH_MAGIC_64)
    rawWriteU32(base + MACHO_HEADER64_BYTES + MACHO_LC_OFF_CMDSIZE, 0u32)
    check("cmdsize == 0 terminates safely", !machoFindCjSectionByKind(m, MACHO_CJ_SEC_HEADER).found)

    let _ = sysMunmap(base, arenaSize)
}

main(): Int64 {
    testDarwinPalConstants()
    testSyntheticMachOImageAndRegistry()
    println("darwin_pal_test: passed=${g_passed}, failed=${g_failed}")
    return if (g_failed == 0) { 0 } else { 1 }
}
