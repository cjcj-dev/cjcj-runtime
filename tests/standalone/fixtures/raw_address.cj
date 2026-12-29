// Link the freestanding fixture to the installed runtime archive.
package raw_address

import rt_net.{netRawAddressCreate, netRawAddressDestroy, netRawAddressLenGet}
import rt_mem.{rawReadU64, rawWriteU64}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rawAddressMain(): Int32 {
    var buf = VArray<UInt64, $496>(repeat: 0u64)
    let src = unsafe { UInt64(CPointer<UInt64>(inout buf).toUIntNative()) }
    if (netRawAddressCreate(src, 3969u32) != 0u64 || netRawAddressCreate(src, 0u32) != 0u64) { return 1i32 }
    var held = VArray<UInt64, $80>(repeat: 0u64)
    var i = 0
    while (i < 80) {
        rawWriteU64(src, UInt64(i + 1))
        let page = netRawAddressCreate(src, 3968u32)
        if (page == 0u64 || rawReadU64(page) != page + 32u64 || netRawAddressLenGet(page) != 3968u32) {
            return 2i32
        }
        held[i] = page
        i++
    }
    i = 0
    while (i < 80) {
        if (rawReadU64(held[i] + 32u64) != UInt64(i + 1)) { return 3i32 }
        let _ = netRawAddressDestroy(held[i])
        i++
    }
    i = 0
    while (i < 10000) {
        let page = netRawAddressCreate(src, 8u32)
        if (page != held[0] || rawReadU64(page + 64u64) != 0u64) { return 4i32 }
        rawWriteU64(page + 64u64, 1u64)
        let _ = netRawAddressDestroy(page)
        i++
    }
    return 0i32
}
