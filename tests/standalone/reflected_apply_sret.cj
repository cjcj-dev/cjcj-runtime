// Regression test for reflective apply across struct/tuple/enum sret returns
// (SRET0/SRET1/SRET2/SRET3), Float16/Float32/Float64 args & returns, FPR/GPR
// spill, struct/enum/Unit args, struct constructors, and GC stress.
import std.collection.*
import std.reflect.*
import std.runtime.*

public class BoxObj {
    public let tag: String
    public let id: Int64
    public init(tag: String, id: Int64) {
        this.tag = tag
        this.id = id
    }
}

public struct EmptyStruct {
    public init() {}
}

public struct Small8 {
    public let a: Int64
    public init(a: Int64) { this.a = a }
}

public struct Small16 {
    public let a: Int64
    public let b: Int64
    public init(a: Int64, b: Int64) { this.a = a; this.b = b }
}

// Mirrors fountain::f_data.base.ObjectFields (24 bytes, 3 ref-bearing fields).
public struct ObjectFieldsLike {
    public let mutables: HashMap<String, Int64>
    public let readables: HashMap<String, String>
    public let creator: () -> BoxObj

    public init(m: HashMap<String, Int64>, r: HashMap<String, String>, c: () -> BoxObj) {
        this.mutables = m
        this.readables = r
        this.creator = c
    }
}

// >512 bytes struct to exercise dynamic native sret buffer allocation (> inline limit).
public struct Big640 {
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

    public init(seed: Int64, label: String, obj: BoxObj) {
        a0 = seed; a1 = seed + 1; a2 = 2; a3 = 3; a4 = 4; a5 = 5; a6 = 6; a7 = 7
        b0 = 10; b1 = 11; b2 = 12; b3 = 13; b4 = 14; b5 = 15; b6 = 16; b7 = 17
        c0 = 20; c1 = 21; c2 = 22; c3 = 23; c4 = 24; c5 = 25; c6 = 26; c7 = 27
        d0 = 30; d1 = 31; d2 = 32; d3 = 33; d4 = 34; d5 = 35; d6 = 36; d7 = 37
        e0 = 40; e1 = 41; e2 = 42; e3 = 43; e4 = 44; e5 = 45; e6 = 46; e7 = 47
        f0 = 50; f1 = 51; f2 = 52; f3 = 53; f4 = 54; f5 = 55; f6 = 56; f7 = 57
        g0 = 60; g1 = 61; g2 = 62; g3 = 63; g4 = 64; g5 = 65; g6 = 66; g7 = 67
        h0 = 70; h1 = 71; h2 = 72; h3 = 73; h4 = 74; h5 = 75; h6 = 76; h7 = 77
        this.s0 = label
        this.obj = obj
        this.tail = seed * 99
    }
}

public struct GenBox<T> {
    public let v: T
    public init(v: T) { this.v = v }
}

public enum TagOnly {
    | Red | Green | Blue
}

public enum PayloadEnum {
    | Pair(Int64, String)
    | Empty
}

public class Api {
    public let base: Int64
    public init(base: Int64) { this.base = base }

    public static func dataFields(): ObjectFieldsLike {
        let m = HashMap<String, Int64>()
        m.add("x", 101)
        m.add("y", 202)
        let r = HashMap<String, String>()
        r.add("name", "fountain")
        // Allocate garbage and force GC inside callee before sret store.
        for (i in 0..200) {
            let _ = BoxObj("tmp-${i}", i)
        }
        gc(heavy: true)
        let captured = BoxObj("created", 777)
        return ObjectFieldsLike(m, r, { => captured })
    }

    public static func makeEmpty(): EmptyStruct { EmptyStruct() }
    public static func makeSmall8(v: Int64): Small8 { Small8(v + 5) }
    public static func makeSmall16(a: Int64, b: Int64): Small16 { Small16(a * 2, b * 3) }
    public static func makeBig640(seed: Int64): Big640 {
        gc(heavy: true)
        return Big640(seed, "huge-${seed}", BoxObj("bigobj", seed + 10))
    }

    public static func takeStruct(s: ObjectFieldsLike, s8: Small8): String {
        let b = s.creator()
        let v = s.mutables.get("x").getOrThrow()
        let n = s.readables.get("name").getOrThrow()
        return "${n}:${v}:${b.tag}:${b.id}:${s8.a}"
    }

    public static func retTuple(k: String, v: Int64, f: Float64): (String, Int64, Float64) {
        return (k + "!", v + 1, f * 2.0)
    }

    public static func addF16(a: Float16, b: Float16): Float16 { a + b }
    public static func addF32(a: Float32, b: Float32): Float32 { a + b }
    public static func addF64(a: Float64, b: Float64): Float64 { a + b }

