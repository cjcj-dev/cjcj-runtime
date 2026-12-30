// Boundary type matrix: count-less generic kinds, option niches, over-aligned C structs,
// generic interface extensions and std.reflect. Exit 0 on a full pass; otherwise the exit
// code names the failed check (1x arrays, 2x options, 3x extensions, 4x enum reflection,
// 5x package and type reflection, 6x alignment, 99 unexpected exception).
//
// RawArray is visible only inside std.core, so it is exercised as the storage of Array.
// Alignment runs last: a 6x code means every other check passed.
import std.reflect.*

struct Node {
    let value: Int64
    let next: Option<Node>
    init(value: Int64, next: Option<Node>) {
        this.value = value
        this.next = next
    }
}

@C[align: 128]
struct Aligned128 {
    var x: Int64 = 7
}

public interface Probe<T> {
    func probe(): String
}

public class Box<T> {
    public let item: T
    public init(item: T) { this.item = item }
}

extend<T> Box<T> <: Probe<T> {
    public func probe(): String { "box" }
}

extend<T> Option<T> <: Probe<T> {
    public func probe(): String {
        match (this) {
            case Some(_) => "some"
            case None => "none"
        }
    }
}

public enum Shape {
    | Empty
    | Pair(Int64, String)
}

func fill<T>(size: Int64, item: T): Array<T> { Array<T>(size, repeat: item) }

func genericAlign<T>(): UIntNative where T <: CType { unsafe { alignOf<T>() } }

func genericSize<T>(): UIntNative where T <: CType { unsafe { sizeOf<T>() } }

func probeOf<T>(value: Any): String { (value as Probe<T>)?.probe() ?? "missing" }

func enumInfo<T>(): EnumTypeInfo { (TypeInfo.of<T>() as EnumTypeInfo).getOrThrow() }

func arrays(): Int64 {
    let raw = fill<Int64>(5, 3)
    raw[4] = 9
    if (raw.size != 5 || raw[0] != 3 || raw[4] != 9) { return 10 }
    let boxed: Any = raw
    if (!(boxed is Array<Int64>) || boxed is Array<Int32>) { return 11 }

    var four = VArray<Int64, $4>(repeat: 4)
    var eight = VArray<Int64, $8>(repeat: 8)
    four[3] = 40
    eight[7] = 80
    if (four[0] != 4 || four[3] != 40 || eight[0] != 8 || eight[7] != 80) { return 12 }
    // The element type is the same, so only the length separates these two types.
    let boxFour: Any = Box<VArray<Int64, $4>>(four)
    if (!(boxFour is Box<VArray<Int64, $4>>) || boxFour is Box<VArray<Int64, $8>>) { return 13 }
    let back = (boxFour as Box<VArray<Int64, $4>>).getOrThrow().item
    if (back[0] != 4 || back[3] != 40) { return 14 }

    var cell = 11
    let seen = unsafe {
        let pointer = CPointer<Int64>(inout cell)
        pointer.write(12)
        pointer.read()
    }
    if (seen != 12 || cell != 12) { return 15 }
    let boxPointer: Any = Box<CPointer<Int64>>(CPointer<Int64>())
    if (!(boxPointer is Box<CPointer<Int64>>) || boxPointer is Box<CPointer<Int32>>) { return 16 }
    return 0
}

func options(): Int64 {
    let some: Option<Int64> = Some(Int64.Min)
    let none: Option<Int64> = None
    if (some.getOrThrow() != Int64.Min || none.isSome()) { return 20 }
    let object = Object()
    let someObject: Option<Object> = Some(object)
    let noObject: Option<Object> = None
    if (!refEq(someObject.getOrThrow(), object) || noObject.isSome()) { return 21 }
    let anyNone: Any = none
    if (!(anyNone is Option<Int64>) || anyNone is Option<Object>) { return 22 }

    var head = Node(0, None)
    for (i in 1..=64) { head = Node(i, Some(head)) }
    var sum = 0
    var length = 0
    var cursor: Option<Node> = Some(head)
    while (let Some(node) <- cursor) {
        sum += node.value
        length += 1
        cursor = node.next
    }
    if (length != 65 || sum != 2080) { return 23 }
    return 0
}

