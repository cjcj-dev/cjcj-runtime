// An exception thrown by a reflected call must reach the caller's catch, and
// an uncaught one must end in the normal report instead of SIGILL.
package reflect_throw
import std.reflect.*

public class Target {
    public init() {}
    public func unit(): Unit { throw IllegalStateException("unit") }
    public func word(): Int64 { throw IllegalStateException("word") }
    public func text(): String { throw IllegalStateException("text") }
    public func maybe(a: Int64): Int64 {
        if (a > 0) { throw IllegalStateException("maybe") }
        a + 7
    }
    public static func fixed(): Int64 { throw IllegalStateException("fixed") }
    public prop value: Int64 { get() { throw IllegalStateException("value") } }
    public func nested(): Int64 {
        let inner = ClassTypeInfo.get("reflect_throw.Target").getInstanceFunction("word")
        try { inner.apply(this) } catch (e: IllegalStateException) { throw Exception("nested ${e.message}") }
        0
    }
}

func caught(want: String, call: () -> Any): Unit {
    var ran = false
    try {
        call()
    } catch (e: Exception) {
        if (e.message != want) { throw Exception("wanted ${want}, got ${e.message}") }
        ran = true
    } finally {
        if (!ran) { eprintln("not caught: ${want}") }
    }
    if (!ran) { throw Exception("no exception: ${want}") }
}

main(args: Array<String>): Int64 {
    let ti = ClassTypeInfo.get("reflect_throw.Target")
    let t = Target()
    if (args.size > 0) {
        ti.getInstanceFunction("word").apply(t)
        return 9
    }
    let maybe = ti.getInstanceFunction("maybe", TypeInfo.of<Int64>())
    // Repeat: the boundary must be restored after every throw.
    for (_ in 0..200) {
        caught("unit", { => ti.getInstanceFunction("unit").apply(t) })
        caught("word", { => ti.getInstanceFunction("word").apply(t) })
        caught("text", { => ti.getInstanceFunction("text").apply(t) })
        caught("maybe", { => maybe.apply(t, 1) })
        caught("fixed", { => ti.getStaticFunction("fixed").apply(ti) })
        caught("value", { => ti.getInstanceProperty("value").getValue(t) })
        caught("nested word", { => ti.getInstanceFunction("nested").apply(t) })
        if ((maybe.apply(t, 0) as Int64) != 7) { return 1 }
    }
    println("reflected throws ok")
    return 0
}
