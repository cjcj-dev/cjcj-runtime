// Pure, Deterministic Adaptive Concurrency Width Controller (`rt_sched/width_ctl.cj`).
//
// Inspired by Blood's `std/rt/width_ctl.blood`, `std/rt/clotmon.blood`, and
// `std/sys/telemetry.blood`:
// - Zero heap allocation, zero globals, zero libc dependencies.
// - Non-harmonic 230ms +- 10% (207ms..253ms) xorshift64-jittered epoch to avoid
//   phase-locking onto Linux's 100ms CFS bandwidth period.
// - Sheds concurrency only on sustained host contention (`sustainEpochs` consecutive
//   epochs of excess CFS throttling beyond fractional-quota natural throttle, or
//   PSI CPU `some avg10` pressure), never below half the effective entitlement.
// - Recovers a held-back target below half entitlement (e.g., after cgroup quota
//   growth) toward half entitlement by at most 2x per clean, post-cooldown epoch,
//   probes back up by +1 when backlog is present and uncontended (suppressed under
//   high memory pressure), and restores the warm entitlement floor when idle and
//   uncontended (including upon waking from a disarmed `schmon` idle period).
// - Reads Linux cgroup v2 `cpu.max`, `cpu.stat`, `cpu.pressure`, `memory.pressure`
//   (falling back to `/proc/pressure/{cpu,memory}`) via raw `openat`/`read`/`close`
//   syscalls; cleanly falls back to a safe unthrottled no-op on non-Linux targets
//   or when cgroupfs/procfs files are absent.

package rt_sched

import rt_mem.{rawReadU8, rawWriteU8}
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sys.{SYS_NR_OPENAT, SYS_EINTR, sysSyscall4, sysRead, sysClose}

// =============================================================================
// 1. Constants & Pure Value Types
// =============================================================================

public const CTL_MODE_OBSERVE_ONLY: UInt32 = 0u32
public const CTL_MODE_ACTIVE: UInt32 = 1u32

public const CTL_PHASE_CRUISE: UInt32 = 0u32
public const CTL_PHASE_PROBE_UP: UInt32 = 1u32
public const CTL_PHASE_DRAIN: UInt32 = 2u32

public const CTL_REASON_INIT: UInt32 = 0u32
public const CTL_REASON_STEADY: UInt32 = 1u32
public const CTL_REASON_ENTITLEMENT_CHANGED: UInt32 = 2u32
public const CTL_REASON_CFS_THROTTLE: UInt32 = 3u32
public const CTL_REASON_PSI_PRESSURE: UInt32 = 4u32
public const CTL_REASON_MEM_PRESSURE: UInt32 = 5u32
public const CTL_REASON_PROBE_START: UInt32 = 6u32
public const CTL_REASON_PROBE_ACCEPTED: UInt32 = 7u32
public const CTL_REASON_PROBE_REJECTED: UInt32 = 8u32
public const CTL_REASON_IDLE_HOLD: UInt32 = 9u32

public const CTL_EPOCH_BASE_NS: UInt64 = 230_000_000u64
public const CTL_EPOCH_JITTER_NS: UInt64 = 23_000_000u64
public const CTL_DEFAULT_PERIOD_US: UInt64 = 100_000u64
public const CTL_SUSTAIN_EPOCHS_DEFAULT: UInt32 = 2u32
public const CTL_COOLDOWN_EPOCHS_DEFAULT: UInt32 = 3u32
public const CTL_THROTTLE_EXCESS_PM_DEFAULT: UInt32 = 100u32
public const CTL_PSI_SHRINK_BP_DEFAULT: UInt32 = 1500u32
public const CTL_MEM_PRESSURE_BP_HIGH: UInt32 = 1000u32
public const CTL_PROBE_GAIN_NUM_DEFAULT: UInt32 = 500u32
public const CTL_PROBE_BACKOFF_MAX: UInt32 = 4u32
public const CTL_MAX_SLOTS_DEFAULT: UInt32 = 256u32
const CTL_SEED_FALLBACK: UInt64 = 0x9e37_79b9_7f4a_7c15u64
const CTL_USED_PM_MAX: UInt64 = 1u64 << 32u64

@C
public struct WidthCtlConfig {
    public var epochBaseNs: UInt64 = CTL_EPOCH_BASE_NS
    public var epochJitterNs: UInt64 = CTL_EPOCH_JITTER_NS
    public var mode: UInt32 = CTL_MODE_ACTIVE
    public var throttleExcessPm: UInt32 = CTL_THROTTLE_EXCESS_PM_DEFAULT
    public var psiShrinkBp: UInt32 = CTL_PSI_SHRINK_BP_DEFAULT
    public var sustainEpochs: UInt32 = CTL_SUSTAIN_EPOCHS_DEFAULT
    public var cooldownEpochs: UInt32 = CTL_COOLDOWN_EPOCHS_DEFAULT
    public var probeGainNum: UInt32 = CTL_PROBE_GAIN_NUM_DEFAULT
    public var maxSlots: UInt32 = CTL_MAX_SLOTS_DEFAULT
    public var keepWarmFloor: Bool = true
}

@C
public struct WidthTelemetrySnapshot {
    public var nowNs: UInt64 = 0u64
    public var logicalCpus: UInt32 = 1u32
    public var psiCpuSomeAvg10Bp: UInt32 = 0u32
    public var quotaUs: UInt64 = 0u64
    public var periodUs: UInt64 = CTL_DEFAULT_PERIOD_US
    public var nrPeriods: UInt64 = 0u64
    public var nrThrottled: UInt64 = 0u64
    public var throttledUs: UInt64 = 0u64
    public var procCpuNs: UInt64 = 0u64
    public var psiMemSomeAvg10Bp: UInt32 = 0u32
    public var memPressureHigh: Bool = false
}

@C
public struct WidthCtlObs {
    public var hasBacklog: Bool = false
    public var busySlots: UInt32 = 0u32
    public var totalSlots: UInt32 = 1u32
}