    // 10 Float64 args (spills past 8 FPRs on x86_64/aarch64 and 4 FPRs on Win64)
    public static func sum10F64(
        f0: Float64, f1: Float64, f2: Float64, f3: Float64, f4: Float64,
        f5: Float64, f6: Float64, f7: Float64, f8: Float64, f9: Float64
    ): Float64 {
        return f0 + f1 + f2 + f3 + f4 + f5 + f6 + f7 + f8 + f9
    }

    // Mixed GPR + FPR + struct args spilling past register counts.
    public static func mixedMany(
        i0: Int64, f0: Float32, s: Small8, f1: Float64,
        i1: Int64, i2: Int64, i3: Int64, i4: Int64, i5: Int64, i6: Int64,
        u: Unit
    ): Float64 {
        let _ = u
        return Float64(i0 + s.a + i1 + i2 + i3 + i4 + i5 + i6) + Float64(f0) + f1
    }

    public static func retOptStr(some: Bool): ?String {
        if (some) { return Some("opt-ok") }
        return None
    }

    public static func retOptObj(some: Bool): ?BoxObj {
        if (some) {
            let obj = BoxObj("opt-obj", 55)
            gc(heavy: true)
            return Some(obj)
        }
        return None
    }

    public static func retTag(idx: Int64): TagOnly {
        if (idx == 0) { return TagOnly.Red }
        if (idx == 1) { return TagOnly.Green }
        return TagOnly.Blue
    }

    public static func retPayload(): PayloadEnum {
        return PayloadEnum.Pair(88, "pe")
    }

    public static func inspectEnums(os: ?String, oo: ?BoxObj, t: TagOnly): String {
        let a = match (os) { case Some(x) => x; case None => "none" }
        let b = match (oo) { case Some(x) => x.tag; case None => "none" }
        let c = match (t) { case Red => "R"; case Green => "G"; case Blue => "B" }
        return "${a}|${b}|${c}"
    }

    // SRET1: generic return T
    public static func id<T>(x: T): T { x }

    // SRET2: known generic struct Array<T>
    public static func makeArr<T>(x: T, y: T): Array<T> { [x, y] }

    // SRET3: unknown generic struct GenBox<T>
    public static func wrapGen<T>(x: T): GenBox<T> { GenBox<T>(x) }

    // Instance method returning sret struct
    public func instFields(suffix: String): ObjectFieldsLike {
        let m = HashMap<String, Int64>()
        m.add("base", this.base)
        let r = HashMap<String, String>()
        r.add("s", suffix)
        let c = BoxObj("inst-${suffix}", this.base)
        return ObjectFieldsLike(m, r, { => c })
    }
}

func check(ok: Bool, msg: String): Unit {
    if (!ok) {
        println("FAIL: ${msg}")
        throw Exception(msg)
    }
}

