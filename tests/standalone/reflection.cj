import std.reflect.*
import std.runtime.*

class Left {}
class Right {}

main(): Int64 {
    let left = Left()
    let right = Right()
    for (i in 0..10000) {
        if (ClassTypeInfo.of(left).name != "Left") { return 1 }
        if (ClassTypeInfo.of(right).name != "Right") { return 2 }
        if (i % 2500 == 0) { gc(heavy: true) }
    }
    println("verified 20000 reflected type names")
    return 0
}