@C
public struct WidthCtlDecision {
    public var recommendedTarget: UInt32 = 1u32
    public var appliedTarget: UInt32 = 1u32
    public var pEffInt: UInt32 = 1u32
    public var cEffPm: UInt32 = 1000u32
    public var nextEpochNs: UInt64 = CTL_EPOCH_BASE_NS
    public var phase: UInt32 = CTL_PHASE_CRUISE
    public var reason: UInt32 = CTL_REASON_INIT
    public var resized: Bool = false
}

@C
public struct WidthController {
    public var cfg: WidthCtlConfig = WidthCtlConfig()
    public var started: Bool = false
    public var target: UInt32 = 1u32
    public var pEff: UInt32 = 1u32
    public var cEffPm: UInt32 = 1000u32
    public var phase: UInt32 = CTL_PHASE_CRUISE
    public var cooldown: UInt32 = 0u32
    public var probeRejects: UInt32 = 0u32
    public var throttleStrikes: UInt32 = 0u32
    public var psiStrikes: UInt32 = 0u32
    public var prevNowNs: UInt64 = 0u64
    public var prevProcCpuNs: UInt64 = 0u64
    public var prevThrottledUs: UInt64 = 0u64
    public var prevNrPeriods: UInt64 = 0u64
    public var probeBaseUsedPm: UInt64 = 0u64
    public var rng: UInt64 = CTL_SEED_FALLBACK
    public var steps: UInt64 = 0u64
}

// =============================================================================
// 2. Overflow-Safe Arithmetic & Entitlement Math
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func widthSubSat(a: UInt64, b: UInt64): UInt64 {
    return if (a > b) { a - b } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func widthMinU64(a: UInt64, b: UInt64): UInt64 {
    return if (a < b) { a } else { b }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func widthMaxU64(a: UInt64, b: UInt64): UInt64 {
    return if (a > b) { a } else { b }
}

// Exact overflow-safe `floor(a * b / c)` using split-radix multiplication when `a * b`
// would exceed 64 bits; returns 0 on `c == 0` and saturates at `!0u64` on quotient overflow.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthMulDiv(a: UInt64, b: UInt64, c: UInt64): UInt64 {
    if (c == 0u64 || a == 0u64 || b == 0u64) { return 0u64 }
    if (a <= !0u64 / b) {
        return (a * b) / c
    }
    // Split a = q * c + r so a * b / c = q * b + (r * b) / c (with binary long division fallback).
    let q = a / c
    let r = a % c
    if (q > !0u64 / b) { return !0u64 }
    let hiTerm = q * b
    var remTerm = 0u64
    if (r == 0u64) {
        remTerm = 0u64
    } else if (r <= !0u64 / b) {
        remTerm = (r * b) / c
    } else {
        // Compute floor(r * b / c) directly via Russian-peasant modulo addition (r < c):
        var accQ = 0u64
        var accR = 0u64
        var i = 64u32
        while (i > 0u32) {
            i -= 1u32
            // Double (accQ, accR)
            if (accQ > (!0u64 >> 1u64)) { return !0u64 }
            accQ = accQ << 1u64
            let dblCarry = accR >= (c - accR)
            if (dblCarry) {
                accR = accR - (c - accR)
                if (accQ == !0u64) { return !0u64 }
                accQ += 1u64
            } else {
                accR = accR << 1u64
            }
            if (((b >> UInt64(i)) & 1u64) != 0u64) {
                if (accR >= c - r) {
                    accR = accR - (c - r)
                    if (accQ == !0u64) { return !0u64 }
                    accQ += 1u64
                } else {
                    accR += r
                }
            }
        }
        remTerm = accQ
    }
    return if (hiTerm > !0u64 - remTerm) { !0u64 } else { hiTerm + remTerm }
}

// Effective CPU entitlement `(pEffInt, cEffPm)`:
// - `cEffPm`: fractional entitlement in milli-CPUs (`min(logicalCpus * 1000, quota * 1000 / period)`).
// - `pEffInt`: `ceil(cEff)` clamped to `1..=maxSlots`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthEffectiveEntitlement(snap: WidthTelemetrySnapshot, maxSlots: UInt32): (UInt32, UInt32) {
    let cap = UInt64(if (maxSlots == 0u32) { 1u32 } else { maxSlots })
    var cpus = UInt64(snap.logicalCpus)
    if (cpus == 0u64) { cpus = 1u64 }
    if (cpus > cap) { cpus = cap }
    var cPm = cpus * 1000u64
    var p = cpus
    if (snap.quotaUs > 0u64) {
        let period = if (snap.periodUs == 0u64) { CTL_DEFAULT_PERIOD_US } else { snap.periodUs }
        let qPm = widthMulDiv(snap.quotaUs, 1000u64, period)
        if (qPm < cPm) { cPm = qPm }
        let qCpus = snap.quotaUs / period + (if (snap.quotaUs % period != 0u64) { 1u64 } else { 0u64 })
        if (qCpus < p) { p = qCpus }
    }
    if (cPm == 0u64) { cPm = 1u64 }
    if (p == 0u64) { p = 1u64 }
    if (p > cap) { p = cap }
    return (UInt32(p), UInt32(widthMinU64(cPm, 0xFFFF_FFFFu64)))
}

// Per-slot natural throttle caused solely by a fractional quota at `target`:
// `1 - c_eff / target` in per mille, or 0 when entitlement covers every slot.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func widthNaturalThrottlePm(cEffPm: UInt32, target: UInt32): UInt64 {
    let t = widthMaxU64(UInt64(target), 1u64)
    let perSlot = UInt64(cEffPm) / t
    return if (perSlot >= 1000u64) { 0u64 } else { 1000u64 - perSlot }
}