func extensions(): Int64 {
    let boxArray: Any = Box<Array<Int64>>(fill<Int64>(3, 1))
    if (probeOf<Array<Int64>>(boxArray) != "box") { return 30 }
    if (boxArray is Probe<Int64>) { return 31 }
    let boxPointer: Any = Box<CPointer<Int64>>(CPointer<Int64>())
    if (probeOf<CPointer<Int64>>(boxPointer) != "box") { return 32 }
    if (boxPointer is Probe<CPointer<Int32>>) { return 33 }
    let boxVArray: Any = Box<VArray<Int64, $4>>(VArray<Int64, $4>(repeat: 1))
    if (probeOf<VArray<Int64, $4>>(boxVArray) != "box") { return 34 }
    if (boxVArray is Probe<VArray<Int64, $8>>) { return 35 }
    let some: Any = Option<Int64>.Some(5)
    let none: Any = Option<Int64>.None
    if (probeOf<Int64>(some) != "some" || probeOf<Int64>(none) != "none") { return 36 }
    if (some is Probe<Object>) { return 37 }
    return 0
}

func hasConstructor(info: EnumTypeInfo, name: String, parameters: Int64): Bool {
    for (c in info.constructors) {
        if (c.name == name && c.parameters.size == parameters) { return true }
    }
    return false
}

func enums(): Int64 {
    let shape = enumInfo<Shape>()
    if (shape.constructors.size != 2 || !hasConstructor(shape, "Empty", 0) ||
        !hasConstructor(shape, "Pair", 2)) { return 40 }
    let (pair, fields) = shape.destruct(Pair(6, "six"))
    if (pair.name != "Pair" || fields.size != 2) { return 41 }
    if ((fields[0] as Int64) != 6 || (fields[1] as String) != "six") { return 42 }
    let (empty, nothing) = shape.destruct(Empty)
    if (empty.name != "Empty" || nothing.size != 0) { return 43 }

    let number = enumInfo<Option<Int64>>()
    if (number.constructors.size != 2 || !hasConstructor(number, "Some", 1) ||
        !hasConstructor(number, "None", 0)) { return 44 }
    let (some, item) = number.destruct(Option<Int64>.Some(42))
    if (some.name != "Some" || item.size != 1 || (item[0] as Int64) != 42) { return 45 }
    let (none, absent) = number.destruct(Option<Int64>.None)
    if (none.name != "None" || absent.size != 0) { return 46 }

    let reference = enumInfo<Option<Object>>()
    let object = Object()
    let (someObject, held) = reference.destruct(Option<Object>.Some(object))
    if (someObject.name != "Some" || held.size != 1) { return 47 }
    if (!refEq((held[0] as Object).getOrThrow(), object)) { return 48 }

    let recursive = enumInfo<Option<Node>>()
    if (recursive.constructors.size != 2 || !hasConstructor(recursive, "Some", 1) ||
        !hasConstructor(recursive, "None", 0)) { return 49 }
    return 0
}

func reflection(): Int64 {
    if (PackageInfo.get("std.core").qualifiedName != "std.core") { return 50 }
    if (PackageInfo.get("default").qualifiedName != "default") { return 51 }
    if (TypeInfo.of<Array<Int64>>().qualifiedName != "Array<Int64>") { return 52 }
    if (TypeInfo.of<CPointer<Int64>>().qualifiedName != "CPointer<Int64>") { return 53 }
    if (TypeInfo.of<Node>().qualifiedName != "default.Node") { return 54 }
    if (TypeInfo.of<Option<Int64>>() == TypeInfo.of<Option<Object>>()) { return 55 }
    if (TypeInfo.of(Some(1)) != TypeInfo.of<Option<Int64>>()) { return 56 }
    // std.reflect has no VArray model: it must refuse the type, not misread its TypeInfo.
    let refused = try {
        let _ = TypeInfo.of<VArray<Int64, $4>>()
        false
    } catch (_: ReflectException) {
        true
    }
    if (!refused) { return 57 }
    return 0
}

func alignment(): Int64 {
    // TypeInfo.align is an unsigned byte; reading 128 as signed yields 2^64 - 128.
    if (unsafe { alignOf<Aligned128>() } != 128) { return 60 }
    if (genericAlign<Aligned128>() != 128) { return 61 }
    if (unsafe { sizeOf<Aligned128>() } != 128 || genericSize<Aligned128>() != 128) { return 62 }
    if (genericAlign<Int64>() != 8 || genericAlign<CPointer<Int64>>() != 8) { return 63 }
    return 0
}

main(): Int64 {
    try {
        for (check in [arrays, options, extensions, enums, reflection, alignment]) {
            let code = check()
            if (code != 0) {
                eprintln("typeMatrixReflect: check ${code} failed")
                return code
            }
        }
        return 0
    } catch (e: Exception) {
        eprintln("typeMatrixReflect: ${e}")
        return 99
    }
}
