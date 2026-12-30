// Live regression test for Bug 4: >512B ref-bearing struct constructor and
// sret0 return via std.reflect apply under GC stress + slab poison.
import std.reflect.*
import std.runtime.*
import std.sync.*

public class BoxObj {
    public let tag: String
    public let id: Int64
    public let payload: Array<Int64>
    public init(tag: String, id: Int64) {
        this.tag = tag
        this.id = id
        this.payload = Array<Int64>(16, repeat: id + 7)
    }
}

func fillNewPage(): Unit {
    for (i in 0..4000) {
        let _ = Array<Int64>(128, repeat: i)
    }
}

func makeTag(seed: Int64): String {
    fillNewPage()
    return "fresh-label-${seed}-${seed * 17}"
}

func makeBox(seed: Int64): BoxObj {
    fillNewPage()
    return BoxObj("ctor-gc-${seed}", seed + 100)
}

func churnAndGc(): Unit {
    for (_ in 0..3) {
        gc(heavy: true)
        fillNewPage()
    }
    gc(heavy: true)
}

public struct BigCtorGc {
    public let a0: Int64; public let a1: Int64; public let a2: Int64; public let a3: Int64
    public let a4: Int64; public let a5: Int64; public let a6: Int64; public let a7: Int64
    public let b0: Int64; public let b1: Int64; public let b2: Int64; public let b3: Int64
    public let b4: Int64; public let b5: Int64; public let b6: Int64; public let b7: Int64
    public let c0: Int64; public let c1: Int64; public let c2: Int64; public let c3: Int64
    public let c4: Int64; public let c5: Int64; public let c6: Int64; public let c7: Int64
    public let d0: Int64; public let d1: Int64; public let d2: Int64; public let d3: Int64
    public let d4: Int64; public let d5: Int64; public let d6: Int64; public let d7: Int64
    public let e0: Int64; public let e1: Int64; public let e2: Int64; public let e3: Int64
    public let e4: Int64; public let e5: Int64; public let e6: Int64; public let e7: Int64
    public let f0: Int64; public let f1: Int64; public let f2: Int64; public let f3: Int64
    public let f4: Int64; public let f5: Int64; public let f6: Int64; public let f7: Int64
    public let g0: Int64; public let g1: Int64; public let g2: Int64; public let g3: Int64
    public let g4: Int64; public let g5: Int64; public let g6: Int64; public let g7: Int64
    public let h0: Int64; public let h1: Int64; public let h2: Int64; public let h3: Int64
    public let h4: Int64; public let h5: Int64; public let h6: Int64; public let h7: Int64
    public let s0: String
    public let obj: BoxObj
    public let tail: Int64

    public init(seed: Int64) {
        a0 = seed; a1 = 1; a2 = 2; a3 = 3; a4 = 4; a5 = 5; a6 = 6; a7 = 7
        b0 = 10; b1 = 11; b2 = 12; b3 = 13; b4 = 14; b5 = 15; b6 = 16; b7 = 17
        c0 = 20; c1 = 21; c2 = 22; c3 = 23; c4 = 24; c5 = 25; c6 = 26; c7 = 27
        d0 = 30; d1 = 31; d2 = 32; d3 = 33; d4 = 34; d5 = 35; d6 = 36; d7 = 37
        e0 = 40; e1 = 41; e2 = 42; e3 = 43; e4 = 44; e5 = 45; e6 = 46; e7 = 47
        f0 = 50; f1 = 51; f2 = 52; f3 = 53; f4 = 54; f5 = 55; f6 = 56; f7 = 57
        g0 = 60; g1 = 61; g2 = 62; g3 = 63; g4 = 64; g5 = 65; g6 = 66; g7 = 67
        h0 = 70; h1 = 71; h2 = 72; h3 = 73; h4 = 74; h5 = 75; h6 = 76; h7 = 77
        this.s0 = makeTag(seed)
        this.obj = makeBox(seed)
        churnAndGc()
        this.tail = seed * 99
    }
}

public class BigSretApi {
    public static func makeBig(seed: Int64): BigCtorGc {
        return BigCtorGc(seed)
    }
}

main(): Int64 {
    let ti = (TypeInfo.of<BigCtorGc>() as StructTypeInfo).getOrThrow()
    let ctor = ti.getConstructor([TypeInfo.of<Int64>()])
    for (iter in 0..4) {
        let built = (ctor.apply([iter]) as BigCtorGc).getOrThrow()
        gc(heavy: true)
        if (built.a0 != iter || built.tail != iter * 99) { return 1 }
        if (built.s0 != "fresh-label-${iter}-${iter * 17}") { return 2 }
        if (built.obj.tag != "ctor-gc-${iter}" || built.obj.id != iter + 100 || built.obj.payload[0] != iter + 107) {
            return 3
        }
    }

    // Exercise >512B sret0 return under concurrent GC stress.
    let stop = AtomicBool(false)
    let gcTask = spawn {
        while (!stop.load()) {
            gc(heavy: true)
            sleep(Duration.millisecond)
        }
    }
    let apiTi = (TypeInfo.of<BigSretApi>() as ClassTypeInfo).getOrThrow()
    let makeFn = apiTi.getStaticFunction("makeBig", [TypeInfo.of<Int64>()])
    for (iter in 0..4) {
        let seed = iter + 50
        let built = (makeFn.apply(apiTi, [seed]) as BigCtorGc).getOrThrow()
        gc(heavy: true)
        if (built.a0 != seed || built.tail != seed * 99) { stop.store(true); gcTask.get(); return 4 }
        if (built.s0 != "fresh-label-${seed}-${seed * 17}") { stop.store(true); gcTask.get(); return 5 }
        if (built.obj.tag != "ctor-gc-${seed}" || built.obj.id != seed + 100 || built.obj.payload[0] != seed + 107) {
            stop.store(true); gcTask.get(); return 6
        }
    }
    stop.store(true)
    gcTask.get()
    return 0
}