// Half-entitlement floor: `max(1, ceil(c_eff / 2))` capped by `maxSlots`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func widthFloorSlots(cEffPm: UInt32, maxSlots: UInt32): UInt32 {
    let cap = UInt64(if (maxSlots == 0u32) { 1u32 } else { maxSlots })
    let half = (UInt64(cEffPm) + 1999u64) / 2000u64
    let bounded = widthMinU64(half, cap)
    return UInt32(if (bounded == 0u64) { 1u64 } else { bounded })
}

// =============================================================================
// 3. Deterministic WidthController State Machine
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthCtlDefaultConfig(maxSlots: UInt32): WidthCtlConfig {
    var cfg = WidthCtlConfig()
    cfg.maxSlots = if (maxSlots == 0u32) { 1u32 } else { maxSlots }
    return cfg
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthCtlInit(cfg: WidthCtlConfig, seed: UInt64): WidthController {
    var ctl = WidthController()
    ctl.cfg = cfg
    ctl.rng = if (seed == 0u64) { CTL_SEED_FALLBACK } else { seed }
    return ctl
}

// Deterministic xorshift64 epoch delay in `[base - jitter, base + jitter]`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthNextEpochNs(ctl: CPointer<WidthController>): UInt64 {
    unsafe {
        var c = ctl.read()
        var x = c.rng
        if (x == 0u64) { x = CTL_SEED_FALLBACK }
        x = x ^ (x << 13u64)
        x = x ^ (x >> 7u64)
        x = x ^ (x << 17u64)
        c.rng = x
        let base = c.cfg.epochBaseNs
        let jitter = widthMinU64(c.cfg.epochJitterNs, base)
        ctl.write(c)
        if (jitter == 0u64 || jitter > (!0u64 - base) / 2u64) { return base }
        return base - jitter + (x % (2u64 * jitter + 1u64))
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthApplied(c: WidthController): UInt32 {
    return if (c.cfg.mode == CTL_MODE_ACTIVE) { c.target } else { c.pEff }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthDecide(ctl: CPointer<WidthController>, before: UInt32, reason: UInt32): WidthCtlDecision {
    let nextNs = widthNextEpochNs(ctl)
    let c = unsafe { ctl.read() }
    let applied = widthApplied(c)
    var dec = WidthCtlDecision()
    dec.recommendedTarget = c.target
    dec.appliedTarget = applied
    dec.pEffInt = c.pEff
    dec.cEffPm = c.cEffPm
    dec.nextEpochNs = nextNs
    dec.phase = c.phase
    dec.reason = reason
    dec.resized = applied != before
    return dec
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthApplyRejectCooldown(c: WidthController): WidthController {
    var out = c
    let shift = if (out.probeRejects < CTL_PROBE_BACKOFF_MAX) { out.probeRejects } else { CTL_PROBE_BACKOFF_MAX }
    let cd = widthMinU64(UInt64(out.cfg.cooldownEpochs) << UInt64(shift), 0xFFFF_FFFFu64)
    out.cooldown = UInt32(cd)
    out.phase = if (out.cooldown > 0u32) { CTL_PHASE_DRAIN } else { CTL_PHASE_CRUISE }
    if (out.probeRejects < CTL_PROBE_BACKOFF_MAX) { out.probeRejects += 1u32 }
    return out
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthCtlStep(
    ctl: CPointer<WidthController>,
    snap: WidthTelemetrySnapshot,
    obs: WidthCtlObs
): WidthCtlDecision {
    var c = unsafe { ctl.read() }
    let before = widthApplied(c)
    let (pEff, cEffPm) = widthEffectiveEntitlement(snap, c.cfg.maxSlots)
    c.steps += 1u64

    if (!c.started) {
        c.started = true
        c.pEff = pEff
        c.cEffPm = cEffPm
        c.target = pEff
        c.phase = CTL_PHASE_CRUISE
        c.prevNowNs = snap.nowNs
        c.prevProcCpuNs = snap.procCpuNs
        c.prevThrottledUs = snap.throttledUs
        c.prevNrPeriods = snap.nrPeriods
        unsafe { ctl.write(c) }
        let initial = widthApplied(c)
        return widthDecide(ctl, initial, CTL_REASON_INIT)
    }

    let dt = widthMaxU64(widthSubSat(snap.nowNs, c.prevNowNs), 1u64)
    let dCpu = widthSubSat(snap.procCpuNs, c.prevProcCpuNs)
    let dThrUs = widthSubSat(snap.throttledUs, c.prevThrottledUs)
    let dPeriods = widthSubSat(snap.nrPeriods, c.prevNrPeriods)
    c.prevNowNs = snap.nowNs
    c.prevProcCpuNs = snap.procCpuNs
    c.prevThrottledUs = snap.throttledUs
    c.prevNrPeriods = snap.nrPeriods

    let running = widthMaxU64(UInt64(before), 1u64)
    let usedPm = widthMinU64(widthMulDiv(dCpu, 1000u64, dt), CTL_USED_PM_MAX)
    let naturalPm = widthNaturalThrottlePm(cEffPm, before)
    let excessPm = naturalPm + UInt64(c.cfg.throttleExcessPm)

    // CFS throttling detection: prefer exact period-counted denominator when `nr_periods`
    // advanced; otherwise fall back to elapsed wall microseconds.
    var cfsThrottle = false
    if (dThrUs > 0u64) {
        let periodUs = if (snap.periodUs == 0u64) { CTL_DEFAULT_PERIOD_US } else { snap.periodUs }
        if (dPeriods > 0u64) {
            let denom = widthMulDiv(dPeriods, periodUs, 1u64)
            let ratePm = widthMulDiv(dThrUs, 1000u64, denom) / running
            cfsThrottle = ratePm > excessPm
        } else {
            let dtUs = widthMaxU64(dt / 1000u64, 1u64)
            let ratePm = widthMulDiv(dThrUs, 1000u64, dtUs) / running
            cfsThrottle = ratePm > excessPm
        }
    }

    let psiPressure = UInt64(snap.psiCpuSomeAvg10Bp) > UInt64(c.cfg.psiShrinkBp) + naturalPm * 10u64
    let memHigh = snap.memPressureHigh || snap.psiMemSomeAvg10Bp >= CTL_MEM_PRESSURE_BP_HIGH
    let entChanged = pEff != c.pEff
    let oldPEff = c.pEff
    c.pEff = pEff
    c.cEffPm = cEffPm

    // Entitlement shrink clamps immediately; entitlement growth jumps immediately if
    // target was already tracking entitlement and uncontended.
    if (entChanged && c.phase != CTL_PHASE_PROBE_UP) {
        if (c.target > pEff) {
            c.target = pEff
            c.throttleStrikes = 0u32
            c.psiStrikes = 0u32
            if (!cfsThrottle && !psiPressure && c.cooldown > 0u32) {
                c.cooldown -= 1u32
                if (c.cooldown == 0u32) { c.phase = CTL_PHASE_CRUISE }
            } else if (c.cooldown == 0u32) {
                c.phase = CTL_PHASE_CRUISE
            }
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_ENTITLEMENT_CHANGED)
        }
        if (c.target == oldPEff && c.target < pEff && !cfsThrottle && !psiPressure &&
            !memHigh && c.cooldown == 0u32 && c.throttleStrikes == 0u32 && c.psiStrikes == 0u32) {
            c.target = pEff
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_ENTITLEMENT_CHANGED)
        }
    }

    let sustain = if (c.cfg.sustainEpochs == 0u32) { 1u32 } else { c.cfg.sustainEpochs }

    // Contention handling (CFS throttle or PSI CPU pressure).
    if (cfsThrottle || psiPressure) {
        let why = if (cfsThrottle) { CTL_REASON_CFS_THROTTLE } else { CTL_REASON_PSI_PRESSURE }
        if (c.phase == CTL_PHASE_PROBE_UP) {
            if (c.target > 1u32) { c.target -= 1u32 }
            if (c.target > pEff) { c.target = pEff }
            c = widthApplyRejectCooldown(c)
            if (cfsThrottle && c.throttleStrikes < sustain) { c.throttleStrikes += 1u32 }
            if (psiPressure && c.psiStrikes < sustain) { c.psiStrikes += 1u32 }
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, if (entChanged) { CTL_REASON_ENTITLEMENT_CHANGED } else { CTL_REASON_PROBE_REJECTED })
        }
        if (cfsThrottle) {
            if (c.throttleStrikes < sustain) { c.throttleStrikes += 1u32 }
        } else {
            c.throttleStrikes = 0u32
        }
        if (psiPressure) {
            if (c.psiStrikes < sustain) { c.psiStrikes += 1u32 }
        } else {
            c.psiStrikes = 0u32
        }
        let readyCfs = cfsThrottle && c.throttleStrikes >= sustain
        let readyPsi = psiPressure && c.psiStrikes >= sustain
        if (!readyCfs && !readyPsi) {
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, if (entChanged) { CTL_REASON_ENTITLEMENT_CHANGED } else { why })
        }
        // Shed by 25% (at most halve per shed), floored at half entitlement (>= 1).
        let t = UInt64(c.target)
        let half = widthMaxU64((t + 1u64) / 2u64, 1u64)
        let floor = UInt64(widthFloorSlots(c.cEffPm, c.cfg.maxSlots))
        let next = widthMaxU64(widthMaxU64((t * 3u64) / 4u64, floor), half)
        if (next < t) {
            c.target = UInt32(next)
            c.cooldown = c.cfg.cooldownEpochs
            c.phase = if (c.cooldown > 0u32) { CTL_PHASE_DRAIN } else { CTL_PHASE_CRUISE }
            c.probeRejects = 0u32
            c.throttleStrikes = 0u32
            c.psiStrikes = 0u32
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, if (readyCfs) { CTL_REASON_CFS_THROTTLE } else { CTL_REASON_PSI_PRESSURE })
        }
        unsafe { ctl.write(c) }
        return widthDecide(ctl, before, if (entChanged) { CTL_REASON_ENTITLEMENT_CHANGED } else { why })
    }

    // Clean epoch: clear contention strikes.
    c.throttleStrikes = 0u32
    c.psiStrikes = 0u32

    var reason = if (entChanged) { CTL_REASON_ENTITLEMENT_CHANGED } else { CTL_REASON_STEADY }

    if (c.phase == CTL_PHASE_PROBE_UP) {
        c.phase = CTL_PHASE_CRUISE
        var gained = true
        if (c.cfg.mode == CTL_MODE_ACTIVE && c.probeBaseUsedPm > 0u64 && snap.procCpuNs > 0u64) {
            let w = widthMaxU64(widthSubSat(UInt64(c.target), 1u64), 1u64)
            let gain = widthSubSat(usedPm, c.probeBaseUsedPm)
            let need = widthMulDiv(UInt64(c.cfg.probeGainNum), c.probeBaseUsedPm, 1u64)
            gained = gain > 0u64 && widthMulDiv(gain, w * 1000u64, 1u64) >= need
        }
        if (!gained || memHigh) {
            if (c.target > 1u32) { c.target -= 1u32 }
            c = widthApplyRejectCooldown(c)
            if (c.target > pEff) { c.target = pEff }
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_PROBE_REJECTED)
        }
        c.probeRejects = 0u32
        if (c.target > pEff) {
            c.target = pEff
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_ENTITLEMENT_CHANGED)
        }
        unsafe { ctl.write(c) }
        return widthDecide(ctl, before, CTL_REASON_PROBE_ACCEPTED)
    } else if (c.cooldown > 0u32) {
        c.cooldown -= 1u32
        if (c.cooldown == 0u32) { c.phase = CTL_PHASE_CRUISE }
        unsafe { ctl.write(c) }
        return widthDecide(ctl, before, reason)
    }

    // Recovery below entitlement: warm-floor restore when idle, bounded catch-up
    // toward half entitlement after quota growth, or +1 probe when busy.
    if (c.target < pEff) {
        let idle = !obs.hasBacklog && obs.busySlots == 0u32
        if (idle) {
            if (c.cfg.keepWarmFloor && !memHigh) {
                c.target = pEff
                c.probeRejects = 0u32
                unsafe { ctl.write(c) }
                return widthDecide(ctl, before, CTL_REASON_IDLE_HOLD)
            }
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, if (memHigh) { CTL_REASON_MEM_PRESSURE } else { CTL_REASON_IDLE_HOLD })
        }
        if (memHigh) {
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_MEM_PRESSURE)
        }
        let floor = widthFloorSlots(c.cEffPm, c.cfg.maxSlots)
        let floorCap = if (floor < pEff) { floor } else { pEff }
        if (c.target < floorCap) {
            // Bounded catch-up (at most 2x per clean post-cooldown epoch, capped at
            // half entitlement) after cgroup quota growth left a held-back target
            // below the new half-entitlement floor. Stays in Cruise so ProbeUp
            // remains strictly +1, preserving WidthBounds and NoThrash.
            let doubled = widthMinU64(UInt64(c.target) * 2u64, UInt64(floorCap))
            c.target = UInt32(if (doubled > UInt64(c.target)) { doubled } else { UInt64(c.target) + 1u64 })
            c.phase = CTL_PHASE_CRUISE
            c.probeRejects = 0u32
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_ENTITLEMENT_CHANGED)
        }
        if (obs.hasBacklog || obs.busySlots >= c.target) {
            c.probeBaseUsedPm = usedPm
            c.target += 1u32
            c.phase = CTL_PHASE_PROBE_UP
            unsafe { ctl.write(c) }
            return widthDecide(ctl, before, CTL_REASON_PROBE_START)
        }
    }

    unsafe { ctl.write(c) }
    return widthDecide(ctl, before, reason)
}

