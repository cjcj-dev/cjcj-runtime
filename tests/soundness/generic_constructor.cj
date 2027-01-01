import std.collection.*
import std.reflect.*
import std.runtime.*

public class InstanceCollection<T> {
    public let items: ArrayList<T>
    public let requested: Int64

    public init(size: Int64) {
        requested = size
        items = ArrayList<T>(size)
    }
}

// Keep the instantiation inside a generic function. Full LTO can specialize
// it, so also run this test with an unoptimized, dynamic standard library.
func construct<T>(item: T): Bool {
    let ti = (TypeInfo.of<InstanceCollection<T>>() as ClassTypeInfo).getOrThrow()
    let ctor = ti.getConstructor([TypeInfo.of<Int64>()])
    let first = (ctor.apply([3]) as InstanceCollection<T>).getOrThrow()
    let second = (ctor.apply([7]) as InstanceCollection<T>).getOrThrow()
    gc(heavy: true)
    first.items.add(item)
    return first.requested == 3 && second.requested == 7 &&
        first.items.size == 1 && second.items.size == 0
}

main(): Int64 {
    if (!construct<String>("ok")) { return 1 }
    // Concrete specializations must not share the declaring TypeInfo.
    let strings = (TypeInfo.of<InstanceCollection<String>>() as ClassTypeInfo).getOrThrow()
    let ints = (TypeInfo.of<InstanceCollection<Int64>>() as ClassTypeInfo).getOrThrow()
    let a = strings.getConstructor([TypeInfo.of<Int64>()])
    let b = ints.getConstructor([TypeInfo.of<Int64>()])
    if ((a.apply([3]) as InstanceCollection<String>).getOrThrow().requested != 3) { return 2 }
    if ((b.apply([7]) as InstanceCollection<Int64>).getOrThrow().requested != 7) { return 3 }
    return 0
}