main(): Int64 {
    let apiTi = (TypeInfo.of<Api>() as ClassTypeInfo).getOrThrow()

    // 1. Exact fountain/fdemo pattern: static sret struct (24B, 3 ref fields) + GC stress
    let dfFn = apiTi.getStaticFunction("dataFields", [])
    for (iter in 0..20) {
        let fields = (dfFn.apply(apiTi, []) as ObjectFieldsLike).getOrThrow()
        gc(heavy: true)
        check(fields.mutables.get("x").getOrThrow() == 101, "dataFields mutables[x]")
        check(fields.mutables.get("y").getOrThrow() == 202, "dataFields mutables[y]")
        check(fields.readables.get("name").getOrThrow() == "fountain", "dataFields readables[name]")
        let obj = fields.creator()
        check(obj.tag == "created" && obj.id == 777, "dataFields creator iter=${iter}")
    }

    // 2. Empty / Small8 / Small16 / Big640 (>512B dynamic native sret)
    let _ = (apiTi.getStaticFunction("makeEmpty", []).apply(apiTi, []) as EmptyStruct).getOrThrow()
    let s8 = (apiTi.getStaticFunction("makeSmall8", [TypeInfo.of<Int64>()]).apply(apiTi, [37]) as Small8).getOrThrow()
    check(s8.a == 42, "Small8.a == 42")
    let s16 = (apiTi.getStaticFunction("makeSmall16", [TypeInfo.of<Int64>(), TypeInfo.of<Int64>()]).apply(apiTi, [5, 7]) as Small16).getOrThrow()
    check(s16.a == 10 && s16.b == 21, "Small16 == (10, 21)")
    let big = (apiTi.getStaticFunction("makeBig640", [TypeInfo.of<Int64>()]).apply(apiTi, [13]) as Big640).getOrThrow()
    gc(heavy: true)
    check(big.a0 == 13 && big.a1 == 14 && big.h7 == 77 && big.s0 == "huge-13" && big.obj.tag == "bigobj" && big.obj.id == 23 && big.tail == 13 * 99, "Big640 fields")

    // 3. Struct arguments
    let sampleFields = Api.dataFields()
    let took = (apiTi.getStaticFunction("takeStruct", [TypeInfo.of<ObjectFieldsLike>(), TypeInfo.of<Small8>()]).apply(apiTi, [sampleFields, s8]) as String).getOrThrow()
    check(took == "fountain:101:created:777:42", "takeStruct=${took}")

    // 4. Tuple return (SRET0)
    let tup = (apiTi.getStaticFunction("retTuple", [TypeInfo.of<String>(), TypeInfo.of<Int64>(), TypeInfo.of<Float64>()]).apply(apiTi, ["hi", 9, 3.25]) as (String, Int64, Float64)).getOrThrow()
    gc(heavy: true)
    check(tup[0] == "hi!" && tup[1] == 10 && tup[2] == 6.5, "retTuple")

    // 5. Float16 / Float32 / Float64 returns & args + FPR/GPR spill + Unit arg
    let f16 = (apiTi.getStaticFunction("addF16", [TypeInfo.of<Float16>(), TypeInfo.of<Float16>()]).apply(apiTi, [1.5f16, 2.25f16]) as Float16).getOrThrow()
    check(f16 == 3.75f16, "addF16=${f16}")
    let f32 = (apiTi.getStaticFunction("addF32", [TypeInfo.of<Float32>(), TypeInfo.of<Float32>()]).apply(apiTi, [1.5f32, 2.25f32]) as Float32).getOrThrow()
    check(f32 == 3.75f32, "addF32=${f32}")
    let f64 = (apiTi.getStaticFunction("addF64", [TypeInfo.of<Float64>(), TypeInfo.of<Float64>()]).apply(apiTi, [10.25, 20.5]) as Float64).getOrThrow()
    check(f64 == 30.75, "addF64=${f64}")

    let f64Ti = TypeInfo.of<Float64>()
    let sum10 = (apiTi.getStaticFunction("sum10F64", [f64Ti, f64Ti, f64Ti, f64Ti, f64Ti, f64Ti, f64Ti, f64Ti, f64Ti, f64Ti]).apply(apiTi, [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0]) as Float64).getOrThrow()
    check(sum10 == 55.0, "sum10F64=${sum10}")

    let i64Ti = TypeInfo.of<Int64>()
    let mixed = (apiTi.getStaticFunction("mixedMany", [i64Ti, TypeInfo.of<Float32>(), TypeInfo.of<Small8>(), f64Ti, i64Ti, i64Ti, i64Ti, i64Ti, i64Ti, i64Ti, TypeInfo.of<Unit>()]).apply(apiTi, [1, 0.5f32, Small8(10), 2.25, 2, 3, 4, 5, 6, 7, ()]) as Float64).getOrThrow()
    check(mixed == 40.75, "mixedMany=${mixed}")

    // 6. Enum returns & args (Option<String>, Option<BoxObj>, TagOnly, PayloadEnum)
    let optS1 = (apiTi.getStaticFunction("retOptStr", [TypeInfo.of<Bool>()]).apply(apiTi, [true]) as ?String).getOrThrow()
    let optS0 = (apiTi.getStaticFunction("retOptStr", [TypeInfo.of<Bool>()]).apply(apiTi, [false]) as ?String).getOrThrow()
    check(optS1 == Some("opt-ok") && optS0.isNone(), "retOptStr")

    let optO1 = (apiTi.getStaticFunction("retOptObj", [TypeInfo.of<Bool>()]).apply(apiTi, [true]) as ?BoxObj).getOrThrow()
    let optO0 = (apiTi.getStaticFunction("retOptObj", [TypeInfo.of<Bool>()]).apply(apiTi, [false]) as ?BoxObj).getOrThrow()
    gc(heavy: true)
    check(optO1.getOrThrow().tag == "opt-obj" && optO1.getOrThrow().id == 55 && optO0.isNone(), "retOptObj")

    let tagG = (apiTi.getStaticFunction("retTag", [i64Ti]).apply(apiTi, [1]) as TagOnly).getOrThrow()
    check(match (tagG) { case Green => true; case _ => false }, "retTag")

    let pe = (apiTi.getStaticFunction("retPayload", []).apply(apiTi, []) as PayloadEnum).getOrThrow()
    check(match (pe) { case Pair(88, "pe") => true; case _ => false }, "retPayload")

    let enumStr = (apiTi.getStaticFunction("inspectEnums", [TypeInfo.of<?String>(), TypeInfo.of<?BoxObj>(), TypeInfo.of<TagOnly>()]).apply(apiTi, [optS1, optO1, tagG]) as String).getOrThrow()
    check(enumStr == "opt-ok|opt-obj|G", "inspectEnums=${enumStr}")
    let enumNone = (apiTi.getStaticFunction("inspectEnums", [TypeInfo.of<?String>(), TypeInfo.of<?BoxObj>(), TypeInfo.of<TagOnly>()]).apply(apiTi, [optS0, optO0, TagOnly.Blue]) as String).getOrThrow()
    check(enumNone == "none|none|B", "inspectEnums none=${enumNone}")

    // 7. Generic SRET1 / SRET2 / SRET3
    var sawId = false
    var sawArr = false
    var sawGen = false
    for (f in apiTi.staticFunctions) {
        if (f.name == "id") {
            sawId = true
            let ri = (f.apply(apiTi, [i64Ti], [12345]) as Int64).getOrThrow()
            check(ri == 12345, "SRET1 id<Int64>")
            let rf = (f.apply(apiTi, [f64Ti], [9.5]) as Float64).getOrThrow()
            check(rf == 9.5, "SRET1 id<Float64>")
            let rs = (f.apply(apiTi, [TypeInfo.of<ObjectFieldsLike>()], [sampleFields]) as ObjectFieldsLike).getOrThrow()
            gc(heavy: true)
            check(rs.readables.get("name").getOrThrow() == "fountain", "SRET1 id<Struct>")
            let ro = (f.apply(apiTi, [TypeInfo.of<BoxObj>()], [BoxObj("ref-id", 7)]) as BoxObj).getOrThrow()
            gc(heavy: true)
            check(ro.tag == "ref-id" && ro.id == 7, "SRET1 id<Class>")
        } else if (f.name == "makeArr") {
            sawArr = true
            let arr = (f.apply(apiTi, [TypeInfo.of<String>()], ["alpha", "beta"]) as Array<String>).getOrThrow()
            gc(heavy: true)
            check(arr.size == 2 && arr[0] == "alpha" && arr[1] == "beta", "SRET2 makeArr<String>")
        } else if (f.name == "wrapGen") {
            sawGen = true
            let gi = (f.apply(apiTi, [i64Ti], [77]) as GenBox<Int64>).getOrThrow()
            check(gi.v == 77, "SRET3 wrapGen<Int64>")
            let gs = (f.apply(apiTi, [TypeInfo.of<String>()], ["gen-ok"]) as GenBox<String>).getOrThrow()
            gc(heavy: true)
            check(gs.v == "gen-ok", "SRET3 wrapGen<String>")
            let go = (f.apply(apiTi, [TypeInfo.of<BoxObj>()], [BoxObj("gen-cls", 8)]) as GenBox<BoxObj>).getOrThrow()
            gc(heavy: true)
            check(go.v.tag == "gen-cls" && go.v.id == 8, "SRET3 wrapGen<BoxObj>")
        }
    }
    check(sawId && sawArr && sawGen, "generic functions visited")

    // 8. Class constructor + instance method returning sret struct
    let ctor = apiTi.getConstructor([i64Ti])
    let apiInst = (ctor.apply([900]) as Api).getOrThrow()
    let instDf = (apiTi.getInstanceFunction("instFields", [TypeInfo.of<String>()]).apply(apiInst, ["ok"]) as ObjectFieldsLike).getOrThrow()
    gc(heavy: true)
    check(instDf.mutables.get("base").getOrThrow() == 900 && instDf.readables.get("s").getOrThrow() == "ok" && instDf.creator().tag == "inst-ok", "instFields")

    // 9. Struct constructors via reflection (primitive-only and ref-bearing)
    let s16Ti = (TypeInfo.of<Small16>() as StructTypeInfo).getOrThrow()
    let s16Ctor = s16Ti.getConstructor([i64Ti, i64Ti])
    let built16 = (s16Ctor.apply([111, 222]) as Small16).getOrThrow()
    check(built16.a == 111 && built16.b == 222, "Small16 ctor")

    let bigTi = (TypeInfo.of<Big640>() as StructTypeInfo).getOrThrow()
    let bigCtor = bigTi.getConstructor([i64Ti, TypeInfo.of<String>(), TypeInfo.of<BoxObj>()])
    let builtBig = (bigCtor.apply([7, "ctor-big", BoxObj("ctor-obj", 33)]) as Big640).getOrThrow()
    gc(heavy: true)
    check(builtBig.a0 == 7 && builtBig.s0 == "ctor-big" && builtBig.obj.tag == "ctor-obj" && builtBig.obj.id == 33, "Big640 ctor")

    println("reflected_apply_sret ALL PASS")
    return 0
}