// Minimum disarmed-idle duration before `schmon` reconciles idle-elapsed cooldown
// and warm-floor width restoration on wakeup (one width epoch).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func widthCtlWarmRestoreThresholdNs(ctl: CPointer<WidthController>): UInt64 {
    let base = unsafe { ctl.read().cfg.epochBaseNs }
    return if (base == 0u64) { CTL_EPOCH_BASE_NS } else { base }
}

// Reconciles a `WidthController` when `schmon` wakes after a disarmed idle period
// (`idleDurationNs >= widthCtlWarmRestoreThresholdNs(ctl)`):
// - Converts elapsed idle wall time into clean cooldown epochs so `NoThrash` is
//   preserved without leaving a shed width stuck after a quiet period.
// - When strictly more than `cooldown` full idle epochs elapsed, cancels any stale
//   in-flight probe and steps with idle observations so `keepWarmFloor` restores
//   `target = pEff` immediately (still honoring quota shrink, live PSI/CFS
//   contention, and `memPressureHigh`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthCtlOnIdleWake(
    ctl: CPointer<WidthController>,
    snap: WidthTelemetrySnapshot,
    obs: WidthCtlObs,
    idleDurationNs: UInt64
): WidthCtlDecision {
    let epochBase = widthCtlWarmRestoreThresholdNs(ctl)
    if (idleDurationNs < epochBase) {
        return widthCtlStep(ctl, snap, obs)
    }
    var c = unsafe { ctl.read() }
    if (!c.started) {
        return widthCtlStep(ctl, snap, obs)
    }
    let idleEpochs = idleDurationNs / epochBase
    let needCooldown = UInt64(c.cooldown)
    c.throttleStrikes = 0u32
    c.psiStrikes = 0u32
    if (idleEpochs > needCooldown) {
        c.cooldown = 0u32
        c.phase = CTL_PHASE_CRUISE
        c.probeBaseUsedPm = 0u64
        unsafe { ctl.write(c) }
        var idleObs = WidthCtlObs()
        idleObs.hasBacklog = false
        idleObs.busySlots = 0u32
        idleObs.totalSlots = obs.totalSlots
        return widthCtlStep(ctl, snap, idleObs)
    }
    let extraEpochs = idleEpochs - 1u64
    if (extraEpochs > 0u64) {
        c.cooldown -= UInt32(extraEpochs)
        if (c.cooldown == 0u32 && c.phase == CTL_PHASE_DRAIN) {
            c.phase = CTL_PHASE_CRUISE
        }
    }
    unsafe { ctl.write(c) }
    return widthCtlStep(ctl, snap, obs)
}

