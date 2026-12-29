import std.reflect.*

public class Box<T> {
    public let size: Int64
    public init(size: Int64) { this.size = size }
}

main(): Int64 {
    // Two frontend specializations must not share a declaring TypeInfo.
    let strings = (TypeInfo.of<Box<String>>() as ClassTypeInfo).getOrThrow()
    let ints = (TypeInfo.of<Box<Int64>>() as ClassTypeInfo).getOrThrow()
    let a = strings.getConstructor([TypeInfo.of<Int64>()])
    let b = ints.getConstructor([TypeInfo.of<Int64>()])
    for (i in 0..10000) {
        if ((a.apply([i]) as Box<String>).getOrThrow().size != i) { return 1 }
        if ((b.apply([i + 1]) as Box<Int64>).getOrThrow().size != i + 1) { return 2 }
    }
    println("20000 concrete generic constructors passed")
    return 0
}
