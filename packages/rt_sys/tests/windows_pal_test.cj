// Host-runnable Unit & Synthetic PE32+ Loader Verification Suite
// Tests:
//   1. Pure-Cangjie PE32+ / COFF parser (`packages/rt_loader/src/pe_image.cj`):
//      - DOS header (`MZ`), NT signature (`PE\0\0`), COFF FileHeader, OptionalHeader64
//      - Both memory-mapped (loaded HMODULE) and raw file-buffer RVA translation
//      - 8-byte inline COFF section names (`.header`, `.cjsm`, `.text`) AND
//        COFF string-table long section names (`"/4"` -> `.cjmetadata`)
//      - DataDirectory lookup (`PE_DIR_EXCEPTION` / `.pdata`)
//      - `CJFileHeaderV2` discovery (`.header` primary + `.cjmetadata` fallback)
//      - Live registration & unregistration into `rt_loader`'s `image_registry`
//      - Strict corruption & truncation rejection (bad MZ, bad PE, PE32 0x10B, OOB)
//   2. Cross-OS Win64 PAL constant invariants in `rt_sys` (`vmem.cj` / `futex.cj`).

package windows_pal_test

import rt_loader.*
import rt_mem.{rawReadU32, rawWriteU8, rawWriteU32, rawWriteU64, rawMemZero}
import rt_sys.{
    KernelTimespec,
    SysResult,
    sysMmap,
    sysMunmap,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    WIN_MEM_COMMIT,
    WIN_MEM_RESERVE,
    WIN_MEM_REPLACE_PLACEHOLDER,
    WIN_MEM_RESERVE_PLACEHOLDER
}

var g_passed: Int64 = 0
var g_failed: Int64 = 0

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] windows_pal_test: ${name}")
    }
}

func checkEqU64(name: String, actual: UInt64, expected: UInt64): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] windows_pal_test: ${name}: expected ${expected}, got ${actual}")
    }
}

func writeU16(addr: UInt64, val: UInt16): Unit {
    rawWriteU8(addr, UInt8(val & 0xFFu16))
    rawWriteU8(addr + 1u64, UInt8((val >> 8u16) & 0xFFu16))
}

func writeAscii(addr: UInt64, bytes: Array<UInt8>): Unit {
    var i: Int64 = 0
    while (i < bytes.size) {
        rawWriteU8(addr + UInt64(i), bytes[i])
        i = i + 1
    }
}

func writeSectionHeader(
    shAddr: UInt64,
    nameBytes: Array<UInt8>,
    vsize: UInt32,
    vaddr: UInt32,
    rawSize: UInt32,
    rawPtr: UInt32,
    chars: UInt32
): Unit {
    rawMemZero(shAddr, PE_SECTION_HEADER_SIZE)
    writeAscii(shAddr, nameBytes)
    rawWriteU32(shAddr + 8u64, vsize)
    rawWriteU32(shAddr + 12u64, vaddr)
    rawWriteU32(shAddr + 16u64, rawSize)
    rawWriteU32(shAddr + 20u64, rawPtr)
    rawWriteU32(shAddr + 36u64, chars)
}