// =============================================================================
// 4. Zero-Alloc Portable Parsers (cgroup v2 `cpu.max`, `cpu.stat`, PSI)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func parseIsBlank(b: UInt8): Bool {
    return b == 32u8 || b == 9u8 || b == 13u8 || b == 10u8
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parseScanU64(buf: UInt64, len: UInt64, start: UInt64): (UInt64, UInt64, Bool) {
    var i = start
    var v = 0u64
    var ok = true
    while (i < len) {
        let b = rawReadU8(buf + i)
        if (b < 48u8 || b > 57u8) { break }
        let d = UInt64(b - 48u8)
        if (v > (!0u64 - d) / 10u64) { ok = false } else { v = v * 10u64 + d }
        i += 1u64
    }
    return (v, i, ok && i > start)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parseLineEnd(buf: UInt64, len: UInt64, start: UInt64): UInt64 {
    var i = start
    while (i < len && rawReadU8(buf + i) != 10u8) { i += 1u64 }
    return i
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parseMatchWord(buf: UInt64, len: UInt64, at: UInt64, key: UInt64, klen: UInt64): Bool {
    if (at > len || len - at < klen) { return false }
    var i = 0u64
    while (i < klen) {
        if (rawReadU8(buf + at + i) != rawReadU8(key + i)) { return false }
        i += 1u64
    }
    return at + klen == len || parseIsBlank(rawReadU8(buf + at + klen))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parseMatchPrefix(buf: UInt64, len: UInt64, at: UInt64, key: UInt64, klen: UInt64): Bool {
    if (at > len || len - at < klen) { return false }
    var i = 0u64
    while (i < klen) {
        if (rawReadU8(buf + at + i) != rawReadU8(key + i)) { return false }
        i += 1u64
    }
    return true
}

// Parses Linux cgroup v2 `cpu.max` (`"<quota|max> [period]"`) -> `(quotaUs, periodUs)`.
// Unlimited (`max`) or malformed input returns `(0, CTL_DEFAULT_PERIOD_US)`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthParseCgroupCpuMax(buf: UInt64, len: UInt64): (UInt64, UInt64) {
    if (buf == 0u64 || len == 0u64) { return (0u64, CTL_DEFAULT_PERIOD_US) }
    var i = 0u64
    while (i < len && parseIsBlank(rawReadU8(buf + i))) { i += 1u64 }
    if (i >= len) { return (0u64, CTL_DEFAULT_PERIOD_US) }
    var quota = 0u64
    var maxWord: VArray<UInt8, $3> = [109u8, 97u8, 120u8] // "max"
    let maxPtr = UInt64(unsafe { CPointer<UInt8>(inout maxWord).toUIntNative() })
    if (parseMatchWord(buf, len, i, maxPtr, 3u64)) {
        i += 3u64
    } else {
        let (q, end, ok) = parseScanU64(buf, len, i)
        if (!ok || q == 0u64) { return (0u64, CTL_DEFAULT_PERIOD_US) }
        if (end < len && !parseIsBlank(rawReadU8(buf + end))) { return (0u64, CTL_DEFAULT_PERIOD_US) }
        quota = q
        i = end
    }
    while (i < len && (rawReadU8(buf + i) == 32u8 || rawReadU8(buf + i) == 9u8)) { i += 1u64 }
    if (i >= len || rawReadU8(buf + i) == 10u8 || rawReadU8(buf + i) == 13u8) {
        return (quota, CTL_DEFAULT_PERIOD_US)
    }
    let (period, end, ok) = parseScanU64(buf, len, i)
    if (!ok || period == 0u64) { return (0u64, CTL_DEFAULT_PERIOD_US) }
    var j = end
    while (j < len && parseIsBlank(rawReadU8(buf + j))) { j += 1u64 }
    if (j != len) { return (0u64, CTL_DEFAULT_PERIOD_US) }
    return (quota, period)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parseStatField(buf: UInt64, len: UInt64, key: UInt64, klen: UInt64): UInt64 {
    var at = 0u64
    while (at < len) {
        let end = parseLineEnd(buf, len, at)
        if (parseMatchWord(buf, len, at, key, klen) && at + klen < end) {
            var v = at + klen
            while (v < end && (rawReadU8(buf + v) == 32u8 || rawReadU8(buf + v) == 9u8)) { v += 1u64 }
            let (val, stop, ok) = parseScanU64(buf, end, v)
            var tail = stop
            while (tail < end && (rawReadU8(buf + tail) == 32u8 || rawReadU8(buf + tail) == 9u8)) { tail += 1u64 }
            let clean = tail == end || (tail + 1u64 == end && rawReadU8(buf + tail) == 13u8)
            return if (ok && clean) { val } else { 0u64 }
        }
        at = if (end < len) { end + 1u64 } else { end }
    }
    return 0u64
}

// Parses Linux cgroup v2 `cpu.stat` -> `(nrPeriods, nrThrottled, throttledUsec)`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthParseCgroupCpuStat(buf: UInt64, len: UInt64): (UInt64, UInt64, UInt64) {
    if (buf == 0u64 || len == 0u64) { return (0u64, 0u64, 0u64) }
    // "nr_periods" (10), "nr_throttled" (12), "throttled_usec" (14)
    var kPer: VArray<UInt8, $10> = [110u8, 114u8, 95u8, 112u8, 101u8, 114u8, 105u8, 111u8, 100u8, 115u8]
    var kThr: VArray<UInt8, $12> = [110u8, 114u8, 95u8, 116u8, 104u8, 114u8, 111u8, 116u8, 116u8, 108u8, 101u8, 100u8]
    var kUsec: VArray<UInt8, $14> = [116u8, 104u8, 114u8, 111u8, 116u8, 116u8, 108u8, 101u8, 100u8, 95u8, 117u8, 115u8, 101u8, 99u8]
    let pPer = UInt64(unsafe { CPointer<UInt8>(inout kPer).toUIntNative() })
    let pThr = UInt64(unsafe { CPointer<UInt8>(inout kThr).toUIntNative() })
    let pUsec = UInt64(unsafe { CPointer<UInt8>(inout kUsec).toUIntNative() })
    return (
        parseStatField(buf, len, pPer, 10u64),
        parseStatField(buf, len, pThr, 12u64),
        parseStatField(buf, len, pUsec, 14u64)
    )
}

// Parses PSI `some avg10=<pct>` (`cpu.pressure` / `memory.pressure` / `/proc/pressure/*`)
// into basis points `0..=10000` (e.g., `12.34` -> `1234`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthParsePsiSomeAvg10Bp(buf: UInt64, len: UInt64): UInt32 {
    if (buf == 0u64 || len == 0u64) { return 0u32 }
    var kSome: VArray<UInt8, $4> = [115u8, 111u8, 109u8, 101u8] // "some"
    var kAvg10: VArray<UInt8, $6> = [97u8, 118u8, 103u8, 49u8, 48u8, 61u8] // "avg10="
    let pSome = UInt64(unsafe { CPointer<UInt8>(inout kSome).toUIntNative() })
    let pAvg10 = UInt64(unsafe { CPointer<UInt8>(inout kAvg10).toUIntNative() })
    var at = 0u64
    while (at < len) {
        let end = parseLineEnd(buf, len, at)
        if (parseMatchWord(buf, len, at, pSome, 4u64)) {
            var i = at + 4u64
            while (i < end) {
                while (i < end && parseIsBlank(rawReadU8(buf + i))) { i += 1u64 }
                if (parseMatchPrefix(buf, end, i, pAvg10, 6u64)) {
                    let (whole, stop, ok) = parseScanU64(buf, end, i + 6u64)
                    if (!ok) { return 0u32 }
                    var frac = 0u64
                    var j = stop
                    if (j < end && rawReadU8(buf + j) == 46u8) { // '.'
                        j += 1u64
                        var digits = 0u32
                        while (j < end) {
                            let b = rawReadU8(buf + j)
                            if (b < 48u8 || b > 57u8) { break }
                            if (digits < 2u32) { frac = frac * 10u64 + UInt64(b - 48u8) }
                            digits += 1u32
                            j += 1u64
                        }
                        if (digits == 1u32) { frac *= 10u64 }
                    }
                    if (j < end && !parseIsBlank(rawReadU8(buf + j))) { return 0u32 }
                    if (whole >= 100u64) { return 10000u32 }
                    return UInt32(whole * 100u64 + frac)
                }
                while (i < end && !parseIsBlank(rawReadU8(buf + i))) { i += 1u64 }
            }
            return 0u32
        }
        at = if (end < len) { end + 1u64 } else { end }
    }
    return 0u32
}

// =============================================================================
// 5. Linux Live cgroup v2 & PSI Telemetry Sampler (Non-Linux Safe No-Op)
// =============================================================================

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthReadSmallFile(pathPtr: UInt64, outBuf: UInt64, cap: UInt64): UInt64 {
    // AT_FDCWD (-100), O_RDONLY | O_NONBLOCK | O_CLOEXEC (0x80800)
    let fdRes = sysSyscall4(SYS_NR_OPENAT, -100, Int64(pathPtr), 0x80800, 0)
    if (fdRes.isErr()) { return 0u64 }
    let fd = fdRes.valI32()
    var total = 0u64
    let base = u64ToU8Ptr(outBuf)
    while (total < cap) {
        let r = sysRead(fd, unsafe { base + Int64(total) }, cap - total)
        if (r.isErr()) {
            if (r.errno() == SYS_EINTR) { continue }
            let _ = sysClose(fd)
            return 0u64
        }
        if (r.raw <= 0) { break }
        total += UInt64(r.raw)
    }
    let _ = sysClose(fd)
    return total
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthAppendPath(dst: UInt64, dstLen: UInt64, dstCap: UInt64, src: UInt64, srcLen: UInt64): UInt64 {
    if (dstLen + srcLen + 1u64 > dstCap) { return 0u64 }
    var i = 0u64
    while (i < srcLen) {
        rawWriteU8(dst + dstLen + i, rawReadU8(src + i))
        i += 1u64
    }
    rawWriteU8(dst + dstLen + srcLen, 0u8)
    return dstLen + srcLen
}

// Resolves this process's cgroup v2 directory into `dirBuf` (NUL-terminated), returning length.
// Always starts with `/sys/fs/cgroup` and rejects `..` or NUL components.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func widthResolveCgroupDir(dirBuf: UInt64, dirCap: UInt64, scratch: UInt64, scratchCap: UInt64): UInt64 {
    // "/sys/fs/cgroup" (14 bytes)
    var root: VArray<UInt8, $14> = [47u8, 115u8, 121u8, 115u8, 47u8, 102u8, 115u8, 47u8, 99u8, 103u8, 114u8, 111u8, 117u8, 112u8]
    let rootPtr = UInt64(unsafe { CPointer<UInt8>(inout root).toUIntNative() })
    let baseLen = widthAppendPath(dirBuf, 0u64, dirCap, rootPtr, 14u64)
    if (baseLen == 0u64) { return 0u64 }
    // "/proc/self/cgroup\0"
    var procCg: VArray<UInt8, $18> = [47u8, 112u8, 114u8, 111u8, 99u8, 47u8, 115u8, 101u8, 108u8, 102u8, 47u8, 99u8, 103u8, 114u8, 111u8, 117u8, 112u8, 0u8]
    let n = widthReadSmallFile(UInt64(unsafe { CPointer<UInt8>(inout procCg).toUIntNative() }), scratch, scratchCap)
    if (n == 0u64) { return baseLen }
    var at = 0u64
    while (at < n) {
        let end = parseLineEnd(scratch, n, at)
        if (end - at > 3u64 && rawReadU8(scratch + at) == 48u8 &&
            rawReadU8(scratch + at + 1u64) == 58u8 && rawReadU8(scratch + at + 2u64) == 58u8) {
            var stop = end
            if (stop > at + 3u64 && rawReadU8(scratch + stop - 1u64) == 13u8) { stop -= 1u64 }
            while (stop > at + 4u64 && rawReadU8(scratch + stop - 1u64) == 47u8) { stop -= 1u64 }
            if (stop <= at + 4u64 || rawReadU8(scratch + at + 3u64) != 47u8) { return baseLen }
            // Reject "/.." or NUL in relative path
            var k = at + 3u64
            while (k < stop) {
                let b = rawReadU8(scratch + k)
                if (b == 0u8) { return baseLen }
                if (b == 47u8 && k + 2u64 < stop && rawReadU8(scratch + k + 1u64) == 46u8 &&
                    rawReadU8(scratch + k + 2u64) == 46u8 &&
                    (k + 3u64 == stop || rawReadU8(scratch + k + 3u64) == 47u8)) {
                    return baseLen
                }
                k += 1u64
            }
            let relLen = stop - (at + 3u64)
            let full = widthAppendPath(dirBuf, baseLen, dirCap, scratch + at + 3u64, relLen)
            return if (full != 0u64) { full } else { baseLen }
        }
        at = if (end < n) { end + 1u64 } else { end }
    }
    return baseLen
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthSampleHost(nowNs: UInt64, logicalCpus: UInt32): WidthTelemetrySnapshot {
    var snap = WidthTelemetrySnapshot()
    snap.nowNs = nowNs
    snap.logicalCpus = if (logicalCpus == 0u32) { 1u32 } else { logicalCpus }

    var dirBuf = VArray<UInt8, $320>(repeat: 0u8)
    var pathBuf = VArray<UInt8, $384>(repeat: 0u8)
    var scratch = VArray<UInt8, $1024>(repeat: 0u8)
    let dirPtr = UInt64(unsafe { CPointer<UInt8>(inout dirBuf).toUIntNative() })
    let pathPtr = UInt64(unsafe { CPointer<UInt8>(inout pathBuf).toUIntNative() })
    let scratchPtr = UInt64(unsafe { CPointer<UInt8>(inout scratch).toUIntNative() })

    let dirLen = widthResolveCgroupDir(dirPtr, 320u64, scratchPtr, 1024u64)
    if (dirLen == 0u64) { return snap }

    // 1. Read `<cgroup>/cpu.max`
    var sufMax: VArray<UInt8, $8> = [47u8, 99u8, 112u8, 117u8, 46u8, 109u8, 97u8, 120u8] // "/cpu.max"
    let pMaxLen = widthAppendPath(pathPtr, 0u64, 384u64, dirPtr, dirLen)
    if (pMaxLen != 0u64 && widthAppendPath(pathPtr, pMaxLen, 384u64,
        UInt64(unsafe { CPointer<UInt8>(inout sufMax).toUIntNative() }), 8u64) != 0u64) {
        let nMax = widthReadSmallFile(pathPtr, scratchPtr, 1024u64)
        if (nMax > 0u64) {
            let (q, p) = widthParseCgroupCpuMax(scratchPtr, nMax)
            snap.quotaUs = q
            snap.periodUs = p
        }
    }

    // 2. Read `<cgroup>/cpu.stat`
    var sufStat: VArray<UInt8, $9> = [47u8, 99u8, 112u8, 117u8, 46u8, 115u8, 116u8, 97u8, 116u8] // "/cpu.stat"
    if (pMaxLen != 0u64 && widthAppendPath(pathPtr, pMaxLen, 384u64,
        UInt64(unsafe { CPointer<UInt8>(inout sufStat).toUIntNative() }), 9u64) != 0u64) {
        let nStat = widthReadSmallFile(pathPtr, scratchPtr, 1024u64)
        if (nStat > 0u64) {
            let (nrPer, nrThr, thrUs) = widthParseCgroupCpuStat(scratchPtr, nStat)
            snap.nrPeriods = nrPer
            snap.nrThrottled = nrThr
            snap.throttledUs = thrUs
        }
    }

    // 3. Read `<cgroup>/cpu.pressure` (fallback `/proc/pressure/cpu`)
    var sufCpuPsi: VArray<UInt8, $13> = [47u8, 99u8, 112u8, 117u8, 46u8, 112u8, 114u8, 101u8, 115u8, 115u8, 117u8, 114u8, 101u8] // "/cpu.pressure"
    var nCpuPsi = 0u64
    if (pMaxLen != 0u64 && widthAppendPath(pathPtr, pMaxLen, 384u64,
        UInt64(unsafe { CPointer<UInt8>(inout sufCpuPsi).toUIntNative() }), 13u64) != 0u64) {
        nCpuPsi = widthReadSmallFile(pathPtr, scratchPtr, 1024u64)
    }
    if (nCpuPsi == 0u64) {
        var procCpuPsi: VArray<UInt8, $19> = [47u8, 112u8, 114u8, 111u8, 99u8, 47u8, 112u8, 114u8, 101u8, 115u8, 115u8, 117u8, 114u8, 101u8, 47u8, 99u8, 112u8, 117u8, 0u8]
        nCpuPsi = widthReadSmallFile(UInt64(unsafe { CPointer<UInt8>(inout procCpuPsi).toUIntNative() }), scratchPtr, 1024u64)
    }
    if (nCpuPsi > 0u64) {
        snap.psiCpuSomeAvg10Bp = widthParsePsiSomeAvg10Bp(scratchPtr, nCpuPsi)
    }

    // 4. Read `<cgroup>/memory.pressure` (fallback `/proc/pressure/memory`)
    var sufMemPsi: VArray<UInt8, $16> = [47u8, 109u8, 101u8, 109u8, 111u8, 114u8, 121u8, 46u8, 112u8, 114u8, 101u8, 115u8, 115u8, 117u8, 114u8, 101u8] // "/memory.pressure"
    var nMemPsi = 0u64
    if (pMaxLen != 0u64 && widthAppendPath(pathPtr, pMaxLen, 384u64,
        UInt64(unsafe { CPointer<UInt8>(inout sufMemPsi).toUIntNative() }), 16u64) != 0u64) {
        nMemPsi = widthReadSmallFile(pathPtr, scratchPtr, 1024u64)
    }
    if (nMemPsi == 0u64) {
        var procMemPsi: VArray<UInt8, $22> = [47u8, 112u8, 114u8, 111u8, 99u8, 47u8, 112u8, 114u8, 101u8, 115u8, 115u8, 117u8, 114u8, 101u8, 47u8, 109u8, 101u8, 109u8, 111u8, 114u8, 121u8, 0u8]
        nMemPsi = widthReadSmallFile(UInt64(unsafe { CPointer<UInt8>(inout procMemPsi).toUIntNative() }), scratchPtr, 1024u64)
    }
    if (nMemPsi > 0u64) {
        snap.psiMemSomeAvg10Bp = widthParsePsiSomeAvg10Bp(scratchPtr, nMemPsi)
        snap.memPressureHigh = snap.psiMemSomeAvg10Bp >= CTL_MEM_PRESSURE_BP_HIGH
    }

    return snap
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func widthSampleHost(nowNs: UInt64, logicalCpus: UInt32): WidthTelemetrySnapshot {
    var snap = WidthTelemetrySnapshot()
    snap.nowNs = nowNs
    snap.logicalCpus = if (logicalCpus == 0u32) { 1u32 } else { logicalCpus }
    return snap
}
