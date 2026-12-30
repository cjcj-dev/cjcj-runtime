package rt_loader

import rt_mem.{rawReadU64, rawWriteU32, rawWriteU64}
import rt_sys.{vmemCommitAnon, vmemRelease}

// Regression test for Bug 6: loaderIndexImageMetadata must reuse cleared
// outer-extension slots after loaderPurgeImageMetadata instead of exhausting
// TIM_MAX_OUTER_EXTS across unload/reload cycles.
@C
func outerExtSlotReuse(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }

    let hdr = page
    let slot = page + 512u64
    let ed = page + 1024u64

    // Minimal valid CJFileHeaderV2 with 1 OuterTypeExtension entry pointing to `ed`.
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let tableOff = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_OUTER_TYPE_EXTENSIONS) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(tableOff, slot)
    rawWriteU64(tableOff + 8u64, slot + 4u64)
    rawWriteU32(slot, UInt32(ed - slot))

    let mgr = timManager()
    if (mgr == 0u64) { return 2i32 }

    var cycle = 0u64
    let total = TIM_MAX_OUTER_EXTS + 64u64
    while (cycle < total) {
        let _ = loaderIndexImageMetadata(hdr)
        let cnt = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
        let list = rawReadU64(mgr + TIM_OFF_EXT_LIST)
        if (cnt != 1u64 || rawReadU64(list + OEXT_OFF_ED) != ed) {
            let _ = vmemRelease(page, 4096u64)
            return 3i32
        }
        let _ = loaderPurgeImageMetadata(hdr)
        cycle += 1u64
    }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}
