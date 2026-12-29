// Compiled only into the isolated loader test. Generate collisions using
// the actual hash, regardless of ASLR, without exposing runtime test APIs.
package test_loader

public func dispatchSet(ti: UInt64, itf: UInt64): UInt64 {
    return timSet(ti, itf, true)
}

public func cacheContains(ti: UInt64, itf: UInt64, dispatch: Bool): Bool {
    let base = timSet(ti, itf, dispatch)
    for (i in 0..4) {
        let slot = base + UInt64(i) * (if (dispatch) { 64u64 } else { 40u64 })
        if (timMatch(slot, ti, itf) && timAcquire(slot + 32u64) == timEpoch()) { return true }
    }
    return false
}
