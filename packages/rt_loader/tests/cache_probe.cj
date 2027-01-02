// Compiled only into the isolated loader test. Generate collisions using
// the actual hash, regardless of ASLR, without exposing runtime test APIs.
package rt_loader

public func dispatchSet(ti: UInt64, itf: UInt64): UInt64 {
    return timSet(ti, itf, true)
}

public func cacheContains(ti: UInt64, itf: UInt64, dispatch: Bool): Bool {
    let base = timSet(ti, itf, dispatch)
    var i = 0u64
    while (i < 4u64) {
        let slot = base + i * (if (dispatch) { 64u64 } else { 40u64 })
        if (timMatch(slot, ti, itf) && timAcquire(slot + 32u64) == timEpoch()) { return true }
        i++
    }
    return false
}