func writeValidCjHeader(hdrAddr: UInt64): Unit {
    rawMemZero(hdrAddr, 512u64)
    rawWriteU32(hdrAddr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdrAddr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(hdrAddr + CJ_HDR_OFF_FLAGS, CJ_HEADER_FLAG_MANAGED_CODE_MAP | CJ_HEADER_FLAG_COMPACT_FUNC_MAP)
}

// Builds a complete synthetic PE32+ image inside `buf` (`bufSize == 32768`).
// Sections:
//   0: `.text`       VA=0x1000 VSize=0x0400 RawPtr=0x0400 RawSize=0x0400
//   1: `.pdata`      VA=0x2000 VSize=0x0024 RawPtr=0x0800 RawSize=0x0200
//   2: `.header`     VA=0x3000 VSize=0x0200 RawPtr=0x0A00 RawSize=0x0200
//   3: `/4`          VA=0x4000 VSize=0x0200 RawPtr=0x0C00 RawSize=0x0200 (COFF string table -> ".cjmetadata")
//   4: `.cjsm`       VA=0x5000 VSize=0x0040 RawPtr=0x0E00 RawSize=0x0200
// COFF SymbolTable at 0x6000 (1 dummy symbol = 18B) + StringTable at 0x6012 (".cjmetadata\0").
func buildSyntheticPe32Plus(buf: UInt64, bufSize: UInt64, isMemoryMapped: Bool): Unit {
    rawMemZero(buf, bufSize)

    // 1. DOS Header
    writeU16(buf, PE_DOS_MAGIC) // "MZ"
    let ntOff = 0x80u64
    rawWriteU32(buf + PE_DOS_OFF_LFANEW, UInt32(ntOff))

    // 2. NT Signature + COFF FileHeader (20B @ ntOff+4)
    rawWriteU32(buf + ntOff, PE_NT_SIGNATURE) // "PE\0\0"
    let coff = buf + ntOff + 4u64
    writeU16(coff + 0u64, PE_MACHINE_AMD64)    // Machine = AMD64
    writeU16(coff + 2u64, 5u16)                // NumberOfSections = 5
    rawWriteU32(coff + 8u64, 0x6000u32)        // PointerToSymbolTable
    rawWriteU32(coff + 12u64, 1u32)            // NumberOfSymbols = 1
    writeU16(coff + 16u64, 240u16)             // SizeOfOptionalHeader = 240 (112 + 16*8)

    // 3. OptionalHeader64 (240B @ ntOff+24)
    let opt = buf + ntOff + 24u64
    writeU16(opt + 0u64, PE_OPT_MAGIC_PE32PLUS) // Magic = 0x020B
    rawWriteU32(opt + 16u64, 0x1020u32)         // AddressOfEntryPoint
    rawWriteU64(opt + 24u64, 0x0000000140000000u64) // ImageBase
    rawWriteU32(opt + 56u64, UInt32(bufSize))   // SizeOfImage
    rawWriteU32(opt + 60u64, 0x400u32)          // SizeOfHeaders
    rawWriteU32(opt + 108u64, 16u32)            // NumberOfRvaAndSizes

    // DataDirectory[3] = PE_DIR_EXCEPTION (`.pdata`)
    let ddBase = opt + 112u64
    rawWriteU32(ddBase + UInt64(PE_DIR_EXCEPTION) * 8u64, 0x2000u32)
    rawWriteU32(ddBase + UInt64(PE_DIR_EXCEPTION) * 8u64 + 4u64, 0x24u32)

    // 4. Section Headers (5 * 40B @ opt + 240)
    let secBase = opt + 240u64
    writeSectionHeader(secBase + 0u64 * 40u64, [46u8, 116u8, 101u8, 120u8, 116u8], // ".text"
        0x400u32, 0x1000u32, 0x400u32, 0x0400u32, 0x60000020u32)
    writeSectionHeader(secBase + 1u64 * 40u64, [46u8, 112u8, 100u8, 97u8, 116u8, 97u8], // ".pdata"
        0x24u32, 0x2000u32, 0x200u32, 0x0800u32, 0x40000040u32)
    writeSectionHeader(secBase + 2u64 * 40u64, [46u8, 104u8, 101u8, 97u8, 100u8, 101u8, 114u8], // ".header"
        0x200u32, 0x3000u32, 0x200u32, 0x0A00u32, 0xC0000040u32)
    writeSectionHeader(secBase + 3u64 * 40u64, [47u8, 52u8], // "/4" -> COFF string table offset 4
        0x200u32, 0x4000u32, 0x200u32, 0x0C00u32, 0x40000040u32)
    writeSectionHeader(secBase + 4u64 * 40u64, [46u8, 99u8, 106u8, 115u8, 109u8], // ".cjsm"
        0x40u32, 0x5000u32, 0x200u32, 0x0E00u32, 0x40000040u32)

    // 5. COFF String Table at 0x6000 + 18 = 0x6012: [u32 size=16] + ".cjmetadata\0"
    let strTab = buf + 0x6000u64 + PE_COFF_SYMBOL_SIZE
    rawWriteU32(strTab, 16u32)
    writeAscii(strTab + 4u64, [46u8, 99u8, 106u8, 109u8, 101u8, 116u8, 97u8, 100u8, 97u8, 116u8, 97u8, 0u8])

    // 6. Populate section payloads at VA (if memory-mapped) or RawPtr (if raw file buffer)
    let hdrOff = if (isMemoryMapped) { 0x3000u64 } else { 0x0A00u64 }
    let metaOff = if (isMemoryMapped) { 0x4000u64 } else { 0x0C00u64 }
    let pdataOff = if (isMemoryMapped) { 0x2000u64 } else { 0x0800u64 }
    let cjsmOff = if (isMemoryMapped) { 0x5000u64 } else { 0x0E00u64 }

    writeValidCjHeader(buf + hdrOff)
    writeValidCjHeader(buf + metaOff)
    rawWriteU32(buf + pdataOff + 0u64, 0x1000u32) // RUNTIME_FUNCTION.BeginAddress
    rawWriteU32(buf + pdataOff + 4u64, 0x1100u32) // RUNTIME_FUNCTION.EndAddress
    rawWriteU32(buf + pdataOff + 8u64, 0x2100u32) // RUNTIME_FUNCTION.UnwindData
    rawWriteU32(buf + cjsmOff, 0xCAFEBABEu32)
}

func testMemoryMappedPe32Plus(): Unit {
    let sz = 32768u64
    let mr = sysMmap(0u64, sz, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic memory-mapped PE32+ buffer", mr.isOk())
    let base = mr.valU64()
    buildSyntheticPe32Plus(base, sz, true)

    let sr = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap scratch page", sr.isOk())
    let scratch = sr.valU64()

    let img = peImageFromMemory(base, sz)
    check("peIsValid64 accepts valid synthetic PE32+", peIsValid64(img))

    let info = peParseHeader(img)
    check("peParseHeader.valid == true", info.valid)
    checkEqU64("machine == AMD64", UInt64(info.machine), UInt64(PE_MACHINE_AMD64))
    checkEqU64("numberOfSections == 5", UInt64(info.numberOfSections), 5u64)
    checkEqU64("imageBase == 0x140000000", info.imageBase, 0x0000000140000000u64)
    checkEqU64("entryPointRva == 0x1020", UInt64(info.entryPointRva), 0x1020u64)
    checkEqU64("peEntry == base + 0x1020", peEntry(img), base + 0x1020u64)
    checkEqU64("numDataDirectories == 16", UInt64(info.numDataDirectories), 16u64)

    // RVA-to-address conversion
    checkEqU64("peRvaToAddr(0x5000) == base + 0x5000", peRvaToAddr(img, 0x5000u32), base + 0x5000u64)
    checkEqU64("peRvaToAddr(OOB) == 0", peRvaToAddr(img, 0x90000u32), 0u64)

    // DataDirectory[PE_DIR_EXCEPTION] (`.pdata`)
    let dd = peGetDataDirectory(img, PE_DIR_EXCEPTION)
    check("pdata DataDirectory valid", dd.valid)
    checkEqU64("pdata rva == 0x2000", UInt64(dd.rva), 0x2000u64)
    checkEqU64("pdata size == 0x24", UInt64(dd.size), 0x24u64)
    checkEqU64("pdata addr == base + 0x2000", dd.addr, base + 0x2000u64)
    checkEqU64("pdata first BeginAddress == 0x1000", UInt64(rawReadU32(dd.addr)), 0x1000u64)

    // Inline 8-byte COFF section lookup (`.cjsm`)
    writeAscii(scratch, [46u8, 99u8, 106u8, 115u8, 109u8]) // ".cjsm"
    let secCjsm = peFindSection(img, unsafe { CPointer<UInt8>() + Int64(scratch) }, 5)
    check(".cjsm section found", secCjsm.found)
    checkEqU64(".cjsm addr == base + 0x5000", secCjsm.addr, base + 0x5000u64)
    checkEqU64(".cjsm size == 0x40", secCjsm.size, 0x40u64)
    checkEqU64(".cjsm sentinel == 0xCAFEBABE", UInt64(rawReadU32(secCjsm.addr)), 0xCAFEBABEu64)

    // Nonexistent section must fail cleanly
    writeAscii(scratch, [46u8, 110u8, 111u8, 112u8, 101u8]) // ".nope"
    let secMiss = peFindSection(img, unsafe { CPointer<UInt8>() + Int64(scratch) }, 5)
    check("nonexistent section not found", !secMiss.found)

    // Metadata header discovery: primary `.header` (base + 0x3000)
    let hdr1 = peLocateMetadataHeader(img, scratch)
    checkEqU64("peLocateMetadataHeader finds .header first", hdr1, base + 0x3000u64)

    // Live registration & unregistration into `rt_loader` registry
    let beforeCount = loaderLiveImageCount()
    let slot = peRegisterImage(img, scratch)
    check("peRegisterImage succeeds (slot >= 0)", slot >= 0)
    checkEqU64("loaderLiveImageCount incremented", UInt64(loaderLiveImageCount()), UInt64(beforeCount + 1))
    check("peUnregisterImage succeeds", peUnregisterImage(img, scratch))
    checkEqU64("loaderLiveImageCount restored", UInt64(loaderLiveImageCount()), UInt64(beforeCount))

    // PointerToSymbolTable is a file offset. Even plausible bytes at
    // that RVA in a loaded DLL must not be interpreted as a string table.
    rawWriteU32(base + 0x3000u64 + CJ_HDR_OFF_MAGIC, 0u32)
    checkEqU64("mapped image ignores file-only COFF names", peLocateMetadataHeader(img, scratch + 32u64), 0u64)

    let _ = sysMunmap(scratch, 4096u64)
    let _ = sysMunmap(base, sz)
}

func testRawFileBufferPe32Plus(): Unit {
    let sz = 32768u64
    let mr = sysMmap(0u64, sz, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic raw-file PE32+ buffer", mr.isOk())
    let base = mr.valU64()
    buildSyntheticPe32Plus(base, sz, false)

    let sr = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    let scratch = sr.valU64()

    let img = peImageFromFileBuffer(base, sz)
    check("raw-file peIsValid64 accepts valid buffer", peIsValid64(img))
    checkEqU64("raw-file peEntry == imageBase + 0x1020", peEntry(img), 0x0000000140001020u64)

    // RVA 0x5000 (.cjsm) must translate to RawPtr 0x0E00!
    checkEqU64("raw-file peRvaToAddr(0x5000) == base + 0x0E00", peRvaToAddr(img, 0x5000u32), base + 0x0E00u64)
    checkEqU64("raw-file .cjsm payload == 0xCAFEBABE", UInt64(rawReadU32(peRvaToAddr(img, 0x5000u32))), 0xCAFEBABEu64)

    // Metadata header discovery resolves to RawPtr 0x0A00!
    let hdr = peLocateMetadataHeader(img, scratch)
    checkEqU64("raw-file peLocateMetadataHeader == base + 0x0A00", hdr, base + 0x0A00u64)

    // COFF string-table long section lookup (`.cjmetadata`)
    writeAscii(scratch, [46u8, 99u8, 106u8, 109u8, 101u8, 116u8, 97u8, 100u8, 97u8, 116u8, 97u8]) // ".cjmetadata"
    let secLong = peFindSection(img, unsafe { CPointer<UInt8>() + Int64(scratch) }, 11)
    check(".cjmetadata long COFF section found", secLong.found)
    checkEqU64(".cjmetadata addr == base + 0x0C00", secLong.addr, base + 0x0C00u64)

    rawWriteU32(base + 0x0A00u64 + CJ_HDR_OFF_MAGIC, 0u32)
    checkEqU64("raw-file fallback to .cjmetadata", peLocateMetadataHeader(img, scratch + 32u64), base + 0x0C00u64)

    let _ = sysMunmap(scratch, 4096u64)
    let _ = sysMunmap(base, sz)
}

func testCorruptionAndBoundsRejection(): Unit {
    let sz = 32768u64
    let mr = sysMmap(0u64, sz, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    let base = mr.valU64()

    // 1. Null / tiny buffer rejected
    check("null PeImage rejected", !peIsValid64(peImageFromMemory(0u64, sz)))
    check("tiny PeImage rejected", !peIsValid64(peImageFromMemory(base, 32u64)))

    // 2. Corrupt DOS magic rejected
    buildSyntheticPe32Plus(base, sz, true)
    writeU16(base, 0x454Cu16) // "LE" instead of "MZ"
    check("corrupt DOS magic rejected", !peIsValid64(peImageFromMemory(base, sz)))

    // 3. Corrupt PE signature rejected
    buildSyntheticPe32Plus(base, sz, true)
    rawWriteU32(base + 0x80u64, 0x0000454Eu32) // "NE\0\0"
    check("corrupt PE signature rejected", !peIsValid64(peImageFromMemory(base, sz)))

    // 4. PE32 (0x10B) rejected by PE32+ parser
    buildSyntheticPe32Plus(base, sz, true)
    writeU16(base + 0x80u64 + 24u64, 0x010Bu16)
    check("32-bit PE32 (0x10B) rejected", !peIsValid64(peImageFromMemory(base, sz)))

    // 5. Out-of-bounds e_lfanew rejected
    buildSyntheticPe32Plus(base, sz, true)
    rawWriteU32(base + PE_DOS_OFF_LFANEW, 0xFFFF0000u32)
    check("OOB e_lfanew rejected", !peIsValid64(peImageFromMemory(base, sz)))

    // 6. Out-of-bounds section count rejected
    buildSyntheticPe32Plus(base, sz, true)
    writeU16(base + 0x80u64 + 4u64 + 2u64, 2000u16)
    check("OOB section table rejected", !peIsValid64(peImageFromMemory(base, sz)))

    let _ = sysMunmap(base, sz)
}

func testWinPalConstants(): Unit {
    checkEqU64("WIN_MEM_COMMIT == 0x1000", UInt64(WIN_MEM_COMMIT), 0x1000u64)
    checkEqU64("WIN_MEM_RESERVE == 0x2000", UInt64(WIN_MEM_RESERVE), 0x2000u64)
    checkEqU64("WIN_MEM_REPLACE_PLACEHOLDER == 0x4000", UInt64(WIN_MEM_REPLACE_PLACEHOLDER), 0x4000u64)
    checkEqU64("WIN_MEM_RESERVE_PLACEHOLDER == 0x40000", UInt64(WIN_MEM_RESERVE_PLACEHOLDER), 0x40000u64)

    let ts = KernelTimespec.fromNanos(2500000000u64)
    checkEqU64("KernelTimespec.tvSec == 2", UInt64(ts.tvSec), 2u64)
    checkEqU64("KernelTimespec.tvNsec == 500000000", UInt64(ts.tvNsec), 500000000u64)

    let errRes = SysResult.make(-110)
    check("SysResult(-110).isErr()", errRes.isErr())
    checkEqU64("SysResult(-110).errno() == 110", UInt64(errRes.errno()), 110u64)
}

main(): Int64 {
    testMemoryMappedPe32Plus()
    testRawFileBufferPe32Plus()
    testCorruptionAndBoundsRejection()
    testWinPalConstants()
    println("WINDOWS_PAL_PE_TEST passed=${g_passed} failed=${g_failed}")
    return if (g_failed == 0) { 0 } else { 1 }
}
