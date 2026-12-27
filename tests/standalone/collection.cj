import std.collection.*
import std.runtime.*

main(): Int64 {
    let values = HashMap<Int64, String>()
    for (i in 0..20000) { values[i] = "entry-${i}" }
    gc(heavy: true)
    for (i in 0..20000) {
        if (values[i] != "entry-${i}") { return 1 }
    }
    println("verified ${values.size} map entries")
    return 0
}
